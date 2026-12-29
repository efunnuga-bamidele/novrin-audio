import Foundation
import Testing
@testable import AudioCore

/// A second way to work out a mix, as simple as can be and written only from docs/design.md: one sample at a time, everything looked up anew.
private func simple(_ s: Studio, _ n: Int) -> (l: [Double], r: [Double]) {
    let p = s.p, short = p.rate / 500
    var l = [Double](repeating: 0, count: n), r = l
    func sample(_ id: Int, _ i: Int) -> Double { let x = s.all[id]!.l; return i >= 0 && i < x.count ? Double(x[i]) : 0 }
    func db(_ x: Double) -> Double { x <= -60 ? 0 : pow(10, x / 20) }
    let solo = p.tracks.contains { $0.isSolo }
    for t in p.tracks where !t.isMuted && (t.isSolo || !solo) {
        let on = t.clips.filter { !$0.isOff }
        for c in on {
            func place(_ i: Int) -> Int { c.loop > 0 ? c.offset + (c.phase + i) % c.loop : c.offset + i }
            var fi = c.fadeIn, fo = c.fadeOut, li = false, lo = false
            func same(_ a: Clip, _ b: Clip) -> Bool { a.sound == b.sound && a.gain == b.gain && a.loop == b.loop && a.fadeOut == 0 && b.fadeIn == 0 && (a.loop == 0 || a.offset == b.offset) }
            func next(_ a: Clip) -> Int { a.loop > 0 ? a.offset + (a.phase + a.length) % a.loop : a.offset + a.length }
            func first(_ a: Clip) -> Int { a.offset + a.phase }
            if first(c) != 0, !on.contains(where: { $0.end == c.start && same($0, c) && next($0) == first(c) }) { fi = max(fi, min(short, c.length / 2)) }
            if place(c.length - 1) != s.all[c.sound]!.length - 1, !on.contains(where: { $0.start == c.end && same(c, $0) && next(c) == first($0) }) { fo = max(fo, min(short, c.length / 2)) }
            for o in on where o.id != c.id {
                let parallel = o.sound == c.sound && o.loop == 0 && c.loop == 0 && o.offset - o.start == c.offset - c.start && o.gain == c.gain
                if o.start < c.start, o.end > c.start, o.end < c.end, o.end - c.start >= fi { fi = o.end - c.start; li = parallel }
                if c.start < o.start, c.end > o.start, c.end < o.end, c.end - o.start >= fo { fo = c.end - o.start; lo = parallel }
            }
            for i in 0..<c.length where c.start + i < n {
                let k = place(i)
                var x = sample(c.sound, k)
                if c.loop > 0 {
                    let m = min(short, c.loop / 2), q = k - (c.offset + c.loop - m)
                    if q >= 0 { let g = (Double(q) + 0.5) / Double(m); x = x * (1 - g) + sample(c.sound, k - c.loop) * g }
                }
                if i < fi { let g = (Double(i) + 0.5) / Double(fi); x *= li ? g : sin(g * .pi / 2) }
                let e = c.length - 1 - i
                if e < fo { let g = (Double(e) + 0.5) / Double(fo); x *= lo ? g : sin(g * .pi / 2) }
                x *= db(c.gain)
                let at = c.start + i
                func line(_ t0: Int) -> Double {
                    guard let a = t.line.last(where: { $0.at <= t0 }) else { return t.line.first?.db ?? 0 }
                    guard let b = t.line.first(where: { $0.at > t0 }) else { return a.db }
                    return a.db + (b.db - a.db) * Double(t0 - a.at) / Double(b.at - a.at)
                }
                let g0 = at / 64 * 64, a = db(t.volume + line(g0)), b = db(t.volume + line(g0 + 64))
                x *= a + (b - a) * Double(at - g0) / 64
                l[at] += x * (t.pan > 0 ? cos(t.pan * .pi / 2) : 1)
                r[at] += x * (t.pan < 0 ? cos(t.pan * .pi / 2) : 1)
            }
        }
    }
    let m = db(p.master.volume)
    return (l.map { $0 * m }, r.map { $0 * m })
}
private func random(_ seed: UInt64) -> Studio {
    var g = Random(seed)
    var s = Studio((0..<3).map { Made.noise(-12, 4000 + 1000 * $0, seed: seed * 10 + UInt64($0)) }, tracks: 3)
    s.p.master.volume = [0, -3.5, 2][g.int(0..<3)]
    for t in s.p.tracks.indices {
        s.p.tracks[t].volume = g.next() < 0.3 ? 0 : g.next() * 18 - 12
        s.p.tracks[t].pan = g.next() < 0.3 ? 0 : g.next() * 2 - 1
        s.p.tracks[t].isMuted = g.next() < 0.15
        s.p.tracks[t].isSolo = g.next() < 0.1
        if g.next() < 0.6 { var at = 0; for _ in 0..<g.int(1..<6) { at += g.int(1..<3000); s.p.tracks[t].line.append(Point(at, g.next() * 40 - 34)) } }
        for _ in 0..<g.int(1..<6) {
            let k = g.int(0..<3), sound = s.p.sounds[k], offset = g.next() < 0.3 ? 0 : g.int(0..<sound.length - 600), n = g.next() < 0.3 ? sound.length - offset : g.int(1..<sound.length - offset)
            var c = Clip(id: s.p.nextID, sound: sound.id, name: "", start: g.int(0..<9000), offset: offset, length: n)
            if g.next() < 0.3, n >= 480 { c.loop = g.int(480..<n + 1); c.phase = g.int(0..<c.loop); c.length = g.int(1..<4 * n) }
            c.gain = g.next() < 0.4 ? 0 : g.next() * 20 - 14
            if g.next() < 0.4 { c.fadeIn = g.int(0..<c.length + 1) }
            if g.next() < 0.4 { c.fadeOut = g.int(0..<c.length + 1) }
            c.isOff = g.next() < 0.1
            s.p.tracks[t].clips.append(c)
            s.p.tracks[t].sort()
        }
    }
    return s
}

