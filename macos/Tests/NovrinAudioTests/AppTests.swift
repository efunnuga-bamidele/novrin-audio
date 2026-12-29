import AudioCore
import Foundation
import Testing
@testable import NovrinAudio

/// Everything in a folder of its own, with speakers nobody hears and an invented microphone.
@MainActor private final class Desk {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("novrin-audio-app-\(UUID().uuidString)"), den: Den, model: AudioModel, keeper: Keeper, mouth = Pretend(), out = Hush(), bin: URL
    init(_ p: Project = Project(), start: Bool = false) throws {
        bin = url.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        // The user's Trash stays out of it
        Bin.put = { u in (try? FileManager.default.moveItem(at: u, to: u.deletingLastPathComponent().appendingPathComponent("trashed " + u.lastPathComponent))) != nil }
        den = try #require(Den(url.appendingPathComponent("den")))
        let home = den.newPlace(), stamp = try Store.create(home, p)
        var l = Recorder.Limits(); l.room = 1000
        model = AudioModel(p, showsStart: start, output: out, input: mouth, recording: l)
        keeper = Keeper(model, home, stamp, den: den)
        keeper.pause = 0.05
    }
    deinit { try? FileManager.default.removeItem(at: url) }
    func file(_ name: String, _ x: [[Float]]) throws -> URL { let u = url.appendingPathComponent(name); try Demo.write(x, to: u); return u }
    func until(_ what: String, within s: Double = 15, _ ok: () -> Bool) async { let end = Date() + s; while !ok(), Date() < end { try? await Task.sleep(for: .milliseconds(5)) }; #expect(ok(), "\(what)") }
    func saved() async { await until("saved") { !keeper.hasUnsaved } }
    func names(_ u: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: u.path)) ?? []).sorted() }
}
private func tone(_ seconds: Double, _ a: Float = 0.2) -> [Float] { (0..<Int(seconds * 48_000)).map { a * sin(Float($0 % 480) * 2 * .pi / 48) } }

