import AVFoundation

/// Reads what macOS can read and writes a copy at the rate of the project. The source is opened for reading only.
public enum Importer {
    public struct Result: Sendable { public let sound: Sound; public let peaks: Peaks }

    /// Works on the thread it is called on; that must not be the window's.
    public static func run(_ url: URL, rate: Int, into folder: URL, progress: (Double) -> Bool) throws(Trouble) -> Result {
        let name = String(url.deletingPathExtension().lastPathComponent.prefix(Limits.name))
        guard let v = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), v.isRegularFile == true else { throw Trouble(.gone, "“\(url.lastPathComponent)” is not there, or it is not a file.") }
        guard (v.fileSize ?? 0) > 0 else { throw Trouble(.damaged, "“\(url.lastPathComponent)” is empty.") }
        let file: AVAudioFile
        do { file = try AVAudioFile(forReading: url) } catch { throw Trouble(.format, "macOS cannot read “\(url.lastPathComponent)” as sound. It may be damaged, protected, or of another kind.") }
        let f = file.processingFormat, channels = Int(f.channelCount)
        guard f.sampleRate.isFinite, (1000...768_000).contains(f.sampleRate), f.sampleRate == f.sampleRate.rounded() else { throw Trouble(.format, "“\(url.lastPathComponent)” has an unusual sample rate that is not possible here.") }
        guard (1...2).contains(channels) else { throw Trouble(.format, "“\(url.lastPathComponent)” has \(channels) channels. Only sounds with one or two channels can be used.") }
        let from = Int(f.sampleRate), longest = Limits.hours * 3600 * from
        // What the file says is only used for the progress and an early no
        let said = max(0, file.length)
        guard said <= longest else { throw Trouble(.format, "“\(url.lastPathComponent)” is longer than \(Limits.hours) hours.") }
        let need = Int64(Double(said) / f.sampleRate * Double(rate) * 4 * Double(channels))
        if let free = Store.freeSpace(folder), free < need + 200_000_000 { throw Trouble(.disk, "There is not enough room on the disk for “\(url.lastPathComponent)”. It needs \(need / 1_000_000) MB in the project.") }

        let target = folder.appendingPathComponent(Project.newSoundName())
        let out = try SoundWriter(target, rate: rate, channels: channels)
        var done = false
        defer { if !done { unlink(target.path) } }
        guard let b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: 32_768) else { throw Trouble(.format, "The sound could not be read.") }
        let turn = from == rate ? nil : Resampler(from: from, to: rate, channels: channels)
        var maker = PeakMaker(channels: channels), peaks = Peaks(), at = 0
        var flat = [Float](repeating: 0, count: 32_768 * channels)
        func put(_ p: UnsafePointer<Float>, _ n: Int) throws {
            try out.append(p, frames: n)
            maker.add(p, n)
        }
        do {
            while true {
                b.frameLength = 0
                // At the end some kinds of file give an error instead of nothing
                do { try file.read(into: b, frameCount: 32_768) } catch {
                    if at > 0, at >= said { break }
                    throw Trouble(.damaged, "“\(url.lastPathComponent)” is damaged: it can be read only up to \(TimeText.short(at, from)).")
                }
                let n = Int(b.frameLength)
                guard n > 0, let c = b.floatChannelData else { break }
                at += n
                guard at <= longest else { throw Trouble(.format, "“\(url.lastPathComponent)” is longer than \(Limits.hours) hours.") }
                for k in 0..<channels { for i in 0..<n { let x = c[k][i * b.stride]; flat[i * channels + k] = abs(x) <= 1000 ? x : 0 } }
                try flat.withUnsafeBufferPointer { p in if let turn { try turn.feed(p.baseAddress!, frames: n, put) } else { try put(p.baseAddress!, n) } }
                guard progress(said > 0 ? min(1, Double(at) / Double(said)) : 0) else { throw Trouble(.stopped, "Stopped.") }
            }
            try turn?.finish(put)
        } catch { throw error as? Trouble ?? Trouble(.disk, error.localizedDescription) }
        guard at > 0, out.frames > 0 else { throw Trouble(.damaged, "There is no sound in “\(url.lastPathComponent)”.") }
        guard out.finish() else { throw Trouble(.disk, "The sound could not be written safely.") }
        maker.finish()
        peaks.add(maker.take(), length: out.frames)
        try? peaks.data().write(to: target.deletingPathExtension().appendingPathExtension("peaks"), options: .atomic)
        done = true
        return Result(sound: Sound(id: 0, file: target.lastPathComponent, name: name, channels: channels, length: out.frames), peaks: peaks)
    }
}

/// Times in words and figures.
public enum TimeText {
    /// 1:02:03.456
    public static func full(_ at: Int, _ rate: Int) -> String {
        let ms = Int((Double(abs(at)) / Double(rate) * 1000).rounded()), h = ms / 3_600_000, m = ms / 60_000 % 60, s = ms / 1000 % 60
        return (at < 0 ? "−" : "") + (h > 0 ? "\(h):" + String(format: "%02d", m) : "\(m)") + String(format: ":%02d.%03d", s, ms % 1000)
    }
    /// 1:02:03
    public static func short(_ at: Int, _ rate: Int) -> String { String(full(at / rate * rate, rate).dropLast(4)) }
    /// In words, for VoiceOver.
    public static func spoken(_ at: Int, _ rate: Int) -> String {
        let t = Double(at) / Double(rate), h = Int(t / 3600), m = Int(t / 60) % 60, s = (t.truncatingRemainder(dividingBy: 60) * 10).rounded() / 10
        return [h > 0 ? "\(h) h" : "", m > 0 ? "\(m) min" : "", "\(s.formatted()) s"].filter { !$0.isEmpty }.joined(separator: " ")
    }
    /// Reads `1:02:03.5`, `62.5` or `1 min`. Also takes a comma as the decimal sign.
    public static func read(_ s: String, _ rate: Int) -> Int? {
        let parts = s.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".").split(separator: ":", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var t = 0.0
        for (i, p) in parts.enumerated() {
            guard !p.isEmpty, p.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }), let x = Double(p), i == 0 || x < 60, i == parts.count - 1 || !p.contains(".") else { return nil }
            t = t * 60 + x
        }
        guard t <= Double(Limits.hours * 3600) else { return nil }
        return Int((t * Double(rate)).rounded())
    }
}
