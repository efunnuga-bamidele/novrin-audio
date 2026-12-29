import CryptoKit
import Foundation
import Testing
@testable import AudioCore

@Suite struct StoreTests {
    private let t = Temp()
    /// A real project folder with one sound of a second.
    private func make(_ name: String = "A") throws -> (url: URL, p: Project, stamp: Store.Stamp) {
        let u = t.url.appendingPathComponent(name + ".naudio")
        _ = try Store.create(u, Project())
        let src = try t.file("s-\(name).caf", [Made.noise(-20, 48_000)], rate: 48_000), i = try Importer.run(src, rate: 48_000, into: Store.sounds(u)) { _ in true }
        var p = Project(), s = i.sound
        s.id = 1
        p.sounds = [s]
        p.addTrack()
        p.place(s, on: p.tracks[0].id, at: 0)
        return (u, p, try Store.save(p, in: u, over: .anything))
    }
    private func names(_ u: URL) -> [String] { try! FileManager.default.contentsOfDirectory(atPath: u.path).sorted() }

    @Test func thereAndBack() throws {
        let (u, p, stamp) = try make(), l = try Store.load(u)
        #expect(l.project == p && l.stamp == stamp && l.found.isEmpty && names(u) == ["Sounds", "project.json"])
        #expect(throws: Trouble.self) { try Store.create(u, Project()) }
        let box = SoundBox()
        #expect(box.open(p.sounds[0], in: u, rate: 48_000) == nil && box.has(1))
        #expect(box.open(p.sounds[0], in: u, rate: 44_100) != nil)
    }
    @Test func changedByOthersIsNotOverwritten() throws {
        var (u, p, stamp) = try make()
        var other = p
        other.info.title = "Other"
        try Store.save(other, in: u, over: .anything)
        p.info.title = "Mine"
        #expect { try Store.save(p, in: u, over: .known(stamp)) } throws: { ($0 as? Trouble)?.kind == .changedOutside }
        #expect(try Store.load(u).project == other && names(u) == ["Sounds", "project.json"])
        stamp = try Store.load(u).stamp
        stamp = try Store.save(p, in: u, over: .known(stamp))
        #expect(try Store.load(u).project == p)
        // Damaged from outside: it stays as it is, until the user decides
        let bad = Data("{ damaged".utf8)
        try bad.write(to: u.appendingPathComponent("project.json"))
        #expect(throws: Trouble.self) { try Store.save(p, in: u, over: .known(stamp)) }
        #expect(throws: Trouble.self) { try Store.load(u) }
        #expect(try Data(contentsOf: u.appendingPathComponent("project.json")) == bad)
    }
    @Test func aWrongProjectIsNeverWritten() throws {
        var (u, p, stamp) = try make()
        let good = p
        p.tracks[0].clips[0].length = 99_999_999
        #expect(throws: Trouble.self) { try Store.save(p, in: u, over: .known(stamp)) }
        #expect(try Store.load(u).project == good)
    }
    @Test func fullOrLockedDisk() throws {
        let (u, p, stamp) = try make()
        chmod(u.path, 0o500)
        defer { chmod(u.path, 0o700) }
        #expect { try Store.save(p, in: u, over: .known(stamp)) } throws: { ($0 as? Trouble)?.kind == .disk }
        #expect(try Store.load(u).project == p)
    }
    @Test func deletedWhileOpen() throws {
        let (u, p, stamp) = try make()
        try FileManager.default.removeItem(at: u)
        #expect { try Store.save(p, in: u, over: .known(stamp)) } throws: { ($0 as? Trouble)?.kind == .gone }
        #expect(!FileManager.default.fileExists(atPath: u.path))
    }
    @Test func copies() throws {
        let (u, p, _) = try make(), to = t.url.appendingPathComponent("B.naudio")
        _ = try Store.copy(p, from: u, to: to, replaces: false)
        #expect(try Store.load(to).project == p)
        let f = p.sounds[0].file
        #expect(try Data(contentsOf: Store.sounds(to).appendingPathComponent(f)) == Data(contentsOf: Store.sounds(u).appendingPathComponent(f)))
        let before = names(t.url)
        #expect(throws: Trouble.self) { try Store.copy(p, from: u, to: to, replaces: false) }
        #expect(throws: Trouble.self) { try Store.copy(p, from: u, to: u, replaces: true) }
        #expect(throws: Trouble.self) { try Store.copy(p, from: u, to: u.appendingPathComponent("In.naudio"), replaces: false) }
        #expect(throws: Trouble.self) { try Store.copy(p, from: u, to: self.t.url.appendingPathComponent("C.naudio"), replaces: false, progress: { _ in false }) }
        #expect(names(t.url) == before)
        // A missing sound is missing in the copy too, and nothing else happens
        unlink(Store.sounds(u).appendingPathComponent(f).path)
        _ = try Store.copy(p, from: u, to: t.url.appendingPathComponent("D.naudio"), replaces: false, missing: [1])
        #expect(try Store.load(t.url.appendingPathComponent("D.naudio")).project == p)
        #expect(SoundBox().open(p.sounds[0], in: t.url.appendingPathComponent("D.naudio"), rate: 48_000) != nil)
    }
    @Test func followsAMovedFolder() throws {
        let (u, _, _) = try make(), f = Folder(u), to = t.url.appendingPathComponent("Moved.naudio")
        try FileManager.default.moveItem(at: u, to: to)
        #expect(f.url.lastPathComponent == "Moved.naudio" && FileManager.default.fileExists(atPath: f.url.path))
    }
    @Test func strangeFoldersAreRefused() throws {
        let (u, p, _) = try make()
        #expect(throws: Trouble.self) { try Store.load(self.t.url) }
        #expect(throws: Trouble.self) { try Store.load(self.t.url.appendingPathComponent("nothing.naudio")) }
        // A pipe instead of a file must not hang, and a link is not followed
        let notes = u.appendingPathComponent("project.json")
        unlink(notes.path); mkfifo(notes.path, 0o600)
        #expect(throws: Trouble.self) { try Store.load(u) }
        unlink(notes.path); symlink("/etc/hosts", notes.path)
        #expect(throws: Trouble.self) { try Store.load(u) }
        // The same for a sound
        let s = Store.sounds(u).appendingPathComponent(p.sounds[0].file)
        unlink(s.path); mkfifo(s.path, 0o600)
        #expect(SoundBox().open(p.sounds[0], in: u, rate: 48_000) != nil)
        unlink(s.path); try Data(repeating: 7, count: 3000).write(to: s)
        #expect(SoundBox().open(p.sounds[0], in: u, rate: 48_000) != nil)
    }
    @Test func recordingsThatNobodyKnowsAreFound() throws {
        let (u, _, _) = try make(), name = Project.newSoundName(isRecording: true), w = try SoundWriter(Store.sounds(u).appendingPathComponent(name), rate: 48_000, channels: 1)
        try w.append(Made.noise(-20, 5000), frames: 5000)
        // Never finished: the app was killed. Half a sample is at its end
        let h = try FileHandle(forWritingTo: w.url); try h.seekToEnd(); try h.write(contentsOf: Data([1, 2])); try h.close()
        try JSONEncoder().encode(Place(start: 777, from: 800, track: "Voice")).write(to: w.url.deletingPathExtension().appendingPathExtension("place"))
        let l = try Store.load(u)
        #expect(l.found == [.init(file: name, length: 5000, channels: 1, place: Place(start: 777, from: 800, track: "Voice"))])
    }
    /// Its disk is gone, or somebody deleted it: never a copy without its sounds that calls itself complete.
    @Test func aCopyIsWholeOrFails() throws {
        let (u, p, _) = try make(), box = SoundBox(), to = t.url.appendingPathComponent("B.naudio"), left = Project.newSoundName(isRecording: true)
        #expect(box.open(p.sounds[0], in: u, rate: 48_000) == nil)
        let bytes = try Data(contentsOf: Store.sounds(u).appendingPathComponent(p.sounds[0].file))
        #expect { try Store.copy(p, from: u, to: to, replaces: false, extra: [left]) } throws: { ($0 as? Trouble)?.kind == .gone }
        try FileManager.default.removeItem(at: u)
        #expect { try Store.copy(p, from: u, to: to, replaces: false) } throws: { ($0 as? Trouble)?.kind == .gone }
        #expect(names(t.url).allSatisfy { !$0.hasSuffix("naudio") && !$0.hasSuffix("saving") })
        // The app still holds the sound open
        _ = try Store.copy(p, from: u, to: to, replaces: false, open: box.sources)
        #expect(try Data(contentsOf: Store.sounds(to).appendingPathComponent(p.sounds[0].file)) == bytes)
        // What the user knows to be missing holds up nothing
        #expect(try Store.load({ let x = t.url.appendingPathComponent("C.naudio"); _ = try Store.copy(p, from: u, to: x, replaces: false, missing: [1]); return x }()).project == p)
    }
    @Test func impossiblePlacesAreIgnored() throws {
        let (u, _, _) = try make(), name = Project.newSoundName(isRecording: true), w = try SoundWriter(Store.sounds(u).appendingPathComponent(name), rate: 48_000, channels: 1)
        try w.append(Made.noise(-20, 5000), frames: 5000); w.finish()
        for x in [Place(start: .min, from: 1, track: "V"), Place(start: 0, from: .max, track: "V"), Place(start: 0, from: 0, track: String(repeating: "x", count: 5000))] {
            try JSONEncoder().encode(x).write(to: w.url.deletingPathExtension().appendingPathExtension("place"))
            let f = try Store.load(u).found
            #expect(f.count == 1 && f[0].place == nil)
        }
    }
    @Test func linksIntoAProject() throws {
        let (u, _, _) = try make(), link = t.url.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: Store.sounds(u))
        #expect(Exporter.refusal(link.appendingPathComponent("x.wav"), sources: []) != nil)
        let own = try t.file("own.wav", [Made.noise(-20, 100)], rate: 48_000), id = try #require(FileID(own))
        let moved = t.url.appendingPathComponent("moved.wav")
        try FileManager.default.moveItem(at: own, to: moved)
        #expect(Exporter.refusal(moved, sources: [own], known: [id]) != nil)
    }
    @Test func theAppsOwnFolder() throws {
        let f = t.url.appendingPathComponent("Den"), d = try #require(Den(f)), p = try make().p
        // Only one app at a time
        #expect(Den(f) == nil)
        try d.keep(.init(path: "/x/A.naudio", base: "abc", project: p), "one")
        #expect(d.left().map(\.slot) == ["one"] && d.left()[0].kept.project == p)
        try Data("rubbish".utf8).write(to: f.appendingPathComponent("Safety/two.json"))
        #expect(d.left().map(\.slot) == ["one"] && names(f.appendingPathComponent("Safety")).contains("two.unreadable"))
        d.forget("one")
        #expect(d.left().isEmpty)
        let n = d.newPlace()
        _ = try Store.create(n, Project())
        #expect(d.isOurs(n) && d.unsaved().map(\.lastPathComponent) == [n.lastPathComponent] && !d.isOurs(t.url))
        d.remove(t.url.appendingPathComponent("A.naudio"))
        #expect(FileManager.default.fileExists(atPath: t.url.appendingPathComponent("A.naudio").path))
        d.remove(n)
        #expect(d.unsaved().isEmpty)
    }
}