@Suite struct MixTests {
    @Test(arguments: 1...60) func sameAsTheSimpleSum(_ seed: Int) {
        var s = random(UInt64(seed)), g = Random(UInt64(seed) + 99), pick = Steady(seed)
        #expect(s.p.problem == nil)
        let n = 14_000, want = simple(s, n)
        // Splits change nothing that is heard, also in fades and where clips cross over. Not at the very edge, where there is no room for the 2 ms
        if seed % 2 == 0 {
            for _ in 0..<6 {
                let t = g.int(1..<9000), clips = s.p.tracks.flatMap(\.clips)
                guard clips.allSatisfy({ abs($0.start - t) > 200 && abs($0.end - t) > 200 }) else { continue }
                let one = clips.filter { $0.start < t && t < $0.end && !$0.isOff }.randomElement(using: &pick)?.id
                s.p.split(at: t, clips: g.next() < 0.5 ? one.map { [$0] } : nil)
            }
            #expect(s.p.problem == nil)
        }
        let got = s.render(0, n, pieces: [1, 700, 63, 4096, 333])
        var worst = 0.0
        for i in 0..<n { worst = max(worst, abs(want.l[i] - Double(got.0[i])), abs(want.r[i] - Double(got.1[i]))) }
        #expect(worst < 2e-6)
    }
    /// Pulled around quickly, the volume never jumps, whatever the rate.
    @Test func fadersNeverJump() {
        var f = SmoothFader(Fader(volume: 0), 96_000), last: Float = 1, worst: Float = 0
        for k in 0..<40 {
            var l = [Float](repeating: 1, count: 512), r = l
            f.apply(k * 512, 512, &l, &r)
            for x in l { worst = max(worst, abs(x - last)); last = x }
            f.set(Fader(volume: k % 2 == 0 ? -60 : 0))
        }
        #expect(worst < 0.002)
    }
    @Test func bitForBitWhenNothingIsSet() {
        let x = Made.noise(-16, 30_000)
        var s = Studio([x])
        s.p.place(s.p.sounds[0], on: s.p.tracks[0].id, at: 1000)
        s.p.master.limits = true
        // Splitting changes nothing at all
        for t in [5000, 5001, 20_000] { s.p.split(at: t) }
        #expect(s.p.tracks[0].clips.count == 4)
        let (l, r) = s.render(0, 32_000, pieces: [777])
        #expect(Array(l[1000..<31_000]) == x && l == r)
        #expect(l[..<1000].allSatisfy { $0 == 0 } && l[31_000...].allSatisfy { $0 == 0 })
    }
    /// A project with everything switched on.
    static func full(_ seconds: Double = 12) -> Studio {
        let n = Int(seconds * 48_000)
        var g = Random(5), voice = Made.noise(-60, n)
        // Something like speech: tones that come and go
        for k in 0..<Int(seconds * 2) { let a = g.int(0..<n - 20_000), hz = 120 + g.next() * 900, db = -30 + g.next() * 22; for i in 0..<18_000 { voice[a + i] += Float(pow(10, db / 20) * sin(Double(i) * hz * 2 * .pi / 48_000) * sin(Double(i) / 18_000 * .pi)) }; _ = k }
        var s = Studio([voice, Made.sine(220, -20, seconds)], tracks: 2)
        s.p.place(s.p.sounds[0], on: s.p.tracks[0].id, at: 0)
        s.p.place(s.p.sounds[1], on: s.p.tracks[1].id, at: 0)
        var e = Effects()
        e.lowCut.isOn = true; e.hum.isOn = true; e.gate.isOn = true; e.even.isOn = true; e.compressor.isOn = true
        e.noise.isOn = true
        e.noise.profile = NoiseStage.profile(Made.noise(-60, 48_000), Made.noise(-60, 48_000), 48_000)!
        e.equaliser = .init(isOn: true, low: 3, mid: -4, highMid: 5, high: 2)
        s.p.tracks[0].effects = e
        s.p.master.limits = true
        s.p.master.volume = 9
        return s
    }
    @Test func piecesOfAnySizeGiveTheSameBits() {
        let s = Self.full(6), a = s.render(0, 280_000, pieces: [8192]), b = s.render(0, 280_000, pieces: [1, 5000, 17, 512, 1023, 2049])
        #expect(a.0 == b.0 && a.1 == b.1)
        #expect(rms(a.0) > -30)
    }
    @Test func fromTheMiddleAsFromTheStart() {
        let s = Self.full(24), all = s.render(0, 24 * 48_000)
        for at in [100_001, 700_000, 960_123] {
            let part = s.render(at, 48_000)
            let worst = (0..<48_000).map { abs(part.0[$0] - all.0[at + $0]) }.max()!
            #expect(decibels(Double(worst)) < -80, "at \(at)")
        }
    }
    @Test func effectsStayInTime() {
        // A click goes through every step that looks ahead and comes out at its place
        var x = Made.silence(200_000)
        x[100_000] = 0.5
        for k in 0..<6 {
            var s = Studio([x])
            s.p.place(s.p.sounds[0], on: s.p.tracks[0].id, at: 0)
            var e = Effects()
            switch k {
            case 0: e.gate.isOn = true
            case 1: e.even.isOn = true
            case 2: e.noise.isOn = true; e.noise.profile = Array(repeating: -150, count: 1025)
            case 3: e.lowCut.isOn = true
            case 4: s.p.master.limits = true; s.p.master.ceiling = -12
            default: e.gate.isOn = true; e.even.isOn = true; e.noise.isOn = true; e.noise.profile = Array(repeating: -150, count: 1025); s.p.master.limits = true
            }
            s.p.tracks[0].effects = e
            let l = s.render(0, 200_000).0, top = l.indices.max { abs(l[$0]) < abs(l[$1]) }!
            #expect(top == 100_000, "step \(k)")
        }
    }
    @Test func cutsDoNotClick() {
        // The greatest jump between two samples of a deep tone stays small wherever it is cut
        let hz = 100.0, x = Made.sine(hz, -6, 2), jump = 0.5 * 2 * .pi * hz / 48_000
        func worst(_ l: [Float]) -> Double { (1..<l.count).map { abs(Double(l[$0] - l[$0 - 1])) }.max()! }
        var s = Studio([x])
        s.p.place(s.p.sounds[0], on: s.p.tracks[0].id, at: 0)
        s.p.cut(30_123, 41_007, closes: true)
        // A fade of 2 ms: at most one step of the sine of the fade on top
        let edge = jump + 0.5 * .pi / 2 / 96 + 1e-4
        #expect(worst(s.render(0, 90_000).0) < edge)
        s.p.cut(20_000, 20_500, closes: false)
        #expect(worst(s.render(0, 90_000).0) < edge)
        // A repeat of a piece that does not fit together
        var t = Studio([x])
        let c = t.p.place(t.p.sounds[0], on: t.p.tracks[0].id, at: 0)!
        t.p.trim(c, start: true, to: 700); t.p.trim(c, start: false, to: 10_123)
        t.p.setLoop(c, true); t.p.trim(c, start: false, to: 60_000)
        #expect(t.p.problem == nil)
        #expect(worst(t.render(0, 61_000).0) < edge)
    }
    @Test func crossfades() {
        // The same place of the same sound: nothing changes. Different sounds: the power stays
        let x = Made.noise(-20, 96_000)
        var s = Studio([x, Made.noise(-20, 96_000, seed: 7)])
        let t = s.p.tracks[0].id
        var a = Clip(id: 50, sound: 1, name: "", start: 0, offset: 0, length: 60_000), b = Clip(id: 51, sound: 1, name: "", start: 40_000, offset: 40_000, length: 56_000)
        s.p.tracks[0].clips = [a, b]
        let l = s.render(0, 96_000).0
        #expect(zip(l, x).allSatisfy { abs($0 - $1) < 1e-7 })
        b.sound = 2; b.offset = 0
        a.length = 60_000
        s.p.tracks[0].clips = [a, b]
        let m = s.render(0, 90_000).0
        #expect(abs(rms(m[45_000..<55_000]) + 20) < 0.3)
        // Pulled apart again, each has its own edges again
        s.p.move([51], by: 30_000)
        #expect(Array(s.render(0, 59_000).0) == Array(x[..<59_000]))
        _ = t
    }
    @Test func beforeIsWithoutEffectsOnly() {
        var s = Self.full(3)
        let with = s.render(0, 100_000).0, before = s.render(0, 100_000, isBefore: true).0
        for i in s.p.tracks.indices { s.p.tracks[i].effects = Effects() }
        #expect(before == s.render(0, 100_000).0 && before != with)
    }
    @Test func missingSoundsAreSilent() {
        var s = Studio([Made.noise(-20, 1000)])
        s.p.sounds.append(Sound(id: 90, file: Project.newSoundName(), name: "Gone", channels: 2, length: 5000))
        s.p.place(s.p.sounds[1], on: s.p.tracks[0].id, at: 0)
        #expect(s.render(0, 5000).0.allSatisfy { $0 == 0 })
    }
}

private struct Steady: RandomNumberGenerator { var x: UInt64; init(_ s: Int) { x = UInt64(s) }; mutating func next() -> UInt64 { x = x &* 6364136223846793005 &+ 1442695040888963407; return x ^ x >> 31 } }