@Suite(.serialized) @MainActor struct ModelTests {
    @Test func bringingInAndUndo() async throws {
        let d = try Desk(), m = d.model, u = try d.file("A.wav", [tone(1)]), before = try Data(contentsOf: u)
        await m.bring([u, try d.file("B.wav", [tone(2), tone(2)])])
        #expect(m.project.tracks.count == 2 && m.project.tracks.map { $0.clips.count } == [1, 1] && m.project.sounds.map(\.channels) == [1, 2])
        let full = m.project
        m.undo(); m.undo()
        // The clips are gone, the sounds stay in the list: their files are there
        #expect(m.project.length == 0 && m.project.sounds.count == 2 && m.undoTitle == nil)
        m.redo(); m.redo()
        #expect(m.project == full)
        await d.saved()
        #expect(try Store.load(d.keeper.url).project == full)
        #expect(try Data(contentsOf: u) == before)
        // Something that is no sound changes nothing
        let bad = d.url.appendingPathComponent("x.wav")
        try Data("RIFF nonsense".utf8).write(to: bad)
        await m.bring([bad])
        #expect(m.project == full && m.said.contains("x.wav"))
        #expect(d.names(Store.sounds(d.keeper.url)).filter { $0.hasSuffix(".caf") }.count == 2)
    }
    /// When the other tracks stood still during a recording, the user hears of it.
    @Test func aStandstillIsSaid() async throws {
        for stumbles in [false, true] {
            let d = try Desk(), m = d.model
            await m.bring([try d.file("A.wav", [tone(5)])])
            m.addTrack()
            m.record()
            await d.until("recording") { m.isRecording && m.recorder.frames > 24_000 && d.out.loudest > 0 }
            if stumbles { d.out.stumble(0.2); let n = m.recorder.frames; await d.until("goes on") { m.recorder.frames > n + 14_400 } }
            m.stopRecording()
            await d.until("taken") { m.project.sounds.count > 1 && !m.isRecording && m.said.contains("Recorded") }
            #expect(m.said.contains("stood still") == stumbles, "\(m.said)")
        }
    }
    /// “2” on the way to “24” leaves no marks, and typing is one step.
    @Test func typingIsOneStep() async throws {
        let d = try Desk(), m = d.model
        await m.bring([try d.file("A.wav", [tone(3)])])
        let c = try #require(m.one), old = m.project
        #expect(m.change(c.id, "Fade In", { $0.fadeIn = 2 }) == nil)
        #expect(m.change(c.id, "Fade In", { $0.fadeIn = 24_000 }) == nil)
        #expect(m.project.clip(c.id)?.fadeIn == 24_000)
        m.endStep()
        #expect(m.change(c.id, "Fade In", { $0.fadeIn = 100 }) == nil)
        m.undo()
        #expect(m.project.clip(c.id)?.fadeIn == 24_000)
        m.undo()
        #expect(m.project == old)
        // What is not possible is refused as a whole
        #expect(m.change(c.id, "Volume", { $0.gain = 900 }) != nil && m.project == old && m.undoTitle?.hasPrefix("Bring In") == true)
        for i in 0..<250 { m.attempt("x") { $0.beat.tempo = 60 + Double(i % 2) } }
        var n = 0
        while m.undoTitle != nil { m.undo(); n += 1 }
        #expect(n == AudioModel.steps)
    }
    @Test func recordsOntoATake() async throws {
        let d = try Desk(), m = d.model
        await m.bring([try d.file("A.wav", [tone(3)])])
        let old = m.project
        #expect(d.mouth.asked == 0 && !d.mouth.isOpen)
        m.go(to: 48_000)
        m.record()
        await d.until("recording") { m.recorder.frames > 30_000 }
        #expect(d.mouth.asked == 1 && d.mouth.isOpen)
        // Nothing else changes the project meanwhile
        m.delete()
        #expect(m.attempt("x", { $0.tracks = [] }) != nil && m.project == old)
        m.stopRecording()
        #expect(!d.mouth.isOpen)
        await d.until("taken") { !m.isRecording && !m.isTaking }
        let t = m.project.tracks[0], new = try #require(m.one)
        #expect(new.start == 48_000 && new.length > 25_000 && !new.isOff && t.clips.contains { $0.isOff } && m.project.problem == nil)
        #expect(m.project.sounds.last?.isRecording == true)
        await d.saved()
        #expect(try Store.load(d.keeper.url).project == m.project)
        // The other take again
        let off = try #require(t.clips.first { $0.isOff })
        m.pick([off.id]); m.useTake()
        #expect(m.project.clip(off.id)?.isOff == false && m.project.clip(new.id)?.isOff == true)
        m.undo(); m.undo()
        #expect(m.project.tracks == old.tracks && m.project.sounds.count == 2)
    }
    @Test func microphoneGone() async throws {
        let d = try Desk(), m = d.model
        m.record()
        await d.until("recording") { m.recorder.frames > 10_000 }
        d.mouth.pullOut()
        await d.until("taken") { !m.isRecording && !m.isTaking }
        #expect(m.said.contains("microphone was gone") && m.project.length > 5000 && m.project.tracks.count == 1)
        #expect(!d.mouth.isOpen)
    }
    /// 64 tracks are the most. What is refused is not called done.
    @Test func whatIsRefusedIsNotCalledDone() async throws {
        let d = try Desk(), m = d.model, u = try d.file("x.wav", [tone(1)])
        await m.bring([u])
        let sounds = Store.sounds(d.keeper.url), left = Project.newSoundName(isRecording: true)
        try FileManager.default.copyItem(at: sounds.appendingPathComponent(m.project.sounds[0].file), to: sounds.appendingPathComponent(left))
        #expect(m.attempt("x") { while $0.tracks.count < Limits.tracks { $0.addTrack() } } == nil)
        m.pick(track: m.project.tracks[0].id)
        await d.saved()
        m.setFound(try Store.load(d.keeper.url).found)
        let old = m.project
        await m.take(m.found[0])
        #expect(m.project == old && m.found.count == 1 && m.said.contains("could not"))
        await m.bring([u], at: 0)
        #expect(m.project == old && m.said.contains("not brought in"))
        #expect(d.names(sounds).filter { $0.hasSuffix(".caf") }.count == 2)
        // Still there after moving to another place
        let to = d.url.appendingPathComponent("Mine.naudio")
        #expect(await d.keeper.save(as: to) == nil)
        #expect(try Store.load(to).found.map(\.file) == [left])
        m.deleteTrack(try #require(m.trackID))
        // A name that is very long already
        m.setFound([.init(file: left, length: 48_000, channels: 1, place: Place(start: 0, from: 0, track: String(repeating: "x", count: 300)))])
        await m.take(m.found[0])
        #expect(m.found.isEmpty && m.project.sounds.last?.file == left)
    }
    @Test func undoneRateKeepsTheSounds() async throws {
        let d = try Desk(), m = d.model
        m.go(to: 48_000); m.addMarker()
        let marked = m.project
        m.attempt("x") { $0.markers = [] }
        m.attempt("Sample Rate") { $0.rate = 44_100 }
        await m.bring([try d.file("A.wav", [tone(1)])])
        for _ in 0..<3 { m.undo() }
        #expect(m.project.rate == 44_100 && marked.rate == 48_000 && m.project.problem == nil)
                #expect(m.project.markers.map(\.at) == [44_100])
        await d.saved()
        let l = try Store.load(d.keeper.url)
        #expect(SoundBox().open(l.project.sounds[0], in: d.keeper.url, rate: l.project.rate) == nil)
    }
    /// Also from another window.
    @Test func ownFilesAreRemembered() async throws {
        let d = try Desk(), u = try d.file("A.wav", [tone(1)])
        await d.model.bring([u])
        #expect(Exporter.refusal(u, sources: AudioModel.origins, known: AudioModel.originIDs) != nil)
    }
    @Test func deletingClosesTheGap() async throws {
        let d = try Desk(), m = d.model
        await m.bring([try d.file("A.wav", [tone(3)]), try d.file("B.wav", [tone(3)])])
        let first = m.project.tracks[0].id
        m.select(48_000, 96_000, track: first)
        m.delete(closes: true)
        #expect(m.project.track(first)?.clips.map(\.end).max() == 96_000 && m.project.tracks[1].clips[0].end == 144_000)
        m.undo()
        m.select(48_000, 96_000, track: nil)
        m.delete(closes: true)
        #expect(m.project.length == 96_000)
        m.undo()
        // Copied time keeps its place inside the selection
        m.select(40_000, 60_000, track: first)
        #expect(m.copy())
        m.unselect(); m.go(to: 200_000); m.pick(track: first); m.paste()
        #expect(m.project.track(first)?.clips.last.map { $0.start == 200_000 && $0.length == 20_000 && $0.offset == 40_000 } == true && m.cursor == 220_000)
    }
    @Test func silencesAreShownFirst() async throws {
        let d = try Desk(), m = d.model
        await m.bring([try d.file("A.wav", [tone(1) + [Float](repeating: 0, count: 144_000) + tone(1)])])
        m.openQuiet()
        await d.until("found") { m.quiet?.isReady == true }
        #expect(m.quiet?.found.count == 1 && m.project.length == 240_000)
        m.removeQuiet()
        #expect(m.project.length < 150_000 && m.quiet == nil)
        m.undo()
        #expect(m.project.length == 240_000)
    }
    @Test func missingSoundsKeepTheirPlace() async throws {
        let d = try Desk(), m = d.model, u = try d.file("A.wav", [tone(2)])
        await m.bring([u])
        let p = m.project, id = p.sounds[0].id
        unlink(Store.sounds(d.keeper.url).appendingPathComponent(p.sounds[0].file).path)
        m.moved()
        await d.until("noticed") { !m.missing.isEmpty }
        #expect(m.project == p)
        // A file that is too short for its clip does not take its place
        await m.find(id, try d.file("short.wav", [tone(0.5)]))
        #expect(m.missing[id] != nil && m.project == p)
        await m.find(id, u)
        #expect(m.missing.isEmpty && m.project.tracks == p.tracks && m.project.sounds[0].file != p.sounds[0].file)
    }
    @Test func playsAndFollowsChanges() async throws {
        let d = try Desk(), m = d.model
        await m.bring([try d.file("A.wav", [tone(0.6)])])
        m.playOrStop()
        #expect(m.live.isPlaying)
        await d.until("heard") { d.out.loudest > 0.1 }
        m.change("Limiter") { $0.master.limits = false }
        #expect(m.live.isPlaying)
        await d.until("ends by itself, back where it began") { !m.live.isPlaying && m.now == 0 }
        m.repeats = true
        m.playOrStop()
        try await Task.sleep(for: .seconds(1.1))
        #expect(m.live.isPlaying && m.live.time < 30_000)
        m.playOrStop()
        #expect(!m.live.isPlaying)
    }
}

@Suite(.serialized) @MainActor struct KeeperTests {
    @Test func savingAsAndReplacing() async throws {
        let d = try Desk(), m = d.model, home = d.keeper.url
        await m.bring([try d.file("A.wav", [tone(1)])])
        await d.saved()
        // Kept safe, and the copy goes when the project has it
        await d.until("no copy left") { d.den.left().isEmpty }
        let to = d.url.appendingPathComponent("Mine.naudio")
        #expect(await d.keeper.save(as: to) == nil)
        #expect(!d.keeper.isHome && d.keeper.name == "Mine" && !FileManager.default.fileExists(atPath: home.path))
        #expect(try Store.load(to).project == m.project)
        await d.until("sounds open there") { m.box.has(m.project.sounds[0].id) }
        // Another project at that place goes to the Trash as a whole
        let e = try Desk()
        await e.model.bring([try e.file("B.wav", [tone(1)])])
        #expect(await e.keeper.save(as: to) == nil)
        #expect(d.names(d.url).contains("trashed Mine (replaced).naudio"))
        #expect(try Store.load(to).project == e.model.project)
        #expect(try Store.load(d.url.appendingPathComponent("trashed Mine (replaced).naudio")).project == m.project)
    }
    @Test func changedByOthers() async throws {
        let d = try Desk(), m = d.model
        await m.bring([try d.file("A.wav", [tone(1)])])
        let to = d.url.appendingPathComponent("Mine.naudio"), json = to.appendingPathComponent("project.json")
        #expect(await d.keeper.save(as: to) == nil)
        var other = m.project
        other.info.title = "Other"
        _ = try Store.save(other, in: to, over: .anything)
        let theirs = try Data(contentsOf: json)
        m.addMarker()
        await d.until("noticed") { d.keeper.problem?.kind == .changedOutside }
        m.go(to: 100); m.addMarker()
        #expect(await d.keeper.saveNow() == false)
        #expect(try Data(contentsOf: json) == theirs)
        // What is in the window is kept meanwhile
        await d.until("kept") { d.den.left().first?.kept.project == m.project }
        #expect(await d.keeper.saveNow(anyway: true))
        #expect(try Store.load(to).project == m.project)
        other.info.title = "Third"
        _ = try Store.save(other, in: to, over: .anything)
        m.go(to: 200); m.addMarker()
        await d.until("noticed again") { d.keeper.problem?.kind == .changedOutside }
        #expect(await d.keeper.readAgain() == nil)
        #expect(m.project == other && d.keeper.problem == nil && !d.keeper.hasUnsaved)
        await d.until("copy gone") { d.den.left().isEmpty }
    }
    @Test func followsAMovedProject() async throws {
        let d = try Desk(), m = d.model
        let to = d.url.appendingPathComponent("Mine.naudio"), moved = d.url.appendingPathComponent("Moved.naudio")
        #expect(await d.keeper.save(as: to) == nil)
        try FileManager.default.moveItem(at: to, to: moved)
        await m.bring([try d.file("A.wav", [tone(1)])])
        await d.saved()
        #expect(try Store.load(moved).project == m.project)
        #expect(d.keeper.name == "Moved" && !FileManager.default.fileExists(atPath: to.path))
        // Gone altogether: said, and the copy stays
        try FileManager.default.removeItem(at: moved)
        m.addMarker()
        await d.until("said") { d.keeper.problem != nil }
        await d.until("and the copy is there") { d.den.left().first?.kept.project == m.project }
    }
    /// A recording that a crash left behind comes along to the new place.
    @Test func foundRecordingComesAlong() async throws {
        let d = try Desk(), m = d.model, u = try d.file("x.wav", [tone(1)])
        await m.bring([u])
        let sounds = Store.sounds(d.keeper.url), own = m.project.sounds[0].file, left = Project.newSoundName(isRecording: true)
        try FileManager.default.copyItem(at: sounds.appendingPathComponent(own), to: sounds.appendingPathComponent(left))
        await d.saved()
        let found = try Store.load(d.keeper.url).found
        #expect(found.map(\.file) == [left])
        m.setFound(found)
        let to = d.url.appendingPathComponent("Mine.naudio")
        #expect(await d.keeper.save(as: to) == nil)
        #expect(try Store.load(to).found.map(\.file) == [left])
        await m.take(found[0])
        #expect(m.found.isEmpty && m.project.tracks.last?.clips.count == 1 && m.project.sounds.count == 2)
    }
}

@Suite(.serialized) @MainActor struct AppTests {
    private func app() -> AppDelegate { let a = AppDelegate(); a.makeOutput = { Hush() }; a.makeInput = { Pretend() }; a.patience = 5; return a }
    private func voice(_ d: Desk, _ x: DocumentWindow) async throws { await x.model.bring([try d.file("\(UUID().uuidString).wav", [tone(0.5)])]) }

