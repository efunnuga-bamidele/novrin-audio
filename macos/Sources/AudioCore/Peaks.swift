import Foundation

/// The picture of a sound: lowest, highest and mean power of each 256 samples, and the same for 4, 16, … times as many.
public struct Peaks: Sendable, Equatable {
    public static let step = 256
    static let scale: Float = 16_000
    public struct One: Equatable, Sendable {
        /// ±1 is ±16,000; `level` in hundredths of a dB.
        public var low: Int16, high: Int16, level: Int16
        public static let quiet = One(low: 0, high: 0, level: -20_000)
    }
    public private(set) var levels: [[One]] = [[]]
    public private(set) var length = 0
    public init() {}

    public mutating func add(_ more: [One], length: Int) {
        self.length = length
        levels[0] += more
        var k = 0
        while levels[k].count >= 4 {
            if levels.count == k + 1 { levels.append([]) }
            let from = levels[k + 1].count, full = levels[k].count / 4
            guard from < full else { break }
            for i in from..<full { levels[k + 1].append(Self.join(levels[k][(4 * i)..<(4 * i + 4)])) }
            k += 1
        }
    }
    static func join(_ s: ArraySlice<One>) -> One {
        var o = One(low: .max, high: .min, level: 0), power = 0.0
        for x in s { o.low = min(o.low, x.low); o.high = max(o.high, x.high); power += pow(10, Double(x.level) / 1000) }
        o.level = level(power / Double(s.count))
        return o
    }
    static func level(_ power: Double) -> Int16 { Int16((1000 * log10(max(power, 1e-20))).clamped(-20_000, 6000)) }

    /// Lowest and highest between two places of the sound, −1 to 1. Looks at few numbers, however long the piece is.
    public func range(_ a: Int, _ b: Int) -> (Float, Float)? {
        guard b > 0, a < length, b > a, !levels[0].isEmpty else { return nil }
        let span = (b - a) / Self.step
        var k = 0, size = 1
        while k + 1 < levels.count, size * 4 <= span, !levels[k + 1].isEmpty { k += 1; size *= 4 }
        let first = max(0, a) / (Self.step * size), last = (b - 1) / (Self.step * size), all = levels[k]
        guard first <= last else { return nil }
        // The last incomplete group has no larger one
        if last >= all.count, k > 0 { return fine(a, b) }
        guard first < all.count else { return nil }
        var lo = Int16.max, hi = Int16.min
        for x in all[first...min(last, all.count - 1)] { lo = min(lo, x.low); hi = max(hi, x.high) }
        return (Float(lo) / Self.scale, Float(hi) / Self.scale)
    }
    private func fine(_ a: Int, _ b: Int) -> (Float, Float)? {
        let all = levels[0], first = max(0, a) / Self.step, last = min((b - 1) / Self.step, all.count - 1)
        guard first <= last else { return nil }
        var lo = Int16.max, hi = Int16.min, i = first
        let stride = max(1, (last - first) / 4096)
        while i <= last { lo = min(lo, all[i].low); hi = max(hi, all[i].high); i += stride }
        return (Float(lo) / Self.scale, Float(hi) / Self.scale)
    }

    // MARK: On the disk

    public func data() -> Data {
        var d = Data("NAP1".utf8)
        withUnsafeBytes(of: Int64(length).littleEndian) { d.append(contentsOf: $0) }
        levels[0].withUnsafeBytes { d.append(contentsOf: $0) }
        return d
    }
    /// Nil when it does not belong to a sound of this length.
    public init?(_ d: Data, length n: Int) {
        guard d.count == 12 + (n + Self.step - 1) / Self.step * 6, d.prefix(4) == Data("NAP1".utf8) else { return nil }
        let size = d.dropFirst(4).prefix(8).reversed().reduce(Int64(0)) { $0 << 8 | Int64($1) }
        guard size == n else { return nil }
        var all = [One](repeating: .quiet, count: (d.count - 12) / 6)
        _ = all.withUnsafeMutableBytes { d.copyBytes(to: $0, from: (d.startIndex + 12)..<d.endIndex) }
        add(all, length: n)
    }
    /// The kept picture, or a new one.
    public static func of(_ url: URL, stop: () -> Bool = { false }) throws(Trouble) -> Peaks {
        let s = try SoundReader(url), kept = url.deletingPathExtension().appendingPathExtension("peaks")
        if let size = try? kept.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), size.isRegularFile == true, (size.fileSize ?? .max) < 200 << 20, let d = try? Data(contentsOf: kept), let p = Peaks(d, length: s.length) { return p }
        var p = Peaks(), m = PeakMaker(channels: s.channels), at = 0
        var b = [Float](repeating: 0, count: 65_536 * s.channels)
        while at < s.length {
            if stop() { throw Trouble(.stopped, "Stopped.") }
            guard let n = b.withUnsafeMutableBufferPointer({ s.raw(at, 65_536, $0.baseAddress!) }), n > 0 else { throw Trouble(.disk, "The sound cannot be read.") }
            b.withUnsafeBufferPointer { m.add($0.baseAddress!, n) }
            at += n
        }
        m.finish()
        p.add(m.take(), length: s.length)
        try? p.data().write(to: kept, options: .atomic)
        return p
    }
}

/// Makes the picture while sound goes by.
struct PeakMaker {
    let channels: Int
    private var made: [Peaks.One] = []
    private var lo: Float = 0, hi: Float = 0, power: Float = 0, n = 0
    init(channels: Int) { self.channels = channels }
    mutating func add(_ p: UnsafePointer<Float>, _ frames: Int) {
        var i = 0
        while i < frames {
            let k = min(frames - i, Peaks.step - n)
            for x in UnsafeBufferPointer(start: p + i * channels, count: k * channels) { lo = min(lo, x); hi = max(hi, x); power += x * x }
            n += k
            i += k
            if n == Peaks.step { close() }
        }
    }
    private mutating func close() {
        func whole(_ x: Float) -> Int16 { Int16((x * Peaks.scale).clamped(-32_000, 32_000)) }
        made.append(.init(low: whole(lo), high: whole(hi), level: Peaks.level(Double(power) / Double(n * channels))))
        (lo, hi, power, n) = (0, 0, 0, 0)
    }
    mutating func finish() { if n > 0 { close() } }
    mutating func take() -> [Peaks.One] { defer { made = [] }; return made }
}
