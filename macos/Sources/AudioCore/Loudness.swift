import Foundation

/// The K-weighting of ITU-R BS.1770 for one channel, worked out for any rate from its analogue form.
struct KWeighting {
    private(set) var shelf: Biquad, cut: Biquad
    init(_ rate: Int) {
        let r = Double(rate)
        do {
            let k = tan(.pi * 1681.974450955533 / r), q = 0.7071752369554196, h = pow(10, 3.999843853973347 / 20), b = pow(h, 0.4996667741545416)
            shelf = Biquad(h + b * k / q + k * k, 2 * (k * k - h), h - b * k / q + k * k, 1 + k / q + k * k, 2 * (k * k - 1), 1 - k / q + k * k)
        }
        let k = tan(.pi * 38.13547087602444 / r), q = 0.5003270373238773, a0 = 1 + k / q + k * k
        // The numbers in front stay 1, −2, 1 as in the paper
        cut = Biquad(a0, -2 * a0, a0, a0, 2 * (k * k - 1), 1 - k / q + k * k)
    }
    @inline(__always) mutating func callAsFunction(_ x: Double) -> Double { cut(shelf(x)) }
}

/// Loudness and true peak of what goes by.
public struct LoudnessMeter {
    private var l: KWeighting, r: KWeighting
    private let hop: Int
    private var n = 0, sum = 0.0
    /// Mean power of each tenth of a second.
    private var hops: [Double] = []
    /// Power of the blocks of 400 ms, in steps of 0.1 LU: enough for hours, and the size stays the same.
    private var count = [Int](repeating: 0, count: 1000), power = [Double](repeating: 0, count: 1000)
    private var peak = TruePeak()
    public private(set) var truePeak: Float = 0

    public init(_ rate: Int) { l = KWeighting(rate); r = KWeighting(rate); hop = rate / 10 }

    public mutating func add(_ a: UnsafePointer<Float>, _ b: UnsafePointer<Float>, _ count: Int) {
        for i in 0..<count {
            let x = l(Double(a[i])), y = r(Double(b[i]))
            sum += x * x + y * y
            n += 1
            truePeak = max(truePeak, peak.next(a[i], b[i]))
            if n == hop { close() }
        }
    }
    private mutating func close() {
        hops.append(sum / Double(hop))
        if hops.count > 30 { hops.removeFirst() }
        (n, sum) = (0, 0)
        guard let p = mean(4) else { return }
        let x = Self.lufs(p)
        guard x > -70 else { return }
        let k = min(999, Int((x + 70) * 10))
        count[k] += 1
        power[k] += p
    }
    private func mean(_ n: Int) -> Double? { hops.count < n ? nil : hops.suffix(n).reduce(0, +) / Double(n) }
    static func lufs(_ power: Double) -> Double { -0.691 + 10 * log10(max(power, 1e-30)) }

    /// Of the last 400 ms and the last 3 s.
    public var momentary: Double? { mean(4).map(Self.lufs) }
    public var shortTerm: Double? { mean(30).map(Self.lufs) }
    /// Of everything, with both gates. Nil when all was silent.
    public var integrated: Double? {
        let n = count.reduce(0, +)
        guard n > 0 else { return nil }
        let gate = Self.lufs(power.reduce(0, +) / Double(n)) - 10
        var m = 0, p = 0.0
        // A step that the gate runs through is taken when its mean lies above it
        for k in count.indices where count[k] > 0 && Self.lufs(power[k] / Double(count[k])) > gate { m += count[k]; p += power[k] }
        return m > 0 ? Self.lufs(p / Double(m)) : nil
    }
    public var truePeakDB: Double { decibels(Double(truePeak)) }
}

/// The highest point between the samples: four times as many samples, with the filter of BS.1770, Annex 2.
struct TruePeak {
    static let delay = 6
    private static let a: [Float] = [0.0017089843750, 0.0109863281250, -0.0196533203125, 0.0332031250000, -0.0594482421875, 0.1373291015625, 0.9721679687500, -0.1022949218750, 0.0476074218750, -0.0266113281250, 0.0148925781250, -0.0083007812500]
    private static let b: [Float] = [-0.0291748046875, 0.0292968750000, -0.0517578125000, 0.0891113281250, -0.1665039062500, 0.4650878906250, 0.7797851562500, -0.2003173828125, 0.1015625000000, -0.0582275390625, 0.0330810546875, -0.0189208984375]
    private static let table = a + b + b.reversed() + a.reversed()
    private let t = TruePeak.table
    private var l = [Float](repeating: 0, count: 24), r = [Float](repeating: 0, count: 24), i = 0

    /// The highest value around the sample that came `delay` before.
    mutating func next(_ x: Float, _ y: Float) -> Float {
        i = i == 0 ? 11 : i - 1
        l[i] = x; l[i + 12] = x; r[i] = y; r[i + 12] = y
        // Nothing here can reach far above the samples themselves
        var most = max(abs(l[i + 6]), abs(r[i + 6]))
        l.withUnsafeBufferPointer { l in r.withUnsafeBufferPointer { r in t.withUnsafeBufferPointer { t in
            for p in 0..<4 {
                var a: Float = 0, b: Float = 0
                for k in 0..<12 { a += l[i + k] * t[12 * p + k]; b += r[i + k] * t[12 * p + k] }
                most = max(most, abs(a), abs(b))
            }
        } } }
        return most
    }
}
