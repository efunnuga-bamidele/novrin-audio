import AVFoundation

/// Whole numbers from samples. 16 bit gets triangular dither, the same each time; what fits exactly stays exactly as it is.
struct Rounder {
    let bits: Int
    private var seed: UInt64 = 0x2545F4914F6CDD1D
    init(bits: Int) { self.bits = bits }
    private mutating func random() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Double(seed >> 32) / 4294967296 }
    mutating func callAsFunction(_ x: Float) -> Int32 {
        let top = Double(1 << (bits - 1)), y = Double(x) * top
        let z = bits == 16 && y != y.rounded() ? y + random() - random() : y
        return Int32(z.rounded().clamped(-top, top - 1))
    }
}

/// The texts once more in the form that says which letters it uses: the older fields in WAV and AIFF do not, and macOS reads them as Western European.
enum ID3 {
    static func make(_ i: Info) -> Data {
        var d = Data()
        func frame(_ id: String, _ s: String, _ head: [UInt8] = [], mark: Bool = false) {
            guard !s.isEmpty else { return }
            // UTF-16 with its mark; a comment has a language and an empty title before it
            let t = Data([1] + head) + (mark ? Data([0xFF, 0xFE, 0, 0]) : Data()) + Data([0xFF, 0xFE]) + s.data(using: .utf16LittleEndian)!
            d += Data(id.utf8); withUnsafeBytes(of: UInt32(t.count).bigEndian) { d.append(contentsOf: $0) }; d += Data([0, 0]) + t
        }
        frame("TIT2", i.title); frame("TPE1", i.artist); frame("TALB", i.album); frame("TYER", i.year); frame("COMM", i.comment, Array("eng".utf8), mark: true)
        if d.count % 2 == 1 { d.append(0) }
        let n = d.count
        return Data("ID3".utf8) + Data([3, 0, 0, UInt8(n >> 21 & 127), UInt8(n >> 14 & 127), UInt8(n >> 7 & 127), UInt8(n & 127)]) + d
    }
}

/// Takes the mix piece by piece and makes a file of it.
protocol SoundSink {
    mutating func add(_ l: UnsafePointer<Float>, _ r: UnsafePointer<Float>, _ n: Int) throws
    mutating func finish() throws
}

/// WAV and AIFF, by hand: exact bits, room for texts, and more than 4 GB as RF64.
struct PlainSink: SoundSink {
    private let fd: Int32, isWAV: Bool, bits: Int, rate: Int
    fileprivate var bytes = 0
    private var rounder: Rounder, dataAt = 0, isOpen = true, block: [UInt8] = []

