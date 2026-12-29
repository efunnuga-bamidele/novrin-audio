import Foundation

/// The highest value of the last `n`.
struct SlidingMax {
    private var values: [Float], places: [Int], head = 0, count = 0, t = 0
    private let n: Int
    init(_ n: Int) { self.n = n; values = .init(repeating: 0, count: n + 1); places = .init(repeating: 0, count: n + 1) }
    @inline(__always) mutating func next(_ x: Float) -> Float {
        let size = n + 1
        if count > 0, places[head] <= t - n { head = (head + 1) % size; count -= 1 }
        while count > 0, values[(head + count - 1) % size] <= x { count -= 1 }
        let k = (head + count) % size
        values[k] = x; places[k] = t
        count += 1
        t += 1
        return values[head]
    }
}

final class GateStage: Stage {
    let latency: Int, memory: Int
    private let threshold: Float, floor: Float, up: Float, down: Float
    private var most: SlidingMax, delay: Delay, g: Float
    init(_ e: Effects.Gate, _ rate: Int) {
        let r = Double(rate)
        latency = rate / 200
        memory = rate * 3 / 2
        threshold = Float(gain(e.threshold)); floor = Float(gain(-e.amount))
        up = Float(1 - exp(-1 / (r * 0.001))); down = Float(1 - exp(-1 / (r * 0.1)))
        most = SlidingMax(latency + rate * 3 / 20)
        delay = Delay(latency)
        g = Float(gain(-e.amount))
    }
    func process(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, _ n: Int, at: Int) {
        for i in 0..<n {
            let want = most.next(max(abs(l[i]), abs(r[i]))) >= threshold ? 1 : floor
            g += (want - g) * (want > g ? up : down)
            if abs(g - want) < 1e-5 { g = want }
            delay.swap(&l[i], &r[i])
            l[i] *= g; r[i] *= g
        }
    }
}

final class CompressorStage: Stage {
    let latency = 0, memory: Int
    private let e: Effects.Compressor, up: Double, down: Double, fall: Float, make: Double
    private var level: Float = 0, cut = 0.0
    init(_ e: Effects.Compressor, _ rate: Int) {
        self.e = e
        let r = Double(rate)
        up = 1 - exp(-1000 / (r * e.attack)); down = 1 - exp(-1000 / (r * e.release))
        // The level follows the tops of the waves
        fall = Float(exp(-1 / (r * 0.03)))
        make = gain(e.makeUp)
        memory = Int(r * (0.5 + 12 * max(e.release, e.attack) / 1000))
    }
    /// How much a steady level is turned down, in dB. With a soft knee of 6 dB.
    static func curve(_ db: Double, _ e: Effects.Compressor) -> Double {
        let over = db - e.threshold, k = 1 - 1 / e.ratio
        return over <= -3 ? 0 : over >= 3 ? over * k : (over + 3) * (over + 3) / 12 * k
    }
    func process(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, _ n: Int, at: Int) {
        let low = Float(gain(max(-59.9, e.threshold - 3)))
        for i in 0..<n {
            level = max(max(abs(l[i]), abs(r[i])), level * fall)
            let want = level < low ? 0 : Self.curve(20 * log10(Double(level)), e)
            cut += (want - cut) * (want > cut ? up : down)
            let g = Float((cut < 1e-6 ? 1 : exp(cut * -0.11512925464970229)) * make)
            l[i] *= g; r[i] *= g
        }
    }
}

/// Brings speech to one loudness. Looks 3 seconds to both sides and at nothing else.
final class EvenStage: Stage {
    static let reach = 30
    let latency: Int, memory: Int
    private let block: Int, target: Double, most: Double, weights: [Double]
    private var kl: KWeighting, kr: KWeighting, sum = 0.0, delay: Delay
    /// Power of the last blocks, by their number.
    private var powers = [Double](repeating: 0, count: 2 * EvenStage.reach + 1)
    private var now = 1.0, next = 1.0
    private var isAligned = false, isWhole = false
    init(_ e: Effects.Even, _ rate: Int) {
        block = rate / 10
        latency = (Self.reach + 2) * block - block / 2
        memory = (2 * Self.reach + 6) * block
        target = e.target; most = e.most
        weights = (0...(2 * Self.reach)).map { 0.5 + 0.5 * cos(.pi * Double($0 - Self.reach) / Double(Self.reach + 1)) }
        kl = KWeighting(rate); kr = KWeighting(rate)
        delay = Delay((Self.reach + 2) * block - block / 2)
    }
    func process(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, _ n: Int, at: Int) {
        for i in 0..<n {
            let k = (((at + i) % block) + block) % block
            if k == 0 { close() }
            let x = kl(Double(l[i])), y = kr(Double(r[i]))
            sum += x * x + y * y
            delay.swap(&l[i], &r[i])
            let g = Float(now + (next - now) * (Double(k) / Double(block)))
            l[i] *= g; r[i] *= g
        }
    }
    /// A tenth of a second is over. What goes out from now on lies between two blocks whose surroundings are known.
    private func close() {
        // The first one may have begun in its middle
        if isWhole { powers.removeFirst(); powers.append(sum / Double(block)) }
        isWhole = true
        sum = 0
        now = next
        next = factor()
    }
    private func factor() -> Double {
        let top = LoudnessMeter.lufs(powers.max()!)
        // Pauses do not count, nor what is far below the rest
        let gate = max(-60, top - 20)
        var w = 0.0, p = 0.0
        for (k, x) in powers.enumerated() where LoudnessMeter.lufs(x) > gate { w += weights[k]; p += weights[k] * x }
        guard w > 0 else { return 1 }
        let want = (target - LoudnessMeter.lufs(p / w)).clamped(-most, most)
        return gain(want * min(1, w / 5))
    }
}

/// Nothing leaves it above the ceiling, not even between the samples.
final class LimiterStage: Stage {
    let latency: Int, memory: Int
    private let ceiling: Float, width: Int, back: Float
    private var peak = TruePeak(), most: SlidingMax, delay: Delay, hold: Float = 1
    private var ring: [Double], place = 0, sum: Double
    /// The deepest it has gone, as a factor.
    private(set) var least: Float = 1
    init(ceiling db: Double, _ rate: Int) {
        width = rate / 200
        latency = width + TruePeak.delay + 4
        memory = rate * 2
        // A little room for what lies between the samples after the change
        ceiling = Float(gain(db - 0.05))
        back = Float(1 - exp(-1 / (Double(rate) * 0.08)))
        most = SlidingMax(width + 8)
        delay = Delay(latency)
        ring = .init(repeating: 1, count: width)
        sum = Double(width)
    }
    func process(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, _ n: Int, at: Int) {
        for i in 0..<n {
            let p = most.next(peak.next(l[i], r[i])), want = p > ceiling ? ceiling / p : 1
            hold = want < hold ? want : hold + (want - hold) * back
            if want == 1, hold > 0.99999 { hold = 1 }
            // The mean over the time it looks ahead: a smooth way down that is there in time
            sum += Double(hold) - ring[place]
            ring[place] = Double(hold)
            place += 1
            if place == width { place = 0 }
            let g = Float(sum / Double(width))
            least = min(least, g)
            delay.swap(&l[i], &r[i])
            l[i] *= g; r[i] *= g
        }
    }
}
