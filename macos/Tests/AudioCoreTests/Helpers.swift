import AVFoundation
@testable import AudioCore

/// Invented sound. Everything the tests need is made here, nothing comes from a file of anybody.
enum Made {
    static func sine(_ hz: Double, _ db: Double, _ seconds: Double, _ rate: Int = 48_000, phase: Double = 0) -> [Float] {
        let a = pow(10, db / 20)
        return (0..<Int((seconds * Double(rate)).rounded())).map { Float(a * sin(2 * .pi * hz * Double($0) / Double(rate) + phase)) }
    }
    static func noise(_ db: Double, _ n: Int, seed: UInt64 = 1) -> [Float] {
        var g = Random(seed), a = pow(10, db / 20) * 3.0.squareRoot()
        a *= 1
        return (0..<n).map { _ in Float(a * (2 * g.next() - 1)) }
    }
    static func silence(_ n: Int) -> [Float] { Array(repeating: 0, count: n) }
}
struct Random {
    var s: UInt64
    init(_ seed: UInt64) { s = seed &* 0x9E3779B97F4A7C15 | 1 }
    mutating func next() -> Double { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return Double(s >> 11) / Double(1 << 53) }
    mutating func int(_ r: Range<Int>) -> Int { r.lowerBound + Int(next() * Double(r.count)) }
}
func rms(_ x: ArraySlice<Float>) -> Double { 10 * log10(max(1e-30, x.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(max(1, x.count)))) }
func rms(_ x: [Float]) -> Double { rms(x[...]) }
/// The strength of one tone, in dB of its amplitude.
func tone(_ x: ArraySlice<Float>, _ hz: Double, _ rate: Int = 48_000) -> Double {
    var a = 0.0, b = 0.0, w = 0.0
    for (i, v) in x.enumerated() { let h = 0.5 - 0.5 * cos(2 * .pi * Double(i) / Double(x.count)), p = 2 * .pi * hz * Double(i) / Double(rate); a += Double(v) * cos(p) * h; b += Double(v) * sin(p) * h; w += h }
    return 20 * log10(max(1e-15, 2 * (a * a + b * b).squareRoot() / w))
}
/// A project whose sounds are in memory.
struct Studio {
    var p: Project
    let all: [Int: Samples]
    init(_ sounds: [[Float]], rate: Int = 48_000, tracks: Int = 1) {
        p = Project(rate: rate)
        p.master.limits = false
        var a: [Int: Samples] = [:]
        for (i, s) in sounds.enumerated() { p.sounds.append(Sound(id: i + 1, file: String(format: "%016x.caf", i + 1), name: "Sound \(i + 1)", channels: 1, length: s.count)); a[i + 1] = Samples(s) }
        all = a
        for _ in 0..<tracks { p.addTrack() }
    }
    var sources: Sources { { [all] in all[$0] } }
    func render(_ a: Int = 0, _ n: Int, pieces: [Int] = [4096], isBefore: Bool = false) -> ([Float], [Float]) {
        let m = Mixer(p, sources, at: a, isBefore: isBefore)
        var l = [Float](repeating: 0, count: n), r = l, at = 0, k = 0
        while at < n {
            let c = min(pieces[k % pieces.count], n - at)
            l.withUnsafeMutableBufferPointer { l in r.withUnsafeMutableBufferPointer { m.next(c, l.baseAddress! + at, $0.baseAddress! + at) } }
            at += c
            k += 1
        }
        return (l, r)
    }
}
final class Temp {
    let url: URL
    init() { url = FileManager.default.temporaryDirectory.appendingPathComponent("novrin-audio-test-\(UUID().uuidString)"); try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: url) }
    /// A sound file as others make it.
    func file(_ name: String, _ channels: [[Float]], rate: Double, settings: [String: Any]? = nil) throws -> URL {
        let u = url.appendingPathComponent(name), f = AVAudioFormat(standardFormatWithSampleRate: rate, channels: AVAudioChannelCount(channels.count))!
        do {
            let file = try AVAudioFile(forWriting: u, settings: settings ?? f.settings)
            let b = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(max(1, channels[0].count)))!
            b.frameLength = AVAudioFrameCount(channels[0].count)
            for (k, c) in channels.enumerated() { for i in c.indices { b.floatChannelData![k][i] = c[i] } }
            try file.write(from: b)
        }
        return u
    }
}
func load(_ u: URL) throws -> (l: [Float], r: [Float], rate: Int) {
    let f = try AVAudioFile(forReading: u), b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length))!
    try f.read(into: b)
    let n = Int(b.frameLength), c = b.floatChannelData!
    return (Array(UnsafeBufferPointer(start: c[0], count: n)), Array(UnsafeBufferPointer(start: c[Int(f.processingFormat.channelCount) - 1], count: n)), Int(f.processingFormat.sampleRate))
}
/// Speakers that nobody hears. The test takes the sound itself, or it goes by the clock.
final class Ear: SoundOutput, @unchecked Sendable {
    typealias Pull = @Sendable (UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>, Int, Double) -> Void
    private let lock = NSLock()
    private var pull: Pull?, taken = 0, rate = 48_000, isLive: Bool, began = 0.0
    /// Seconds by which this device's clock runs away, for each second.
    var drift = 0.0
    /// The clock goes by the samples taken and not by the time of day, so that a busy Mac does not look like a device that stands still.
    var isEven = false
    var start0: Double { lock.withLock { began } }
    init(live: Bool = false) { isLive = live }
    func start(rate: Int, pull: @escaping Pull) throws {
        lock.withLock { self.pull = pull; self.rate = rate; taken = 0; began = Transport.clock }
        guard isLive else { return }
        let t = Thread { [self] in
            var l = [Float](repeating: 0, count: 480), r = l
            // First what is ready is waited for, as a real device does with its start
            Thread.sleep(forTimeInterval: 0.05)
            lock.withLock { began = Transport.clock }
            while true {
                let (p, due) = lock.withLock { (self.pull, began + Double(taken) / Double(rate) / (1 + drift)) }
                guard let p else { return }
                if Transport.clock < due { Thread.sleep(forTimeInterval: 0.001); continue }
                p(&l, &r, 480, due)
                lock.withLock { taken += 480 }
            }
        }
        t.start()
    }
    func stop() { lock.withLock { pull = nil } }
    /// The next `n` samples, waiting until they are ready. Shorter at the end.
    func take(_ n: Int, _ t: Transport, piece: Int = 480) -> (l: [Float], r: [Float]) {
        var a: [Float] = [], b: [Float] = []
        let end = Date() + 20
        while a.count < n, Date() < end {
            let (count, isDone, isBegun) = t.ready, k = min(piece, n - a.count)
            if !isBegun, !isDone, count <= 7200 { Thread.sleep(forTimeInterval: 0.0005); continue }
            if count < k { if isDone, count == 0 { break }; if !isDone { Thread.sleep(forTimeInterval: 0.0005); continue } }
            let m = min(k, count)
            var l = [Float](repeating: 0, count: m), r = l
            guard let p = lock.withLock({ pull }) else { break }
            p(&l, &r, m, isEven ? lock.withLock { taken += m; return began + Double(taken - m) / Double(rate) } : Transport.clock)
            a += l; b += r
        }
        return (a, b)
    }
}