    init(_ url: URL, isWAV: Bool, bits: Int, rate: Int, info: Info?) throws {
        self.isWAV = isWAV; self.bits = bits; self.rate = rate
        rounder = Rounder(bits: bits)
        fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw Trouble(.disk, "The file could not be written: \(reason()).") }
        var d = Data()
        func add<T: FixedWidthInteger>(_ n: T) { withUnsafeBytes(of: isWAV ? n.littleEndian : n.bigEndian) { d.append(contentsOf: $0) } }
        func text(_ id: String, _ s: String) {
            guard !s.isEmpty else { return }
            var t = Data(s.utf8)
            if isWAV { t.append(0) }
            d += Data(id.utf8); add(UInt32(t.count)); d += t
            if t.count % 2 == 1 { d.append(0) }
        }
        let frame = 2 * bits / 8
        if isWAV {
            d += Data("RIFF".utf8); add(UInt32(0)); d += Data("WAVEJUNK".utf8); add(UInt32(28)); d += Data(count: 28)
            d += Data("fmt ".utf8); add(UInt32(16)); add(UInt16(bits == 32 ? 3 : 1)); add(UInt16(2)); add(UInt32(rate)); add(UInt32(rate * frame)); add(UInt16(frame)); add(UInt16(bits))
            if let i = info, !i.isEmpty {
                let head = d
                d = Data("INFO".utf8)
                text("INAM", i.title); text("IART", i.artist); text("IPRD", i.album); text("ICRD", i.year); text("ICMT", i.comment)
                let list = d
                d = head + Data("LIST".utf8); add(UInt32(list.count)); d += list
            }
            if let i = info, !i.isEmpty { let t = ID3.make(i); d += Data("id3 ".utf8); add(UInt32(t.count)); d += t }
            d += Data("data".utf8); add(UInt32(0))
        } else {
            d += Data("FORM".utf8); add(UInt32(0)); d += Data("AIFFCOMM".utf8); add(UInt32(18)); add(UInt16(2)); add(UInt32(0)); add(UInt16(bits))
            // The rate as an 80-bit number
            let shift = UInt64(rate).leadingZeroBitCount
            add(UInt16(16383 + 63 - shift)); add(UInt64(rate) << UInt64(shift))
            if let i = info { text("NAME", i.title); text("AUTH", i.artist); text("ANNO", [i.album, i.year, i.comment].filter { !$0.isEmpty }.joined(separator: "\n")) }
            if let i = info, !i.isEmpty { let t = ID3.make(i); d += Data("ID3 ".utf8); add(UInt32(t.count)); d += t }
            d += Data("SSND".utf8); add(UInt32(0)); add(UInt32(0)); add(UInt32(0))
        }
        dataAt = d.count
        let e = d.withUnsafeBytes { SoundFile.write($0.baseAddress!, $0.count, to: fd) }
        if e != 0 { throw Trouble(.disk, "The file could not be written: \(reason(e)).") }
    }
    mutating func add(_ l: UnsafePointer<Float>, _ r: UnsafePointer<Float>, _ n: Int) throws {
        block.removeAll(keepingCapacity: true)
        for i in 0..<n {
            for x in [l[i], r[i]] {
                if bits == 32 { withUnsafeBytes(of: x.bitPattern.littleEndian) { block.append(contentsOf: $0) }; continue }
                let v = UInt32(bitPattern: rounder(x))
                if isWAV { for k in 0..<(bits / 8) { block.append(UInt8(truncatingIfNeeded: v >> UInt32(8 * k))) } } else { for k in (0..<(bits / 8)).reversed() { block.append(UInt8(truncatingIfNeeded: v >> UInt32(8 * k))) } }
            }
        }
        let e = block.withUnsafeBytes { SoundFile.write($0.baseAddress!, $0.count, to: fd) }
        if e != 0 { throw Trouble(.disk, "The file could not be written: \(reason(e)).") }
        bytes += block.count
    }
    mutating func finish() throws {
        guard isOpen else { return }
        isOpen = false
        defer { close(fd) }
        func patch(_ at: Int, _ d: Data) throws { if d.withUnsafeBytes({ pwrite(fd, $0.baseAddress!, $0.count, off_t(at)) }) != d.count { throw Trouble(.disk, "The file could not be finished: \(reason()).") } }
        func number<T: FixedWidthInteger>(_ n: T) -> Data { withUnsafeBytes(of: isWAV ? n.littleEndian : n.bigEndian) { Data($0) } }
        let frames = bytes / (2 * bits / 8), all = dataAt + bytes
        if isWAV {
            if all - 8 <= Int(UInt32.max) { try patch(4, number(UInt32(all - 8))); try patch(dataAt - 4, number(UInt32(bytes))) } else {
                try patch(0, Data("RF64".utf8) + number(UInt32.max))
                try patch(12, Data("ds64".utf8) + number(UInt32(28)) + number(UInt64(all - 8)) + number(UInt64(bytes)) + number(UInt64(frames)) + number(UInt32(0)))
                try patch(dataAt - 4, number(UInt32.max))
            }
        } else {
            guard all - 8 <= Int(UInt32.max) else { throw Trouble(.format, "The sound is too long for AIFF, which can hold 4 GB. Choose WAV or FLAC.") }
            try patch(4, number(UInt32(all - 8))); try patch(22, number(UInt32(frames))); try patch(dataAt - 12, number(UInt32(bytes + 8)))
        }
    }
}

