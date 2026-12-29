import Accelerate
import Foundation

private final class Fourier {
    let n: Int, half: Int, bits: vDSP_Length
    private let setup: FFTSetup
    var re: [Float], im: [Float]
    init(_ n: Int) { self.n = n; half = n / 2; bits = vDSP_Length(n.trailingZeroBitCount); setup = vDSP_create_fftsetup(bits, FFTRadix(kFFTRadix2))!; re = .init(repeating: 0, count: n / 2); im = re }
    deinit { vDSP_destroy_fftsetup(setup) }
    /// `re[0]` is the mean, `im[0]` the highest band. Twice the usual size.
    func forward(_ x: UnsafePointer<Float>) {
        re.withUnsafeMutableBufferPointer { a in im.withUnsafeMutableBufferPointer { b in
            var s = DSPSplitComplex(realp: a.baseAddress!, imagp: b.baseAddress!)
            x.withMemoryRebound(to: DSPComplex.self, capacity: half) { vDSP_ctoz($0, 2, &s, 1, vDSP_Length(half)) }
            vDSP_fft_zrip(setup, &s, 1, bits, FFTDirection(FFT_FORWARD))
        } }
    }
    /// What went in, times `2n`.
    func back(_ x: UnsafeMutablePointer<Float>) {
        re.withUnsafeMutableBufferPointer { a in im.withUnsafeMutableBufferPointer { b in
            var s = DSPSplitComplex(realp: a.baseAddress!, imagp: b.baseAddress!)
            vDSP_fft_zrip(setup, &s, 1, bits, FFTDirection(FFT_INVERSE))
            x.withMemoryRebound(to: DSPComplex.self, capacity: half) { vDSP_ztoc(&s, 1, $0, 2, vDSP_Length(half)) }
        } }
    }
}

/// Lowers what is not louder than a picked noise, band by band.
final class NoiseStage: Stage {
    static func size(_ rate: Int) -> Int { rate > 50_000 ? 4096 : 2048 }
    let latency: Int, memory: Int
    private let n: Int, hop: Int, bands: Int, noise: [Float], floor: Float, release: Float
    private let window: [Float]
    private var inL: [Float], inR: [Float], outL: [Float], outR: [Float], place: Int
    private let fl: Fourier, fr: Fourier
    private var mean: [Float], gains: [Float], frame: [Float]
    private var isAligned = false

    init(_ e: Effects.Noise, _ rate: Int) {
        n = Self.size(rate); hop = n / 4; bands = n / 2 + 1
        latency = n
        memory = 60 * n / 4 + n
        // Picked noise jumps around its mean; a band counts as noise up to about 5 dB above it
        noise = e.profile.map { Float(pow(10, $0 / 10) * 3 * e.strength) }
        floor = Float(gain(-e.amount))
        release = 0.7
        window = Self.window(n)
        inL = .init(repeating: 0, count: n); inR = inL; outL = inL; outR = inL
        place = 0
        fl = Fourier(n); fr = Fourier(n)
        mean = .init(repeating: 0, count: bands); gains = .init(repeating: Float(gain(-e.amount)), count: bands); frame = inL
    }
    static func window(_ n: Int) -> [Float] { (0..<n).map { Float(sin(.pi * (Double($0) + 0.5) / Double(n))) } }

    func process(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, _ count: Int, at: Int) {
        // Pieces begin at the same places of the project wherever playing starts
        if !isAligned { place = ((at % n) + n) % n; isAligned = true }
        for i in 0..<count {
            let x = l[i], y = r[i]
            l[i] = outL[place]; r[i] = outR[place]
            outL[place] = 0; outR[place] = 0
            inL[place] = x; inR[place] = y
            place += 1
            if place == n { place = 0 }
            if place % hop == 0 { piece() }
        }
    }
    /// The last `n` samples, oldest at `place`. They go out from the next sample on.
    private func piece() {
        load(inL, fl); load(inR, fr)
        let k = 1 / (2 * Float(n) * Float(n)) // both channels, and the size of the transform
        func power(_ b: Int) -> Float {
            if b == 0 { return (fl.re[0] * fl.re[0] + fr.re[0] * fr.re[0]) * k / 4 }
            if b == bands - 1 { return (fl.im[0] * fl.im[0] + fr.im[0] * fr.im[0]) * k / 4 }
            return (fl.re[b] * fl.re[b] + fl.im[b] * fl.im[b] + fr.re[b] * fr.re[b] + fr.im[b] * fr.im[b]) * k / 4
        }
        for b in 0..<bands { mean[b] = power(b) }
        var last = mean[0], before = mean[0]
        for b in 0..<bands {
            let here = mean[b], next = b + 1 < bands ? mean[b + 1] : here
            // A strong band alone is not hidden by quiet neighbours
            let p = max(here * 0.5, (before + 2 * last + 4 * here + 2 * next) / 9)
            (before, last) = (last, here)
            let s = p / max(noise[b], 1e-30)
            // From the floor at the noise to 1 at four times its power
            let want = s <= 1 ? floor : s >= 4 ? 1 : floor + (1 - floor) * (s.squareRoot() - 1)
            gains[b] = want > gains[b] ? want : max(want, gains[b] * release + want * (1 - release))
        }
        // Speech has neighbours: no lonely bands that ring
        for f in [fl, fr] {
            f.re[0] *= gains[0]; f.im[0] *= gains[bands - 1]
            for b in 1..<(bands - 1) { let g = max(gains[b], 0.5 * (gains[b - 1] + gains[b + 1]) * 0.5 + 0.5 * gains[b]); f.re[b] *= g; f.im[b] *= g }
        }
        store(fl, &outL); store(fr, &outR)
    }
    private func load(_ x: [Float], _ f: Fourier) {
        for i in 0..<n { let k = place + i; frame[i] = x[k < n ? k : k - n] * window[i] }
        frame.withUnsafeBufferPointer { f.forward($0.baseAddress!) }
    }
    private func store(_ f: Fourier, _ out: inout [Float]) {
        frame.withUnsafeMutableBufferPointer { f.back($0.baseAddress!) }
        // Four windows on each other add up to 2
        let s = 1 / (2 * Float(n) * 2)
        for i in 0..<n { let k = place + i; out[k < n ? k : k - n] += frame[i] * window[i] * s }
    }

    /// The mean power of a stretch in each band, in dB. Nil when it is too short.
    static func profile(_ l: [Float], _ r: [Float], _ rate: Int) -> [Double]? {
        let n = size(rate), bands = n / 2 + 1, w = window(n), f = Fourier(n)
        guard l.count >= 2 * n else { return nil }
        var sum = [Double](repeating: 0, count: bands), count = 0, at = 0, frame = [Float](repeating: 0, count: n)
        while at + n <= l.count {
            for x in [l, r] {
                for i in 0..<n { frame[i] = x[at + i] * w[i] }
                f.forward(frame)
                sum[0] += Double(f.re[0] * f.re[0])
                sum[bands - 1] += Double(f.im[0] * f.im[0])
                for b in 1..<(bands - 1) { sum[b] += Double(f.re[b] * f.re[b] + f.im[b] * f.im[b]) }
            }
            count += 1
            at += n / 2
        }
        let k = 1 / (2 * Double(n) * Double(n) * 4 * Double(count))
        // Neighbours smooth out what chance has left
        let p = sum.map { $0 * k }
        return p.indices.map { b in
            let a = max(0, b - 2), e = min(bands - 1, b + 2)
            return (100 * log10(max(p[a...e].reduce(0, +) / Double(e - a + 1), 1e-20))).rounded() / 10
        }
    }
}
