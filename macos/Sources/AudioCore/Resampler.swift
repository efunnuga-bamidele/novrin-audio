import Accelerate
import Foundation

/// Brings sound to another rate. Output `n` is the source at exactly `n × up`, a whole-number fraction, so nothing adds up over hours.
public final class Resampler {
    public let channels: Int
    /// Source samples for each output sample, as a fraction.
    private let num: Int, den: Int
    private let half: Int, phases: Int, isExact: Bool
    private var table: [Float]
    private var kept: [[Float]]
    /// The place in the source of the first sample in `kept`.
    private var base: Int
    private var n = 0, whole = 0, part = 0
    private var fed = 0

    /// From `num` to `den` samples a second. For clocks that differ a little, any two lengths can be given.
    public init(from: Int, to: Int, channels: Int) {
        func gcd(_ a: Int, _ b: Int) -> Int { b == 0 ? a : gcd(b, a % b) }
        let g = gcd(from, to)
        num = from / g
        den = to / g
        self.channels = channels
        isExact = den <= 1024
        phases = isExact ? den : 1024
        // Cut off below the lower of the two rates
        let width = max(1, Double(from) / Double(to)), turns = 64.0
        half = Int((turns * width).rounded(.up))
        let cut = 0.955 / width, beta = 10.0
        func bessel(_ x: Double) -> Double { var s = 1.0, t = 1.0, k = 1.0; repeat { t *= (x / (2 * k)) * (x / (2 * k)); s += t; k += 1 } while t > s * 1e-14; return s }
        let i0 = bessel(beta), taps = 2 * half
        table = [Float](repeating: 0, count: (phases + 1) * taps)
        for p in 0...phases {
            var row = [Double](repeating: 0, count: taps), sum = 0.0
            for k in 0..<taps {
                let x = Double(k - half + 1) - Double(p) / Double(phases), w = x / Double(half)
                guard abs(w) < 1 else { continue }
                let a = Double.pi * x * cut
                row[k] = (a == 0 ? 1 : sin(a) / a) * cut * bessel(beta * (1 - w * w).squareRoot()) / i0
                sum += row[k]
            }
            for k in 0..<taps { table[p * taps + k] = Float(row[k] / sum) }
        }
        base = -(half - 1)
        kept = Array(repeating: [Float](repeating: 0, count: half - 1), count: channels)
    }

    public static func length(_ n: Int, from: Int, to: Int) -> Int { { let (q, r) = from.dividingFullWidth(n.multipliedFullWidth(by: to)); return q + (r > 0 ? 1 : 0) }() }

    /// Interleaved in, interleaved out.
    public func feed(_ p: UnsafePointer<Float>, frames: Int, _ out: (UnsafePointer<Float>, Int) throws -> Void) rethrows {
        for c in 0..<channels { kept[c].reserveCapacity(kept[c].count + frames); for i in 0..<frames { kept[c].append(p[i * channels + c]) } }
        fed += frames
        try run(until: nil, out)
    }
    /// The end of the sound.
    public func finish(_ out: (UnsafePointer<Float>, Int) throws -> Void) rethrows {
        for c in 0..<channels { kept[c] += [Float](repeating: 0, count: half + 1) }
        try run(until: Self.length(fed, from: num, to: den), out)
    }
    private func run(until end: Int?, _ out: (UnsafePointer<Float>, Int) throws -> Void) rethrows {
        let taps = 2 * half
        let have = kept[0].count
        var block = [Float](repeating: 0, count: 8192 * channels)
        while true {
            // As many as fit into one block, without looking anything up twice
            let start = (n, whole, part), room = min(8192, end.map { $0 - n } ?? .max)
            var made = 0
            table.withUnsafeBufferPointer { t in
                for c in 0..<channels {
                    (n, whole, part) = start
                    made = 0
                    kept[c].withUnsafeBufferPointer { k in
                        block.withUnsafeMutableBufferPointer { o in
                            while made < room, whole + half < base + have {
                                let from = k.baseAddress! + (whole - half + 1 - base)
                                var a: Float = 0
                                if isExact { vDSP_dotpr(from, 1, t.baseAddress! + part * taps, 1, &a, vDSP_Length(taps)) } else {
                                    let f = Double(part) / Double(den) * Double(phases), i = Int(f)
                                    var b: Float = 0
                                    vDSP_dotpr(from, 1, t.baseAddress! + i * taps, 1, &a, vDSP_Length(taps))
                                    vDSP_dotpr(from, 1, t.baseAddress! + (i + 1) * taps, 1, &b, vDSP_Length(taps))
                                    a += (b - a) * Float(f - Double(i))
                                }
                                o[made * channels + c] = a
                                made += 1
                                part += num
                                if part >= den { whole += part / den; part %= den }
                            }
                        }
                    }
                }
            }
            n = start.0 + made
            guard made > 0 else { break }
            try block.withUnsafeBufferPointer { try out($0.baseAddress!, made) }
        }
        drop()
    }
    private func drop() {
        let gone = min(whole - half + 1 - base, kept[0].count)
        guard gone > 0 else { return }
        for c in 0..<channels { kept[c].removeFirst(gone) }
        base += gone
    }
}
