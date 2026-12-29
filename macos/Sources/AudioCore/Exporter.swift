import AVFoundation

public struct ExportSettings: Equatable, Sendable, Codable {
    public enum Kind: String, CaseIterable, Sendable, Codable {
        case wav, aiff, m4a, flac
        public var title: String { switch self { case .wav: "WAV"; case .aiff: "AIFF"; case .m4a: "M4A"; case .flac: "FLAC" } }
        public var bits: [Int] { switch self { case .wav: [16, 24, 32]; case .aiff, .flac: [16, 24]; case .m4a: [] } }
    }
    public var kind = Kind.wav, bits = 24, kbps = 192
    /// Nil: as the project.
    public var rate: Int?
    /// In LUFS. Nil: as loud as it is heard.
    public var target: Double?
    public var writesInfo = false
    public init() {}
    public func rate(of p: Project) -> Int {
        let r = rate ?? p.rate
        return kind == .m4a && r > 48_000 ? 48_000 : r
    }
    /// What macOS on this Mac can write. MP3 is not among it.
    public static var canWriteMP3: Bool {
        var size: UInt32 = 0
        guard AudioFormatGetPropertyInfo(kAudioFormatProperty_EncodeFormatIDs, 0, nil, &size) == noErr else { return false }
        var ids = [UInt32](repeating: 0, count: Int(size) / 4)
        AudioFormatGetProperty(kAudioFormatProperty_EncodeFormatIDs, 0, nil, &size, &ids)
        return ids.contains(kAudioFormatMPEGLayer3)
    }
}

/// A file, whatever it is called.
public struct FileID: Hashable, Sendable {
    let disk: Int32, number: UInt64
    public init?(_ url: URL) { var s = stat(); guard stat(url.path, &s) == 0 else { return nil }; disk = s.st_dev; number = s.st_ino }
}

public enum Exporter {
    public struct Outcome: Sendable, Equatable {
        public var frames = 0, loudness: Double?, truePeak = -Double.infinity, limited = 0.0
        /// Nil, or that the target was not reached.
        public var note: String?
    }

    /// Whether an export may go there at all.
    public static func refusal(_ url: URL, sources: [URL], known: Set<FileID> = []) -> String? {
        if Store.isInProject(url) { return "An export cannot go into a project. Choose another folder." }
        var a = stat(), b = stat()
        if let id = FileID(url), known.contains(id) { return "“\(url.lastPathComponent)” is a sound that you have imported. It is not replaced. Choose another name." }
        if stat(url.path, &a) == 0 { for s in sources where stat(s.path, &b) == 0 && a.st_dev == b.st_dev && a.st_ino == b.st_ino { return "“\(url.lastPathComponent)” is a sound that you have imported. It is not replaced. Choose another name." } }
        return nil
    }