    /// Cancelling the end leaves every project where it is.
    @Test func quittingIsAllOrNothing() async throws {
        let d = try Desk(), a = app()
        await a.start(d.url.appendingPathComponent("app"), shows: false)
        await a.new(shows: false)
        try #require(a.documents.count == 2)
        for x in a.documents { try await voice(d, x) }
        let urls = a.documents.map(\.keeper.url)
        a.documents[0].ask = { _ in .alertThirdButtonReturn }
        a.documents[1].ask = { _ in .alertSecondButtonReturn }
        #expect(await a.mayEnd() == false)
        for (x, u) in zip(a.documents, urls) { #expect(x.keeper.url == u && (try? Store.load(u)) != nil) }
        a.documents[1].ask = { _ in .alertThirdButtonReturn }
        #expect(await a.mayEnd())
        #expect(urls.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    }
    /// The disk of a project is away at the start: its changes wait for it.
    @Test func changesWaitForTheirDisk() async throws {
        let d = try Desk(), folder = d.url.appendingPathComponent("app"), to = d.url.appendingPathComponent("Mine.naudio"), away = d.url.appendingPathComponent("away")
        await d.model.bring([try d.file("A.wav", [tone(1)])])
        #expect(await d.keeper.save(as: to) == nil)
        let l = try Store.load(to)
        var p = l.project
        p.info.title = "Changed"
        do { let den = try #require(Den(folder)); try den.keep(.init(path: to.path, base: l.stamp.digest, project: p), "one") }
        try FileManager.default.moveItem(at: to, to: away)
        let a = app()
        await a.start(folder, shows: false)
        #expect(a.documents.count == 1 && a.documents[0].model.showsStart)
        #expect(a.den?.left().count == 1)
        try FileManager.default.moveItem(at: away, to: to)
        #expect(await a.open(to, shows: false) == nil)
        let x = try #require(a.documents.last)
        #expect(x.model.project == p && x.keeper.hasUnsaved)
        #expect(await x.keeper.saveNow())
        #expect(try Store.load(to).project == p)
    }
    /// Notes whose project was damaged come back at once, and the copy goes only when they are safe.
    @Test func notesOfADamagedProject() async throws {
        let d = try Desk(), folder = d.url.appendingPathComponent("app"), to = d.url.appendingPathComponent("Mine.naudio")
        var p = Project()
        _ = try Store.create(to, p)
        p.addTrack("Voice")
        do { let den = try #require(Den(folder)); try den.keep(.init(path: to.path, base: "x", project: p), "one") }
        try Data("{".utf8).write(to: to.appendingPathComponent("project.json"))
        let a = app()
        await a.start(folder, shows: false)
        let x = try #require(a.documents.last)
        #expect(x.model.project == p && a.den?.left().isEmpty == true)
        #expect(try Store.load(x.keeper.url).project == p)
        #expect(try Data(contentsOf: to.appendingPathComponent("project.json")) == Data("{".utf8))
    }
    /// A recording that cannot be read is not thrown away with an empty project.
    @Test func emptyProjectsWithRecordingsGoToTheTrash() async throws {
        let d = try Desk(), folder = d.url.appendingPathComponent("app")
        let u: URL
        do { let den = try #require(Den(folder)); u = den.newPlace() }
        _ = try Store.create(u, Project())
        try Data("odd".utf8).write(to: Store.sounds(u).appendingPathComponent(Project.newSoundName(isRecording: true)))
        let a = app()
        await a.start(folder, shows: false)
        #expect(d.names(folder.appendingPathComponent("Projects")).contains { $0.hasPrefix("trashed") })
    }
}
