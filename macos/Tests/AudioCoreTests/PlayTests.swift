import Foundation
import Testing
@testable import AudioCore

@Suite(.serialized) struct PlayTests {
    /// The heart of it: what the speakers get is, bit for bit, what the export writes.
    @Test func playingIsExporting() throws {
        var s = MixTests.full(4)
        s.p.master.limits = true; s.p.master.volume = 5
        let ear = Ear(), t = Transport(ear), temp = Temp()
        var plan = Transport.Plan(project: s.p, sources: s.sources, from: 0); plan.end = 180_000
        try t.play(plan)
        let got = ear.take(400_000, t, piece: 333)
        t.stop()
        #expect(got.l.count == 180_000)
        var e = ExportSettings(); e.bits = 32
        let u = temp.url.appendingPathComponent("a.wav")
        _ = try Exporter.run(s.p, s.sources, 0..<180_000, to: u, replaces: false, e)
        let f = try load(u)
        #expect(f.l == got.l && f.r == got.r && rms(got.l) > -40)
    }
    @Test func startAndEnd() throws {
        let x = Made.noise(-20, 48_000); var s = Studio([x])
        s.p.place(s.p.sounds[0], on: s.p.tracks[0].id, at: 0)
        let ear = Ear(), t = Transport(ear)
        var plan = Transport.Plan(project: s.p, sources: s.sources, from: 10_000); plan.end = 40_000
        try t.play(plan)
        #expect(ear.take(5000, t).l == Array(x[10_000..<15_000]) && t.heard().isPlaying && (10_000...15_000).contains(t.heard().time))
        #expect(ear.take(99_000, t).l == Array(x[15_000..<40_000]))
        Thread.sleep(forTimeInterval: 0.05)
        #expect(!t.heard().isPlaying && t.heard().gaps == 0)
        // Stopping in the middle ends at once
        try t.play(plan); _ = ear.take(1000, t); t.stop()
        #expect(!t.heard().isPlaying)
    }
    @Test func roundAndRound() throws {
        let x = Made.noise(-20, 48_000); var s = Studio([x])
        s.p.place(s.p.sounds[0], on: s.p.tracks[0].id, at: 0)
        let ear = Ear(), t = Transport(ear)
        var plan = Transport.Plan(project: s.p, sources: s.sources, from: 15_000); plan.loops = 10_000..<20_000
        try t.play(plan)
        let got = ear.take(35_000, t).l, round = Array(x[10_000..<20_000])
        #expect(got == Array(x[15_000..<20_000]) + round + round + round)
        #expect((10_000...20_000).contains(t.heard().time))
        t.stop()
    }
    @Test func changesWhilePlaying() throws {
        var s = MixTests.full(9); let old = s.p
        let ear = Ear(), t = Transport(ear)
        ear.isEven = true
        try t.play(.init(project: s.p, sources: s.sources, from: 0))
        let a = ear.take(48_000, t).l
        // Another volume, an effect less, a clip moved
        s.p.tracks[1].volume = -9; s.p.tracks[0].effects.gate.isOn = false
        let id = s.p.tracks[1].clips[0].id; s.p.change(clip: id) { $0.start = 1200 }
        t.change(.init(project: s.p, sources: s.sources, from: 0))
        // Time for the other thread, as there is while it is heard
        var b: [Float] = []
        for _ in 0..<40 { b += ear.take(4800, t).l; Thread.sleep(forTimeInterval: 0.03) }
        t.stop()
        let all = a + b, was = Studio.render(old, s.sources, 48_000), now = Studio.render(s.p, s.sources, all.count)
        #expect(a == was)
        // Later exactly the new project, apart from what the effects still remember
        #expect((200_000..<all.count).allSatisfy { abs(all[$0] - now[$0]) < 2e-4 })
        // And no click on the way: no step that is larger than in the sound itself
        func step(_ x: ArraySlice<Float>) -> Float { zip(x, x.dropFirst()).map { abs($0 - $1) }.max()! }
        #expect(step(all[40_000..<200_000]) < 1.5 * max(step(was[...]), step(now[...])))
        #expect(t.heard().gaps == 0)
    }
    /// A disk that hangs: Stop does not wait for it, and the next Play is not disturbed.
    @Test func stopWaitsForNoDisk() throws {
        final class Stuck: SampleSource { let length = 480_000, gate: DispatchSemaphore; init(_ g: DispatchSemaphore) { gate = g }; func read(_ at: Int, _ n: Int, _ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>) -> Bool { gate.wait(); gate.signal(); return true } }
        let x = Made.noise(-20, 48_000), gate = DispatchSemaphore(value: 0); var s = Studio([x])
        s.p.place(s.p.sounds[0], on: s.p.tracks[0].id, at: 0)
        let ear = Ear(), t = Transport(ear), stuck = Stuck(gate), began = Transport.clock
        try t.play(.init(project: s.p, sources: { _ in stuck }, from: 0))
        Thread.sleep(forTimeInterval: 0.05)
        t.stop()
        #expect(Transport.clock - began < 1 && !t.heard().isPlaying)
        try t.play(.init(project: s.p, sources: s.sources, from: 0))
        let a = ear.take(10_000, t).l
        gate.signal()
        Thread.sleep(forTimeInterval: 0.05)
        #expect(a + ear.take(10_000, t).l == Array(x[..<20_000]))
        t.stop()
    }
    /// Mute, while something else is still being made anew.
    @Test func muteRightAfterAnotherChange() throws {
        let x = Made.noise(-20, 480_000); var s = Studio([x])
        s.p.place(s.p.sounds[0], on: s.p.tracks[0].id, at: 0)
        let ear = Ear(), t = Transport(ear)
        try t.play(.init(project: s.p, sources: s.sources, from: 0))
        _ = ear.take(4800, t)
        s.p.tracks[0].effects.lowCut.isOn = true
        t.change(.init(project: s.p, sources: s.sources, from: 0))
        // Made anew, but not yet taking over
        for _ in 0..<4 { Thread.sleep(forTimeInterval: 0.02); _ = ear.take(960, t) }
        s.p.tracks[0].isMuted = true
        t.change(.init(project: s.p, sources: s.sources, from: 0))
        for _ in 0..<20 { Thread.sleep(forTimeInterval: 0.01); _ = ear.take(2400, t) }
        #expect(ear.take(4800, t).l.allSatisfy { $0 == 0 })
        t.stop()
    }
    /// A round that was prepared before a change is not played after it.
    @Test func roundsFollowChanges() throws {
        final class Slow: SampleSource { let length: Int, s: any SampleSource, wait: Lock<Bool>; init(_ s: any SampleSource, _ w: Lock<Bool>) { self.s = s; length = s.length; wait = w }; func read(_ at: Int, _ n: Int, _ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>) -> Bool { s.read(at, n, l, r) } }
        let x = Made.noise(-20, 48_000), wait = Lock(false); var s = Studio([x])
        s.p.place(s.p.sounds[0], on: s.p.tracks[0].id, at: 0)
        let inner = s.sources(s.p.sounds[0].id)!, slow = Slow(inner, wait), ear = Ear(), t = Transport(ear), asked = Lock(0)
        // Making a mixer asks for the source; the second time (the round ahead) it takes a while
        let sources: Sources = { _ in let n = asked.get() + 1; asked.set(n); if n == 2 { Thread.sleep(forTimeInterval: 0.3) }; return slow }
        func plan() -> Transport.Plan { var p = Transport.Plan(project: s.p, sources: sources, from: 0); p.loops = 0..<48_000; return p }
        try t.play(plan())
        _ = ear.take(4800, t)
        s.p.tracks[0].isMuted = true
        t.change(plan())
        Thread.sleep(forTimeInterval: 0.35)
        _ = ear.take(43_200, t)
        #expect(ear.take(144_000, t).l.allSatisfy { $0 == 0 })
        t.stop()
    }
    @Test func soundsThatComeLater() throws {
        let x = Made.noise(-20, 480_000); var s = Studio([x])
        s.p.place(s.p.sounds[0], on: s.p.tracks[0].id, at: 0)
        let ear = Ear(), t = Transport(ear)
        try t.play(.init(project: s.p, sources: { _ in nil }, from: 0))
        #expect(ear.take(4800, t).l.allSatisfy { $0 == 0 })
        var p = Transport.Plan(project: s.p, sources: s.sources, from: 0); p.sounds = 1
        t.change(p)
        for _ in 0..<20 { Thread.sleep(forTimeInterval: 0.01); _ = ear.take(2400, t) }
        #expect(ear.take(4800, t).l == Array(x[52_800..<57_600]))
        t.stop()
    }
    @Test func countInAndSilentTrack() throws {
        let x = Made.noise(-20, 96_000); var s = Studio([x, x], tracks: 2)
        s.p.place(s.p.sounds[0], on: s.p.tracks[0].id, at: 0); s.p.place(s.p.sounds[1], on: s.p.tracks[1].id, at: 0)
        s.p.beat.tempo = 120
        let ear = Ear(), t = Transport(ear)
        // Recording at the very start: the count-in lies before the project
        var plan = Transport.Plan(project: s.p, sources: s.sources, from: -96_000); plan.clicksUntil = 0; plan.silent = s.p.tracks[1].id
        try t.play(plan)
        let got = ear.take(106_000, t).l
        t.stop()
        #expect(Array(got[96_000...]) == Array(x[..<10_000]))
        // Four beats, half a second each, exactly
        let loud = (0..<4).map { k in rms(got[(k * 24_000)..<(k * 24_000 + 1000)]) }, calm = (0..<4).map { k in rms(got[(k * 24_000 + 5000)..<(k * 24_000 + 23_900)]) }
        #expect(loud.allSatisfy { $0 > -30 } && calm.allSatisfy { $0 < -90 }, "\(loud) \(calm)")
    }
    @Test func theClock() throws {
        let s = Studio([Made.noise(-20, 480_000)])
        let ear = Ear(live: true), t = Transport(ear)
        try t.play(.init(project: s.p, sources: s.sources, from: 5000))
        Thread.sleep(forTimeInterval: 0.6)
        let now = Transport.clock, time = try #require(t.time(atClock: now))
        #expect(abs(time - 5000 - (now - ear.start0) * 48_000) < 2)
        #expect(abs(Double(t.heard().time) - time) < 1500)
        t.stop()
    }
    @Test func noSpeakers() {
        final class None: SoundOutput { func start(rate: Int, pull: @escaping Ear.Pull) throws { throw Trouble(.gone, "No speakers.") }; func stop() {} }
        let t = Transport(None())
        #expect(throws: Trouble.self) { try t.play(.init(project: Project(), sources: { _ in nil }, from: 0)) }
        #expect(!t.heard().isPlaying)
    }
}
extension Studio {
    static func render(_ p: Project, _ s: Sources, _ n: Int) -> [Float] { let m = Mixer(p, s, at: 0); var l = [Float](repeating: 0, count: n), r = l; m.next(n, &l, &r); return l }
}
