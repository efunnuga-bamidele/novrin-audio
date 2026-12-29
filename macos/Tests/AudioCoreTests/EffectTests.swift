import Foundation
import Testing
@testable import AudioCore

private func run(_ e: Effects, _ x: [Float], rate: Int = 48_000) -> [Float] {
    var s = Studio([x], rate: rate)
    s.p.place(s.p.sounds[0], on: s.p.tracks[0].id, at: 0)
    s.p.tracks[0].effects = e
    precondition(s.p.problem == nil, s.p.problem!)
    return s.render(0, x.count).0
}

@Suite struct EffectTests {
    /// How much a tone is changed, in dB.
    private func change(_ e: Effects, _ hz: Double, _ db: Double = -20, rate: Int = 48_000) -> Double {
        let y = run(e, Made.sine(hz, db, 3, rate), rate: rate)
        return tone(y[(2 * rate)..<(3 * rate - rate / 10)], hz, rate) - db
    }
    @Test func lowCutFollowsButterworth() {
        for rate in [44_100, 48_000, 96_000] {
            var e = Effects(); e.lowCut.isOn = true; e.lowCut.hz = 100
            for hz in [40.0, 70, 100, 150, 300, 1000] { let want = -10 * log10(1 + pow(100 / hz, 8)); #expect(abs(change(e, hz, rate: rate) - want) < 0.15, "\(hz) at \(rate)") }
        }
    }
    @Test func humGoesAndTheRestStays() {
        var e = Effects(); e.hum.isOn = true; e.hum.hz = 60; e.hum.count = 4
        for hz in [60.0, 120, 180, 240] { #expect(change(e, hz) < -40) }
        for hz in [30.0, 90, 150, 300, 1000] { #expect(abs(change(e, hz)) < 0.2, "\(hz)") }
    }
    @Test func equaliserFollowsItsCurve() {
        var e = Effects(); e.equaliser = .init(isOn: true, lowHz: 150, low: 6, midHz: 500, mid: -8, highMidHz: 2500, highMid: 4, highHz: 8000, high: -5)
        for hz in [30.0, 150, 500, 1100, 2500, 8000, 15_000] { #expect(abs(change(e, hz) - e.equaliser.response(hz, rate: 48_000)) < 0.1, "\(hz)") }
        // Alone, each reaches what was asked for; the shelves half of it at their frequency
        #expect(abs(Effects.Equaliser(midHz: 500, mid: -8).response(500, rate: 48_000) + 8) < 1e-6)
        #expect(abs(Effects.Equaliser(lowHz: 150, low: 6).response(5, rate: 48_000) - 6) < 0.05 && abs(Effects.Equaliser(lowHz: 150, low: 6).response(150, rate: 48_000) - 3) < 0.01)
        #expect(abs(Effects.Equaliser(highHz: 5000, high: 6).response(23_000, rate: 48_000) - 6) < 0.05 && abs(Effects.Equaliser(highHz: 5000, high: 6).response(5000, rate: 48_000) - 3) < 0.01)
    }
    @Test func compressorFollowsItsCurve() {
        var e = Effects(); e.compressor = .init(isOn: true, threshold: -20, ratio: 4, attack: 5, release: 100, makeUp: 3)
        // Far below nothing, far above a quarter; the knee by hand: at the threshold 3² ÷ 12 × ¾
        for (db, want) in [(-40.0, 0.0), (-26, 0), (-20, -0.5625), (-10, -7.5), (-4, -12)] { #expect(abs(change(e, 1000, db) - 3 - want) < 0.35, "\(db)") }
    }
    @Test func gateLowersPausesOnly() {
        let loud = Made.sine(500, -20, 1), quiet = Made.sine(500, -60, 1)
        var e = Effects(); e.gate = .init(isOn: true, threshold: -40, amount: 20)
        let x = quiet + loud + quiet, y = run(e, x)
        #expect(abs(tone(y[10_000..<40_000], 500) + 80) < 0.3)
        // Open from the very first sample on
        #expect(zip(x[48_100..<95_000], y[48_100..<95_000]).allSatisfy { abs($0 - $1) < 1e-4 })
        #expect(abs(tone(y[125_000..<140_000], 500) + 80) < 0.3)
    }
    @Test func noiseGoesAndTheToneStays() {
        for rate in [48_000, 96_000] {
            let n = 4 * rate, noise = Made.noise(-50, n), hiss = Made.noise(-50, rate, seed: 9)
            var e = Effects()
            e.noise.isOn = true; e.noise.amount = 18; e.noise.profile = NoiseStage.profile(hiss, hiss, rate)!
            let alone = run(e, noise, rate: rate)
            #expect(rms(alone[(2 * rate)...]) - rms(noise[(2 * rate)...]) < -15, "\(rms(alone[(2 * rate)...]) - rms(noise[(2 * rate)...]))")
            #expect(rms(alone[(2 * rate)...]) - rms(noise[(2 * rate)...]) > -18.5)
            let t = Made.sine(1000, -20, 4, rate), both = zip(noise, t).map { $0 + $1 }, y = run(e, both, rate: rate)
            #expect(abs(tone(y[(2 * rate)..<(3 * rate)], 1000, rate) + 20) < 0.2)
        }
        // With nothing to remove it gives back what came in
        var e = Effects(); e.noise.isOn = true; e.noise.profile = Array(repeating: -290, count: 1025)
        let x = Made.noise(-20, 96_000), y = run(e, x)
        #expect(zip(x, y).allSatisfy { abs($0 - $1) < 1e-5 })
        #expect(NoiseStage.profile(Array(x[..<3000]), Array(x[..<3000]), 48_000) == nil)
    }
    @Test func evenLoudnessBringsBothSpeakersTogether() {
        var e = Effects(); e.even = .init(isOn: true, target: -20, most: 12)
        // Two voices, 10 dB apart, with pauses, each a tone; 1 kHz at −23 dBFS on both sides is −20 LUFS
        func voice(_ db: Double) -> [Float] { (0..<8).flatMap { _ in Made.sine(1000, db, 0.8) + Made.silence(9_600) } }
        let y = run(e, voice(-30) + voice(-20)), s = 48_000
        #expect(abs(tone(y[(3 * s)..<(3 * s + 38_000)], 1000) + 20.0) < 0.6)
        #expect(abs(tone(y[(13 * s)..<(13 * s + 38_000)], 1000) + 20.0) < 0.6)
        // By no more than allowed
        e.even.most = 4
        #expect(abs(tone(run(e, voice(-40))[(3 * s)..<(3 * s + 38_000)], 1000) + 36) < 0.3)
    }
    @Test func limiterHoldsTheCeiling() {
        for rate in [44_100, 48_000, 96_000] {
            var g = Random(3), x = Made.noise(-14, 3 * rate)
            for _ in 0..<60 { let a = g.int(0..<x.count - 500), hz = 200 + 14_000 * g.next(); for i in 0..<g.int(1..<500) { x[a + i] += Float(2.5 * g.next() * sin(Double(i) * hz * 2 * .pi / Double(rate) + 0.7)) } }
            var s = Studio([x], rate: rate)
            s.p.place(s.p.sounds[0], on: s.p.tracks[0].id, at: 0)
            s.p.master.limits = true; s.p.master.ceiling = -3
            let (l, r) = s.render(0, x.count)
            var m = LoudnessMeter(rate)
            m.add(l, r, l.count)
            #expect(m.truePeakDB <= -3 && m.truePeakDB > -3.6, "\(m.truePeakDB)")
        }
    }
    @Test func voiceSettingsAreFine() { var e = Effects(); e.setUpForVoice(); #expect(e.problem(44_100) == nil && e.isAnyOn) }
}

@Suite struct LoudnessTests {
    private func measure(_ parts: [(Double, Double)], rate: Int = 48_000, hz: Double = 1000, right: Bool = true) -> LoudnessMeter {
        var m = LoudnessMeter(rate)
        for (db, s) in parts { let x = Made.sine(hz, db, s, rate); m.add(x, right ? x : Made.silence(x.count), x.count) }
        return m
    }
    /// EBU Tech 3341, cases 1 to 5: 1 kHz on both sides, ±0.1 LU.
    @Test func testSignalsOfTheEBU() {
        for rate in [44_100, 48_000, 96_000] {
            #expect(abs(measure([(-23, 20)], rate: rate).integrated! + 23) < 0.1)
            #expect(abs(measure([(-33, 20)], rate: rate).integrated! + 33) < 0.1)
            #expect(abs(measure([(-23, 20)], rate: rate).momentary! + 23) < 0.1 && abs(measure([(-23, 20)], rate: rate).shortTerm! + 23) < 0.1)
        }
        #expect(abs(measure([(-36, 10), (-23, 60), (-36, 10)]).integrated! + 23) < 0.1)
        #expect(abs(measure([(-72, 10), (-36, 10), (-23, 60), (-36, 10), (-72, 10)]).integrated! + 23) < 0.1)
        #expect(abs(measure([(-26, 20), (-20, 20.1), (-26, 20)]).integrated! + 23) < 0.1)
    }
    /// The paper itself: 997 Hz at full level on one side reads −3.01.
    @Test func oneSideAtFullLevel() { #expect(abs(measure([(0, 10)], hz: 997, right: false).integrated! + 3.01) < 0.05) }
    @Test func coefficientsOfThePaper() {
        let k = KWeighting(48_000)
        for (a, b) in [(k.shelf.b0, 1.53512485958697), (k.shelf.b1, -2.69169618940638), (k.shelf.b2, 1.19839281085285), (k.shelf.a1, -1.69065929318241), (k.shelf.a2, 0.73248077421585),
                       (k.cut.b0, 1), (k.cut.b1, -2), (k.cut.b2, 1), (k.cut.a1, -1.99004745483398), (k.cut.a2, 0.99007225036621)] { #expect(abs(a - b) < 1e-7) }
    }
    /// EBU Tech 3341, cases 15 to 19 in kind: tones whose top lies between the samples. +0.2, −0.4 dB.
    @Test func truePeaks() {
        for (part, phase, amp, want) in [(4.0, 0.0, 0.5, -6.0), (4, 45, 0.5, -6), (6, 60, 0.5, -6), (8, 67.5, 0.5, -6), (4, 45, 1.41, 3)] {
            var m = LoudnessMeter(48_000)
            // Fading in, as in the paper's signals: a tone that starts at once has more than its own top
            let x = Made.sine(48_000 / part, decibels(amp), 1, phase: phase * .pi / 180).enumerated().map { $1 * min(1, Float($0) / 5000, Float(47_999 - $0) / 5000) }
            m.add(x, x, x.count)
            #expect(m.truePeakDB < want + 0.2 && m.truePeakDB > want - 0.4, "fs/\(part), \(phase)°: \(m.truePeakDB)")
        }
    }
    @Test func silenceHasNoLoudness() { var m = LoudnessMeter(48_000); let z = Made.silence(96_000); m.add(z, z, z.count); #expect(m.integrated == nil && m.truePeak == 0) }
}