    /// Writes one file: the mix, or only one track. `replaces`: the user has agreed.
    public static func run(_ p: Project, _ sources: Sources, _ range: Range<Int>, track: Int? = nil, to url: URL, replaces: Bool, _ s: ExportSettings, progress: (Double) -> Bool = { _ in true }) throws -> Outcome {
        guard !range.isEmpty else { throw Trouble(.format, "There is nothing to export.") }
        var out = Outcome(), boost = 0.0, turns = 1.0
        let isAimed = s.target != nil && track == nil
        if let target = s.target, track == nil {
            for round in 0..<4 {
                guard let (m, limited) = Listen.measure(p, sources, from: range.lowerBound, to: range.upperBound, boost: boost, progress: { progress(0.6 * (turns - 1 + $0) / (turns + 1)) }) else { throw broken(p, sources, progress) }
                guard let now = m.integrated else { throw Trouble(.format, "It is too quiet or too short to measure its loudness. Export without a target.") }
                out.loudness = now; out.truePeak = m.truePeakDB; out.limited = limited
                let step = target - now
                if abs(step) <= 0.1 { break }
                if round == 3 { out.note = "The limiter allows only \(now.formatted(.number.precision(.fractionLength(1)))) LUFS. More would sound crushed."; break }
                boost += step
                if boost > 40 { throw Trouble(.format, "It is far too quiet for this target.") }
                // Without the limiter's help the result is certain
                if p.master.limits ? m.truePeakDB + step < p.master.ceiling - 0.2 && limited == 0 : true { out.loudness = now + step; out.truePeak += step; break }
                turns += 1
            }
        }
        let rate = s.rate(of: p), hidden = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).\(s.kind.rawValue)"), info = s.writesInfo ? p.info : nil
        defer { unlink(hidden.path) }
        let frames = Resampler.length(range.count, from: p.rate, to: rate)
        let need = Int64(frames) * Int64(s.kind == .m4a ? 1 : 2 * s.bits / 8)
        guard s.kind != .aiff || need < 4_294_000_000 else { throw Trouble(.format, "An AIFF file can hold 4 GB at most, and this would be \(need / 1_000_000_000) GB. Choose WAV or FLAC.") }
        if let free = Store.freeSpace(url.deletingLastPathComponent()), free < need + 50_000_000 { throw Trouble(.disk, "There is not enough room on the disk. About \(need / 1_000_000) MB are needed.") }
        var sink: any SoundSink = switch s.kind {
        case .wav, .aiff: try PlainSink(hidden, isWAV: s.kind == .wav, bits: s.bits, rate: rate, info: info)
        case .flac: try FlacSink(hidden, bits: s.bits, rate: rate, info: info)
        case .m4a: try AACSink(hidden, kbps: s.kbps, rate: rate, info: info)
        }
        let mixer = Mixer(p, sources, at: range.lowerBound, boost: boost, only: track), n = 8192, turn = rate == p.rate ? nil : Resampler(from: p.rate, to: rate, channels: 2)
        var meter = LoudnessMeter(p.rate), l = [Float](repeating: 0, count: n), r = l, at = range.lowerBound, both = [Float](repeating: 0, count: 2 * n)
        func put(_ q: UnsafePointer<Float>, _ k: Int) throws {
            var a = [Float](repeating: 0, count: k), b = a
            for i in 0..<k { a[i] = q[2 * i]; b[i] = q[2 * i + 1] }
            try sink.add(a, b, k)
            out.frames += k
        }
        while at < range.upperBound {
            let k = min(n, range.upperBound - at)
            mixer.next(k, &l, &r)
            guard !mixer.isBroken else { throw Trouble(.disk, "A sound of the project could not be read, so nothing was exported.") }
            meter.add(l, r, k)
            if let turn { for i in 0..<k { both[2 * i] = l[i]; both[2 * i + 1] = r[i] }; try turn.feed(both, frames: k, put) } else { try sink.add(l, r, k); out.frames += k }
            at += k
            let x = Double(at - range.lowerBound) / Double(range.count)
            guard progress(isAimed ? 0.6 + 0.4 * x : x) else { throw Trouble(.stopped, "Stopped. Nothing was exported.") }
        }
        try turn?.finish(put)
        try sink.finish()
        if !isAimed { out.loudness = meter.integrated }
        out.truePeak = meter.truePeakDB
        out.limited = mixer.limited

        // On the disk, readable and complete, before it gets its name
        let fd = Darwin.open(hidden.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0, fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0 else { let e = errno; if fd >= 0 { close(fd) }; throw Trouble(.disk, "The file could not be written safely: \(reason(e)).") }
        close(fd)
        guard let check = try? AVAudioFile(forReading: hidden), abs(Int(check.length) - frames) <= (s.kind == .m4a ? 4096 : 0), out.frames == frames else { throw Trouble(.disk, "The file did not become complete, so it was thrown away. Try again.") }
        if replaces {
            guard rename(hidden.path, url.path) == 0 else { throw Trouble(.disk, "“\(url.lastPathComponent)” could not be replaced: \(reason()).") }
        } else if renamex_np(hidden.path, url.path, UInt32(RENAME_EXCL)) != 0 {
            guard errno != EEXIST, errno == ENOTSUP || errno == EINVAL, access(url.path, F_OK) != 0, rename(hidden.path, url.path) == 0 else { throw Trouble(.disk, "“\(url.lastPathComponent)” is already there, or could not be written.") }
        }
        return out
    }
    private static func broken(_ p: Project, _ s: Sources, _ progress: (Double) -> Bool) -> Trouble {
        progress(0) ? Trouble(.disk, "A sound of the project could not be read, so nothing was exported.") : Trouble(.stopped, "Stopped. Nothing was exported.")
    }

    /// A file name for a track that no other track and nothing in the folder has.
    public static func names(_ p: Project, base: String, _ kind: ExportSettings.Kind) -> [(track: Int, name: String)] {
        var used = Set<String>()
        return p.tracks.filter { t in p.isHeard(t) && t.clips.contains { !$0.isOff } }.enumerated().map { i, t in
            let clean = String(t.name.map { "/:\\\n\r\0".contains($0) ? "-" : $0 }.prefix(80)), first = "\(base) \(i + 1) \(clean)"
            var name = first, k = 2
            while !used.insert(name.lowercased()).inserted { name = "\(first) \(k)"; k += 1 }
            return (t.id, name + "." + kind.rawValue)
        }
    }
}
