import Foundation

/// One step of a track. Works in place, on both channels. What comes out is late by `latency`.
/// `at` is the project time of the first sample that comes in. The result never depends on how the sound is cut into pieces.
protocol Stage: AnyObject {
    var latency: Int { get }
    /// What lies further back has no influence (under −100 dB).
    var memory: Int { get }
    func process(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, _ n: Int, at: Int)
}

struct Biquad {
    var b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0
    private var x1 = 0.0, x2 = 0.0
    init(_ b0: Double, _ b1: Double, _ b2: Double, _ a0: Double, _ a1: Double, _ a2: Double) { self.b0 = b0 / a0; self.b1 = b1 / a0; self.b2 = b2 / a0; self.a1 = a1 / a0; self.a2 = a2 / a0 }
    @inline(__always) mutating func callAsFunction(_ x: Double) -> Double {
        // Two states are enough
        let y = b0 * x + x1
        x1 = b1 * x - a1 * y + x2
        x2 = b2 * x - a2 * y
        return y
    }
    /// How much it lets through, in dB.
    func response(_ hz: Double, _ rate: Double) -> Double {
        let w = 2 * Double.pi * hz / rate
        func power(_ a: Double, _ b: Double, _ c: Double) -> Double { let re = a + b * cos(w) + c * cos(2 * w), im = b * sin(w) + c * sin(2 * w); return re * re + im * im }
        return 10 * log10(power(b0, b1, b2) / power(1, a1, a2))
    }

    // After the “Audio EQ Cookbook” of Robert Bristow-Johnson
    static func highPass(_ hz: Double, q: Double, _ rate: Double) -> Biquad {
        let w = 2 * Double.pi * hz / rate, a = sin(w) / (2 * q), c = cos(w)
        return Biquad((1 + c) / 2, -(1 + c), (1 + c) / 2, 1 + a, -2 * c, 1 - a)
    }
    static func notch(_ hz: Double, width: Double, _ rate: Double) -> Biquad {
        let w = 2 * Double.pi * hz / rate, a = sin(w) * width / (2 * hz), c = cos(w)
        return Biquad(1, -2 * c, 1, 1 + a, -2 * c, 1 - a)
    }
    static func bell(_ hz: Double, _ db: Double, q: Double, _ rate: Double) -> Biquad {
        let w = 2 * Double.pi * hz / rate, k = pow(10, db / 40), a = sin(w) / (2 * q), c = cos(w)
        return Biquad(1 + a * k, -2 * c, 1 - a * k, 1 + a / k, -2 * c, 1 - a / k)
    }
    static func shelf(_ hz: Double, _ db: Double, high: Bool, _ rate: Double) -> Biquad {
        let w = 2 * Double.pi * hz / rate, k = pow(10, db / 40), c = high ? -cos(w) : cos(w), a = sin(w) / 2 * 2.0.squareRoot(), s = 2 * k.squareRoot() * a, m = high ? -1.0 : 1.0
        return Biquad(k * ((k + 1) - (k - 1) * c + s), m * 2 * k * ((k - 1) - (k + 1) * c), k * ((k + 1) - (k - 1) * c - s),
                      (k + 1) + (k - 1) * c + s, m * -2 * ((k - 1) + (k + 1) * c), (k + 1) + (k - 1) * c - s)
    }
}

/// Filters one after the other: low cut, hum and equaliser.
final class FilterStage: Stage {
    let latency = 0, memory: Int
    private var left: [Biquad], right: [Biquad]
    init(_ f: [Biquad], memory: Int) { left = f; right = f; self.memory = memory }
    func process(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, _ n: Int, at: Int) {
        for k in left.indices {
            var a = left[k], b = right[k]
            for i in 0..<n { l[i] = Float(a(Double(l[i]))); r[i] = Float(b(Double(r[i]))) }
            left[k] = a
            right[k] = b
        }
    }
    static func lowCut(_ e: Effects.LowCut, _ rate: Int) -> FilterStage {
        FilterStage([0.541196100146197, 1.306562964876377].map { .highPass(e.hz, q: $0, Double(rate)) }, memory: Int(Double(rate) * 12 / (2 * .pi * e.hz * 0.38)))
    }
    static func hum(_ e: Effects.Hum, _ rate: Int) -> FilterStage {
        FilterStage((1...e.count).map { Double($0) * e.hz }.filter { $0 < Double(rate) * 0.45 }.map { .notch($0, width: 3, Double(rate)) }, memory: rate * 3 / 2)
    }
    static func bands(_ e: Effects.Equaliser, _ rate: Int) -> [Biquad] {
        let r = Double(rate)
        return [e.low == 0 ? nil : Biquad.shelf(e.lowHz, e.low, high: false, r), e.mid == 0 ? nil : .bell(e.midHz, e.mid, q: 1, r),
                e.highMid == 0 ? nil : .bell(e.highMidHz, e.highMid, q: 1, r), e.high == 0 ? nil : .shelf(e.highHz, e.high, high: true, r)].compactMap { $0 }
    }
    static func equaliser(_ e: Effects.Equaliser, _ rate: Int) -> FilterStage { FilterStage(bands(e, rate), memory: rate / 2) }
}
extension Effects.Equaliser {
    /// The curve that is drawn, in dB.
    public func response(_ hz: Double, rate: Int) -> Double { FilterStage.bands(self, rate).reduce(0) { $0 + $1.response(hz, Double(rate)) } }
}

/// Holds sound back by some samples.
struct Delay {
    private var l: [Float], r: [Float], i = 0
    init(_ n: Int) { l = Array(repeating: 0, count: n); r = l }
    @inline(__always) mutating func swap(_ a: inout Float, _ b: inout Float) {
        guard !l.isEmpty else { return }
        let x = l[i], y = r[i]
        l[i] = a; r[i] = b
        a = x; b = y
        i += 1
        if i == l.count { i = 0 }
    }
}
