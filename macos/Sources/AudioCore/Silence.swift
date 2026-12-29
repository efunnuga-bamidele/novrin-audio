import Foundation

/// Finds long silences from the pictures of the sounds, without reading the sounds.
public enum Silence {
    public struct Settings: Equatable, Sendable {
        /// In dB; shortest pause that is cut and what stays of it at each side, in seconds.
        public var threshold = -45.0, shortest = 1.0, keeps = 0.25
        public init() {}
    }
    /// The stretches that would go, in order. A sound without a picture counts as loud. Nil when stopped.
    public static func find(_ p: Project, _ peaks: [Int: Peaks], _ s: Settings, stop: () -> Bool = { false }) -> [(Int, Int)]? {
        let end = p.heardLength, step = Peaks.step
        guard end > 0 else { return [] }
        var loud = [Bool](repeating: false, count: end / step + 2)
        for t in p.tracks where p.isHeard(t) {
            for c in t.clips where !c.isOff {
                let limit = Int16(((s.threshold - c.gain) * 100).clamped(-32_000, 32_000)), all = peaks[c.sound]?.levels[0]
                var i = 0
                while i < c.length {
                    if i & 0xFFFFF < step, stop() { return nil }
                    // Up to the next step of the picture, or the seam of a repeat
                    let at = c.source(i), n = min(step - at % step, c.length - i, c.loop > 0 ? c.offset + c.loop - at : .max)
                    if all.map({ at / step >= $0.count || $0[at / step].level >= limit }) ?? true { for k in ((c.start + i) / step)...((c.start + i + n - 1) / step) where k < loud.count { loud[k] = true } }
                    i += n
                }
            }
        }
        var out: [(Int, Int)] = [], k = 0
        let keep = Int(s.keeps * Double(p.rate)), shortest = Int(s.shortest * Double(p.rate)), blocks = (end + step - 1) / step
        while k < blocks {
            guard !loud[k] else { k += 1; continue }
            var e = k
            while e < blocks, !loud[e] { e += 1 }
            let a = k * step, b = min(e * step, end)
            if b - a >= shortest {
                let from = k == 0 ? 0 : a + keep, to = e == blocks ? end : b - keep
                if to - from > step { out.append((from, to)) }
            }
            k = e
        }
        return out
    }
}
