import Foundation
import Testing
@testable import AudioCore

@Suite struct EditTests {
    private func one() -> Studio { var s = Studio([Made.noise(-20, 96_000), Made.noise(-20, 48_000, seed: 2)], tracks: 2); s.p.place(s.p.sounds[0], on: s.p.tracks[0].id, at: 1000); return s }

    @Test func splittingChangesNothingThatIsHeard() {
        var s = one()
        let id = s.p.tracks[0].clips[0].id
        s.p.change(clip: id) { $0.fadeIn = 3000; $0.fadeOut = 5000; $0.gain = -3 }
        let before = s.render(0, 100_000)
        #expect(s.p.split(at: 50_000).count == 1 && s.p.split(at: 70_001).count == 1 && s.p.split(at: 500).isEmpty)
        #expect(s.p.tracks[0].clips.count == 3 && s.p.problem == nil)
        #expect(s.render(0, 100_000) == before)
        // Also a repeating one
        s.p.delete(clips: Set(s.p.tracks[0].clips.map(\.id)))
        let k = s.p.place(s.p.sounds[1], on: s.p.tracks[0].id, at: 0)!
        s.p.change(clip: k) { $0.offset = 100; $0.length = 20_000 }
        s.p.setLoop(k, true)
        s.p.trim(k, start: false, to: 90_000)
        let looped = s.render(0, 95_000)
        s.p.split(at: 33_333); s.p.split(at: 60_000)
        #expect(s.p.problem == nil && s.render(0, 95_000) == looped)
    }
    /// Outside of what is taken out, nothing changes, although the cut goes through a fade.
    @Test func cutsInsideFades() {
        var s = one()
        let id = s.p.tracks[0].clips[0].id
        s.p.change(clip: id) { $0.fadeIn = 40_000; $0.fadeOut = 40_000 }
        let old = s.render(0, 100_000).0
        s.p.cut(20_000, 22_000, closes: false); s.p.cut(70_000, 72_000, closes: false)
        let new = s.render(0, 100_000).0
        for i in [0..<19_900, 22_100..<69_900, 72_100..<100_000] { #expect(Array(old[i]) == Array(new[i])) }
        #expect(new[20_000..<22_000].allSatisfy { $0 == 0 } && s.p.problem == nil && (try? FileFormat.read(FileFormat.write(s.p))) == s.p)
        // Shown and set as what lies in the clip
        let c = s.p.tracks[0].clips[1]
        #expect(c.start == 22_000 && c.inLength == 19_000)
        s.p.change(clip: c.id) { $0.inLength = 100 }
        #expect(s.p.clip(c.id).map { $0.fadeIn == 100 && $0.fadeInDone == 0 } == true)
    }
    @Test func deletingClipsAndClosing() {
        var s = Studio([Made.noise(-20, 96_000)], tracks: 1)
        func put(_ a: Int, _ n: Int) -> Int { let id = s.p.place(s.p.sounds[0], on: s.p.tracks[0].id, at: a)!; s.p.change(clip: id) { $0.length = n }; return id }
        let a = put(0, 10_000), b = put(8000, 10_000), c = put(18_000, 30_000), start = s.p
        // Both that overlap: the next one moves up whole
        s.p.deleteClosing([a, b])
        #expect(s.p.tracks[0].clips.map(\.id) == [c] && s.p.clip(c).map { $0.start == 0 && $0.length == 30_000 && $0.offset == 0 } == true)
        // Only one: the other keeps its end
        s.p = start
        s.p.deleteClosing([b])
        #expect(s.p.clip(a)?.length == 10_000 && s.p.clip(c).map { $0.start == 10_000 && $0.length == 30_000 } == true)
        // A take that is switched off stays whole
        s.p = start
        s.p.change(clip: a) { $0.isOff = true }
        s.p.deleteClosing([b])
        #expect(s.p.clip(a).map { $0.length == 10_000 && $0.isOff } == true)
    }
    @Test func linesKeepTheirHeight() {
        var s = one()
        s.p.tracks[0].line = [Point(50_000, -12)]
        s.p.cut(40_000, 60_000, closes: true)
        #expect([0, 40_000, 90_000].allSatisfy { s.p.tracks[0].lineDB(at: $0) == -12 })
        s.p.tracks[0].line = [Point(0, 0), Point(40_000, -40)]
        s.p.insertSilence(10_000, at: 20_000)
        let t = s.p.tracks[0]
        #expect(t.lineDB(at: 10_000) == -10 && t.lineDB(at: 20_000) == -20 && t.lineDB(at: 30_000) == -20 && t.lineDB(at: 40_000) == -30 && s.p.problem == nil)
    }
    @Test func cuttingTimeOut() {
        var s = one()
        s.p.markers = [Marker(id: 90, at: 500, name: "a"), Marker(id: 91, at: 21_000, name: "b"), Marker(id: 92, at: 60_000, name: "c")]
        s.p.place(s.p.sounds[1], on: s.p.tracks[1].id, at: 40_000)
        s.p.tracks[0].line = [Point(0, 0), Point(80_000, -8)]
        s.p.cut(20_000, 30_000, closes: true)
        #expect(s.p.problem == nil && s.p.markers.map(\.at) == [500, 20_000, 50_000])
        #expect(s.p.tracks[0].clips.map(\.start) == [1000, 20_000] && s.p.tracks[0].clips[1].offset == 29_000 && s.p.length == 87_000)
        #expect(s.p.tracks[1].clips[0].start == 30_000)
        #expect(abs(s.p.tracks[0].lineDB(at: 19_999) + 2) < 0.01 && abs(s.p.tracks[0].lineDB(at: 20_001) + 3) < 0.01 && s.p.tracks[0].lineDB(at: 70_000) == -8)
        s.p.cut(5000, 6000, tracks: [s.p.tracks[0].id], closes: false)
        #expect(s.p.length == 87_000 && s.p.tracks[0].clips.count == 3 && s.p.tracks[1].clips.count == 1)
        s.p.insertSilence(4000, at: 10_000)
        #expect(s.p.length == 91_000 && s.p.problem == nil)
    }
    @Test func movingStopsAtTheEnds() {
        var s = one()
        let a = s.p.tracks[0].clips[0].id, b = s.p.place(s.p.sounds[1], on: s.p.tracks[1].id, at: 9000)!
        s.p.move([a, b], by: -5000)
        #expect(s.p.clip(a)!.start == 0 && s.p.clip(b)!.start == 8000)
        s.p.move([a, b], by: 0, rows: 1)
        #expect(s.p.track(ofClip: a)!.id == s.p.tracks[0].id)
        s.p.move([a], by: 10, rows: 5)
        #expect(s.p.track(ofClip: a)!.id == s.p.tracks[1].id && s.p.clip(a)!.start == 10)
        s.p.move([a], by: .max / 2)
        #expect(s.p.clip(a)!.end == Limits.longest(48_000) && s.p.problem == nil)
    }
    @Test func trimmingStaysInTheSound() {
        var s = one()
        let a = s.p.tracks[0].clips[0].id
        s.p.trim(a, start: true, to: 30_000); s.p.trim(a, start: false, to: 40_000)
        #expect(s.p.clip(a)!.offset == 29_000 && s.p.clip(a)!.length == 10_000)
        s.p.trim(a, start: true, to: -99); s.p.trim(a, start: false, to: .max / 2)
        #expect(s.p.clip(a)! == Clip(id: a, sound: 1, name: "Sound 1", start: 1000, length: 96_000))
        s.p.trim(a, start: true, to: .max / 2)
        #expect(s.p.clip(a)!.length == 1 && s.p.problem == nil)
    }
    @Test func copiesAndTakes() {
        var s = one()
        let a = s.p.tracks[0].clips[0].id
        let c = s.p.copy([a])!, new = s.p.paste(c, at: 200_000, track: s.p.tracks[1].id)
        #expect(s.p.clip(new.first)!.start == 200_000 && s.p.track(ofClip: new.first)!.id == s.p.tracks[1].id)
        let twin = s.p.duplicate([a])
        #expect(s.p.clip(twin.first)!.start == 97_000)
        s = one()
        // A take in the middle: the old one is split and silent there, and can be brought back
        let t = s.p.tracks[0].id
        s.p.makeRoom(20_000, 68_000, on: t)
        let b = s.p.place(s.p.sounds[1], on: t, at: 20_000)!
        #expect(s.p.problem == nil && s.p.track(t)!.clips.count == 4)
        let got = s.render(30_000, 1000).0
        #expect(got == Array((s.all[2]!.l)[10_000..<11_000]))
        let old = s.p.track(t)!.clips.first { $0.isOff }!.id
        s.p.use(take: old)
        #expect(s.render(30_000, 1000).0 == Array((s.all[1]!.l)[29_000..<30_000]) && s.p.clip(b)!.isOff && s.p.problem == nil)
    }
    /// Thousands of random edits: the project is always one that can be saved, and comes back the same.
    @Test(arguments: 1...20) func alwaysValid(_ seed: Int) throws {
        var g = Random(UInt64(seed)), s = Studio([Made.silence(50_000), Made.silence(9000), Made.silence(700)], tracks: 3)
        for i in 0..<3 { s.p.place(s.p.sounds[i], on: s.p.tracks[i].id, at: i * 100) }
        for step in 0..<150 {
            let ids = s.p.tracks.flatMap(\.clips).map(\.id), a = g.int(0..<120_000), b = a + g.int(1..<30_000), t = s.p.tracks[g.int(0..<s.p.tracks.count)].id
            let id = ids.isEmpty ? 0 : ids[g.int(0..<ids.count)]
            let old = s.p
            switch g.int(0..<14) {
            case 0: s.p.split(at: a)
            case 1: s.p.cut(a, b, closes: g.next() < 0.5)
            case 2: s.p.cut(a, b, tracks: [t], closes: g.next() < 0.5)
            case 3: s.p.move([id], by: g.int(-60_000..<60_000), rows: g.int(-2..<3))
            case 4: s.p.trim(id, start: true, to: a)
            case 5: s.p.trim(id, start: false, to: b)
            case 6: s.p.setLoop(id, g.next() < 0.6)
            case 7: if ids.count < 60 { s.p.duplicate([id]) }
            case 8: s.p.makeRoom(a, b, on: t)
            case 9: s.p.use(take: id)
            case 10: s.p.setPoint(t, at: a, db: Double(g.int(-80..<30)))
            case 11: s.p.changeVolume(t, a, b, by: Double(g.int(-20..<20)))
            case 12: if s.p.length < 400_000 { s.p.insertSilence(b - a, at: a) }
            default: s.p.place(s.p.sounds[g.int(0..<3)], on: t, at: a)
            }
            // The one thing that is refused as a whole is too much at one place; the app does the same
            if let why = s.p.problem { #expect(why.contains("on each other"), "step \(step): \(why)"); s.p = old }
        }
        #expect(try FileFormat.read(FileFormat.write(s.p)) == s.p)
    }
}

@Suite struct FormatTests {
    private func full() -> Project { var p = MixTests.full(2).p; p.markers = [Marker(id: 999, at: 5, name: "Intro 🎙")]; p.info.title = "Ä"; return p }
    private func changed(_ f: (inout [String: Any]) -> Void) -> Data {
        var o = try! JSONSerialization.jsonObject(with: try! FileFormat.write(full())) as! [String: Any]
        f(&o)
        return try! JSONSerialization.data(withJSONObject: o)
    }
    private func kind(_ d: Data) -> Trouble.Kind? { do { _ = try FileFormat.read(d); return nil } catch { return error.kind } }

    @Test func thereAndBack() throws { let d = try FileFormat.write(full()); let p = try FileFormat.read(d); #expect(p == full()); #expect(try FileFormat.write(p) == d) }
    @Test func whatIsNotKnownIsRefused() throws {
        #expect(kind(changed { $0["version"] = 2 }) == .newer && kind(changed { $0["extra"] = 1 }) == .newer)
        #expect(kind(changed { var t = $0["tracks"] as! [[String: Any]]; t[0]["reverb"] = 0.5; $0["tracks"] = t }) == .newer)
        for key in ["format", "version", "rate", "sounds", "tracks", "markers", "master", "beat", "info"] { #expect(kind(changed { $0[key] = nil }) != nil, "\(key)") }
        for bad in ["", "{}", "[]", "null", "{\"format\":\"novrin-audio\",\"version\":1}", String(repeating: "[", count: 100_000)] { #expect(kind(Data(bad.utf8)) != nil) }
    }
    @Test func wrongNumbersAreRefused() throws {
        func clip(_ k: String, _ v: Any) -> Data { changed { var t = $0["tracks"] as! [[String: Any]], c = t[0]["clips"] as! [[String: Any]]; c[0][k] = v; t[0]["clips"] = c; $0["tracks"] = t } }
        for (k, v) in [("start", -1), ("length", 0), ("offset", -5), ("length", Int.max), ("start", Int.max), ("offset", Int.max), ("sound", 12_345), ("id", 0), ("gain", 500), ("fadeIn", 1 << 40), ("loop", 3), ("phase", 9)] as [(String, Int)] { #expect(kind(clip(k, v)) == .damaged, "\(k) \(v)") }
        func file(_ n: String) -> Data { changed { var s = $0["sounds"] as! [[String: Any]]; s[0]["file"] = n; $0["sounds"] = s } }
        for n in ["../../x.caf", "/etc/passwd", "a/b.caf", "", ".caf", "x.wav", "rec-../../0000.caf"] { #expect(kind(file(n)) == .damaged, "\(n)") }
        #expect(kind(changed { $0["rate"] = 12 }) == .damaged && kind(changed { $0["rate"] = "48000" }) == .damaged)
        // The same number twice
        #expect(kind(changed { var t = $0["tracks"] as! [[String: Any]]; t[1]["id"] = t[0]["id"]; $0["tracks"] = t }) == .damaged)
    }
    /// Cut off anywhere, or with one byte changed: an answer each time, never a crash, never a wrong project that passes as good.
    @Test func damagedAnywhere() throws {
        let d = try FileFormat.write(full()), p = full()
        for k in stride(from: 0, to: d.count - 1, by: max(1, d.count / 300)) { #expect(kind(d.prefix(k)) != nil) }
        var g = Random(5)
        for _ in 0..<400 { var x = d; x[g.int(0..<d.count)] = UInt8(g.int(32..<127)); if let q = try? FileFormat.read(x) { #expect(q == p || q.problem == nil) } }
    }
    @Test func times() {
        #expect(TimeText.full(48_000 * 3723 + 24_000, 48_000) == "1:02:03.500" && TimeText.short(59 * 48_000, 48_000) == "0:59" && TimeText.full(-48_000, 48_000) == "−0:01.000")
        #expect(TimeText.read("1:02:03.5", 1000) == 3_723_500 && TimeText.read("62,5", 1000) == 62_500 && TimeText.read("1:75", 1000) == nil && TimeText.read("", 1000) == nil && TimeText.read("nan", 1000) == nil && TimeText.read("99:00:00", 1000) == nil && TimeText.read("-1", 1000) == nil)
    }
}

@Suite struct SilenceTests {
    private func pictures(_ s: Studio) -> [Int: Peaks] { s.all.mapValues { x in var p = Peaks(), m = PeakMaker(channels: 1); x.l.withUnsafeBufferPointer { m.add($0.baseAddress!, $0.count) }; m.finish(); p.add(m.take(), length: x.l.count); return p } }
    @Test func findsThePauses() {
        let loud = Made.sine(300, -12, 1), quiet = Made.noise(-70, 48_000 * 3)
        var s = Studio([loud + quiet + loud + Made.silence(24_000) + loud])
        s.p.place(s.p.sounds[0], on: s.p.tracks[0].id, at: 0)
        let found = Silence.find(s.p, pictures(s), .init())!
        #expect(found.count == 1 && abs(found[0].0 - 60_000) < 300 && abs(found[0].1 - 180_000) < 300)
        s.p.cut(found, closes: true)
        #expect(abs(s.p.length - (48_000 * 6 + 24_000 - 120_000)) < 600 && s.p.problem == nil)
        // On another track somebody speaks meanwhile
        s = Studio([loud + quiet + loud, Made.sine(200, -20, 5)], tracks: 2)
        s.p.place(s.p.sounds[0], on: s.p.tracks[0].id, at: 0); s.p.place(s.p.sounds[1], on: s.p.tracks[1].id, at: 0)
        #expect(Silence.find(s.p, pictures(s), .init())!.isEmpty)
        s.p.tracks[1].isMuted = true
        #expect(Silence.find(s.p, pictures(s), .init())!.count == 1)
        // Without a picture nothing is called silent
        #expect(Silence.find(s.p, [:], .init())!.isEmpty)
    }
    @Test func manyHoursOfRepeatsEnd() {
        var s = Studio([Made.sine(300, -12, 0.01)])
        let id = s.p.place(s.p.sounds[0], on: s.p.tracks[0].id, at: 0)!
        s.p.setLoop(id, true); s.p.trim(id, start: false, to: .max / 2)
        let start = Date()
        #expect(Silence.find(s.p, pictures(s), .init())! .isEmpty && Date().timeIntervalSince(start) < 60)
        #expect(Silence.find(s.p, pictures(s), .init(), stop: { true }) == nil)
    }
}