/// FLAC with macOS's encoder. The texts are put into the finished file.
final class FlacSink: SoundSink {
    private var file: AVAudioFile?
    private let buffer: AVAudioPCMBuffer, url: URL, info: Info?, bits: Int
    private var rounder: Rounder
    init(_ url: URL, bits: Int, rate: Int, info: Info?) throws {
        self.url = url; self.info = info; self.bits = bits
        rounder = Rounder(bits: bits)
        let f = try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatFLAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2, AVEncoderBitDepthHintKey: bits, AVLinearPCMBitDepthKey: bits], commonFormat: bits == 16 ? .pcmFormatInt16 : .pcmFormatInt32, interleaved: true)
        file = f
        guard let b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: 8192) else { throw Trouble(.format, "FLAC could not be written.") }
        buffer = b
    }
    func add(_ l: UnsafePointer<Float>, _ r: UnsafePointer<Float>, _ n: Int) throws {
        var at = 0
        while at < n {
            let k = min(8192, n - at)
            buffer.frameLength = AVAudioFrameCount(k)
            if bits == 16 { let p = buffer.int16ChannelData![0]; for i in 0..<k { p[2 * i] = Int16(rounder(l[at + i])); p[2 * i + 1] = Int16(rounder(r[at + i])) } }
            else { let p = buffer.int32ChannelData![0]; for i in 0..<k { p[2 * i] = rounder(l[at + i]) << 8; p[2 * i + 1] = rounder(r[at + i]) << 8 } }
            try file!.write(from: buffer)
            at += k
        }
    }
    func finish() throws {
        // The file is complete only when it is let go
        file = nil
        guard let info, !info.isEmpty else { return }
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        guard try h.read(upToCount: 4) == Data("fLaC".utf8) else { throw Trouble(.format, "The texts could not be written into the FLAC file.") }
        var blocks: [(UInt8, Data)] = [], isLast = false
        while !isLast {
            guard let b = try h.read(upToCount: 4), b.count == 4 else { throw Trouble(.format, "The FLAC file is not complete.") }
            isLast = b[0] & 0x80 != 0
            let d = try h.read(upToCount: Int(b[1]) << 16 | Int(b[2]) << 8 | Int(b[3])) ?? Data()
            // The old texts are only the name of the encoder; empty space is not needed
            if ![1, 4].contains(b[0] & 0x7F) { blocks.append((b[0] & 0x7F, d)) }
        }
        var t = Data()
        func text(_ s: String) { withUnsafeBytes(of: UInt32(s.utf8.count).littleEndian) { t.append(contentsOf: $0) }; t += Data(s.utf8) }
        let all = [("TITLE", info.title), ("ARTIST", info.artist), ("ALBUM", info.album), ("DATE", info.year), ("COMMENT", info.comment)].filter { !$0.1.isEmpty }
        text("Novrin Audio")
        withUnsafeBytes(of: UInt32(all.count).littleEndian) { t.append(contentsOf: $0) }
        for (k, v) in all { text("\(k)=\(v)") }
        blocks.insert((4, t), at: min(1, blocks.count))
        var head = Data("fLaC".utf8)
        for (i, b) in blocks.enumerated() { head += Data([b.0 | (i == blocks.count - 1 ? 0x80 : 0), UInt8(b.1.count >> 16 & 255), UInt8(b.1.count >> 8 & 255), UInt8(b.1.count & 255)]) + b.1 }
        let new = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).flac")
        defer { unlink(new.path) }
        guard FileManager.default.createFile(atPath: new.path, contents: head) else { throw Trouble(.disk, "The file could not be written.") }
        let o = try FileHandle(forWritingTo: new)
        try o.seekToEnd()
        while let d = try h.read(upToCount: 1 << 20), !d.isEmpty { try o.write(contentsOf: d) }
        try o.close()
        guard rename(new.path, url.path) == 0 else { throw Trouble(.disk, "The file could not be written: \(reason()).") }
    }
}

/// AAC in an M4A file.
final class AACSink: SoundSink {
    private let writer: AVAssetWriter, input: AVAssetWriterInput, format: CMAudioFormatDescription, rate: Int
    private var at = 0
    init(_ url: URL, kbps: Int, rate: Int, info: Info?) throws {
        self.rate = rate
        writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
        input = AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: kbps * 1000])
        input.expectsMediaDataInRealTime = false
        var d = AudioStreamBasicDescription(mSampleRate: Double(rate), mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0), f: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(allocator: nil, asbd: &d, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &f) == noErr, let f else { throw Trouble(.format, "M4A could not be written.") }
        format = f
        if let i = info {
            writer.metadata = [(AVMetadataIdentifier.iTunesMetadataSongName, i.title), (.iTunesMetadataArtist, i.artist), (.iTunesMetadataAlbum, i.album), (.iTunesMetadataReleaseDate, i.year), (.iTunesMetadataUserComment, i.comment)].filter { !$0.1.isEmpty }.map {
                let m = AVMutableMetadataItem()
                m.identifier = $0.0
                m.value = $0.1 as NSString
                m.extendedLanguageTag = "und"
                return m
            }
        }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? Trouble(.format, "M4A could not be written.") }
        writer.startSession(atSourceTime: .zero)
    }
    func add(_ l: UnsafePointer<Float>, _ r: UnsafePointer<Float>, _ n: Int) throws {
        var both = [Float](repeating: 0, count: 2 * n)
        for i in 0..<n { both[2 * i] = l[i]; both[2 * i + 1] = r[i] }
        var block: CMBlockBuffer?, sample: CMSampleBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: 8 * n, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: 8 * n, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr, let block,
              CMBlockBufferReplaceDataBytes(with: both, blockBuffer: block, offsetIntoDestination: 0, dataLength: 8 * n) == noErr,
              CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: n, presentationTimeStamp: CMTime(value: Int64(at), timescale: Int32(rate)), packetDescriptions: nil, sampleBufferOut: &sample) == noErr, let sample else { throw Trouble(.format, "M4A could not be written.") }
        let end = Date().addingTimeInterval(60)
        while !input.isReadyForMoreMediaData, writer.status == .writing {
            guard Date() < end else { writer.cancelWriting(); throw Trouble(.slow, "The disk does not answer.") }
            Thread.sleep(forTimeInterval: 0.002)
        }
        guard writer.status == .writing, input.append(sample) else { throw writer.error ?? Trouble(.disk, "M4A could not be written.") }
        at += n
    }
    func finish() throws {
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: Int64(at), timescale: Int32(rate)))
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        guard done.wait(timeout: .now() + 120) == .success else { throw Trouble(.slow, "The disk does not answer.") }
        guard writer.status == .completed else { throw writer.error ?? Trouble(.disk, "M4A could not be written.") }
    }
}
#if DEBUG
extension PlainSink { mutating func pretend(bytes n: Int) { bytes = n } }
#endif
