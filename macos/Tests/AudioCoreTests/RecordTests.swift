import Foundation
import Testing
@testable import AudioCore

/// A microphone that does not exist.
@MainActor final class Mouth: SoundInput {
    var permission = Permission.given, answer = true, asked = 0, isOpen = false, opened = 0, error: Trouble?
    var piece: (@Sendable (Piece) -> Void)?, ended: (@MainActor @Sendable () -> Void)?
    func askPermission() async -> Bool { asked += 1; return answer }
    func devices() -> [InputDevice] { [.init(id: "a", name: "Invented", channels: 1)] }
    func start(_ choice: InputChoice, piece: @escaping @Sendable (Piece) -> Void, ended: @escaping @MainActor @Sendable () -> Void) throws { if let error { throw error }; isOpen = true; opened += 1; self.piece = piece; self.ended = ended }
    func stop() { isOpen = false; piece = nil }
}

@Suite(.serialized) @MainActor struct RecordTests {
    let t = Temp(), mouth = Mouth()
    private func recorder(_ change: (inout Recorder.Limits) -> Void = { _ in }, away: @escaping @Sendable () -> Recorder.End? = { nil }) -> Recorder { var l = Recorder.Limits(); l.room = 1000; l.look = .milliseconds(10); change(&l); return Recorder(mouth, limits: l, away: away) }
    private var isEmpty: Bool { (try? FileManager.default.contentsOfDirectory(atPath: t.url.path).isEmpty) == true }
    private func until(_ what: String, _ ok: () -> Bool) async { let end = Date() + 15; while !ok(), Date() < end { try? await Task.sleep(for: .milliseconds(3)) }; #expect(ok(), "\(what)") }
    private func begin(_ r: Recorder, _ tr: Transport, rate: Int = 48_000, choice: InputChoice = .init(), from: Int = 0, shift: Int = 0, play: @escaping () throws -> Void = {}) {
        let folder = t.url
        Task { await r.record(into: folder, rate: rate, choice: choice, track: 7, name: "Voice", from: from, shift: shift, transport: tr, play: play) }
    }
    private func content(_ take: Recorder.Take) throws -> [Float] {
        let s = try SoundReader(t.url.appendingPathComponent(take.sound.file)); var a = [Float](repeating: 0, count: s.length), b = a
        #expect(s.read(0, s.length, &a, &b)); return a
    }

    @Test func keepsWhatComes() async throws {
        let r = recorder(), x = Made.noise(-20, 48_000), t0 = Transport.clock
        begin(r, Transport(Ear()), from: 4000)
        await until("open") { r.phase == .on }
        for k in 0..<10 { mouth.piece!(Piece(samples: Array(x[(k * 4800)..<(k * 4800 + 4800)]), channels: 1, rate: 48_000, clock: t0 + Double(k) / 10)) }
        await until("seen") { r.frames == 48_000 && r.start != nil }
        // It can already be read, before it is finished: this is what a crash leaves
        let file = try #require(try FileManager.default.contentsOfDirectory(atPath: t.url.path).first { $0.hasPrefix("rec-") && $0.hasSuffix(".caf") })
        #expect(try SoundReader(t.url.appendingPathComponent(file)).length == 48_000)
        await until("place") { FileManager.default.fileExists(atPath: t.url.appendingPathComponent(file).deletingPathExtension().appendingPathExtension("place").path) }
        r.stop()
        #expect(!mouth.isOpen)
        let take = try #require(await r.settled())
        let got = try content(take)
        #expect(got == x && take.start == 4000 && take.sound.isRecording && r.phase == .off && r.message == nil)
        #expect(try Peaks.of(t.url.appendingPathComponent(file)) == take.peaks)
    }
    /// The microphone's clock and the one of the speakers give the place, to the sample.
    @Test func inTimeWithTheOthers() async throws {
        let s = Studio([Made.noise(-30, 480_000)]), ear = Ear(live: true), tr = Transport(ear), r = recorder()
        begin(r, tr, from: 20_000, shift: 100) { try tr.play(.init(project: s.p, sources: s.sources, from: 20_000)) }
        await until("open") { r.phase == .on }
        var c = Transport.clock
        let first = c
        mouth.piece!(Piece(samples: Made.silence(480), channels: 1, rate: 48_000, clock: c))
        for _ in 0..<60 { c += 0.01; while Transport.clock < c + 0.01 { try await Task.sleep(for: .milliseconds(1)) }; mouth.piece!(Piece(samples: Made.silence(480), channels: 1, rate: 48_000, clock: c)) }
        await until("placed") { r.start != nil }
        r.stop()
        let take = try #require(await r.settled())
        // At the clock time `first` the speakers were at this place
        let want = 20_000 + (first - ear.start0) * 48_000 - 100
        #expect(abs(Double(take.start) - want) < 3, "\(take.start) \(want)")
        #expect(take.span.map { abs($0 - take.sound.length) < 5 } == true, "\(String(describing: take.span)) \(take.sound.length)")
        #expect(!ClockRepair.isNeeded(take, rate: 48_000))
        tr.stop()
    }
    /// The other tracks need seconds until they are heard: the recording is put right with their first sound.
    @Test func inTimeWhenPlayingStartsLate() async throws {
        final class Slow: SampleSource { let length: Int, s: any SampleSource, until: Double; init(_ s: any SampleSource, _ u: Double) { self.s = s; length = s.length; until = u }; func read(_ at: Int, _ n: Int, _ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>) -> Bool { while Transport.clock < until { Thread.sleep(forTimeInterval: 0.01) }; return s.read(at, n, l, r) } }
        var s = Studio([Made.noise(-30, 480_000)])
        s.p.place(s.p.sounds[0], on: s.p.tracks[0].id, at: 0)
        let ear = Ear(live: true), tr = Transport(ear), r = recorder(), slow = Slow(s.sources(s.p.sounds[0].id)!, Transport.clock + 2.8)
        begin(r, tr, from: 240_000) { try tr.play(.init(project: s.p, sources: { _ in slow }, from: 240_000)) }
        await until("open") { r.phase == .on }
        var c = Transport.clock
        let first = c
        mouth.piece!(Piece(samples: Made.silence(4800), channels: 1, rate: 48_000, clock: c))
        for _ in 0..<34 { c += 0.1; while Transport.clock < c { try await Task.sleep(for: .milliseconds(2)) }; mouth.piece!(Piece(samples: Made.silence(4800), channels: 1, rate: 48_000, clock: c)) }
        let time = try #require(tr.time(atClock: first))
        // Already while it runs: after a crash only this place is known
        #expect(r.start.map { abs(Double($0) - time) < 3 } == true, "\(String(describing: r.start)) \(time)")
        r.stop()
        let take = try #require(await r.settled())
        #expect(abs(Double(take.start) - time) < 3 && take.start < 160_000, "\(take.start) \(time)")
        tr.stop()
    }
    @Test func twoClocksAreBroughtTogether() throws {
        let u = t.url.appendingPathComponent(Project.newSoundName(isRecording: true)), w = try SoundWriter(u, rate: 48_000, channels: 1), x = Made.sine(440, -10, 4)
        try w.append(x, frames: x.count); w.finish()
        let before = try Data(contentsOf: u), n = x.count + 960
        let r = try ClockRepair.run(u, to: n, into: t.url), want = Made.sine(440 * Double(x.count) / Double(n), -10, Double(n) / 48_000)
        let s = try SoundReader(t.url.appendingPathComponent(r.sound.file)); var a = [Float](repeating: 0, count: n), b = a
        #expect(s.length == n && s.read(0, n, &a, &b) && (2000..<n - 2000).allSatisfy { abs(a[$0] - want[$0]) < 1e-3 })
        #expect(try Data(contentsOf: u) == before)
    }
    @Test func otherRateGapsAndStereo() async throws {
        let r = recorder(), t0 = Transport.clock
        begin(r, Transport(Ear()), choice: .init(isStereo: true))
        await until("open") { r.phase == .on }
        let x = Made.sine(440, -10, 1, 44_100)
        func piece(_ k: Int, _ at: Double) { mouth.piece!(Piece(samples: x[(k * 4410)..<(k * 4410 + 4410)].flatMap { [$0, -$0] }, channels: 2, rate: 44_100, clock: t0 + at)) }
        // Half a second is missing in the middle: silence takes its place
        for k in 0..<5 { piece(k, Double(k) / 10) }
        for k in 5..<10 { piece(k, Double(k) / 10 + 0.5) }
        await until("seen") { r.frames > 71_000 }
        r.stop()
        let take = try #require(await r.settled()), l = try content(take), want = Made.sine(440, -10, 1)
        #expect(abs(l.count - 72_000) < 3 && take.sound.channels == 2)
        #expect((2000..<22_000).allSatisfy { abs(l[$0] - want[$0]) < 1e-3 } && rms(l[26_000..<46_000]) < -80)
        #expect((50_000..<70_000).allSatisfy { abs(l[$0] - want[$0 - 24_000]) < 2e-3 })
    }
    @Test func everyEndKeepsWhatIsThere() async throws {
        final class Flag: @unchecked Sendable { var end: Recorder.End? }
        for why in [Recorder.End.gone, .silent, .diskFull, .tooLong, .locked, .asleep] {
            let flag = Flag()
            var got: Recorder.End?
            let r = recorder({ if why == .silent { $0.silence = 0.3 }; if why == .diskFull { $0.room = 1000 }; if why == .tooLong { $0.longest = 0.05 } }, away: { flag.end })
            r.onEnd = { got = $1 }
            begin(r, Transport(Ear()))
            await until("open") { r.phase == .on }
            mouth.piece!(Piece(samples: Made.noise(-20, 4800), channels: 1, rate: 48_000, clock: Transport.clock))
            await until("in") { r.frames == 4800 || r.phase == .off }
            switch why { case .gone: mouth.ended!(); case .locked: flag.end = .locked; case .asleep: r.stop(.asleep); case .diskFull: r.stop(.diskFull); default: break }
            await until("\(why)") { got != nil }
            let take = try #require(await r.settled())
            #expect(got == why && take.sound.length == 4800 && r.message?.contains("kept") == true && !mouth.isOpen)
        }
    }
    @Test func aDiskThatFailsEndsItCleanly() async throws {
        // Files of this process may only grow to 60,000 bytes for a moment
        var old = rlimit(); getrlimit(RLIMIT_FSIZE, &old)
        signal(SIGXFSZ, SIG_IGN)
        let r = recorder()
        begin(r, Transport(Ear()))
        await until("open") { r.phase == .on }
        let x = Made.noise(-20, 9600)
        mouth.piece!(Piece(samples: x, channels: 1, rate: 48_000, clock: 100))
        await until("in") { r.frames == 9600 }
        var small = old; small.rlim_cur = 60_000; setrlimit(RLIMIT_FSIZE, &small)
        mouth.piece!(Piece(samples: x, channels: 1, rate: 48_000, clock: 100.2))
        await until("ended") { r.phase == .off }
        setrlimit(RLIMIT_FSIZE, &old)
        let take = try #require(await r.settled())
        let got = try content(take)
        #expect(take.sound.length >= 9600 && Array(got[..<9600]) == x && r.message?.contains("kept") == true)
    }
    @Test func theDiskGetsFull() async throws {
        let f = try RecordingFile(folder: t.url, rate: 48_000, channels: 1, room: .max)
        f.add(Piece(samples: Made.noise(-20, 480), channels: 1, rate: 48_000, clock: 1))
        await until("low") { f.state.isLow }
        #expect(await f.finish().frames == 480)
    }
    /// A server that hangs: noticed, the microphone goes off, and what is not on the disk goes elsewhere.
    @Test func aDiskThatHangs() async throws {
        let gate = DispatchSemaphore(value: 0), hangs = Lock(false), other = Temp(), away = other.url, x = Made.noise(-20, 96_000), t0 = Transport.clock
        let r = recorder { $0.stall = 0.4; $0.silence = 60 }
        r.beforeWrite = { if hangs.get() { gate.wait(); gate.signal() } }
        r.rescue = { rate in let u = away.appendingPathComponent("R.naudio"); return (try? Store.create(u, Project(rate: rate))) == nil ? nil : u }
        var saved: URL?, late: Store.Found?, end: Recorder.End?
        r.onRescued = { saved = $0 }; r.onLate = { late = $1 }; r.onEnd = { end = $1 }
        begin(r, Transport(Ear(live: false)))
        await until("open") { mouth.isOpen }
        func piece(_ k: Int) { mouth.piece?(Piece(samples: Array(x[(k * 4800)..<(k * 4800 + 4800)]), channels: 1, rate: 48_000, clock: t0 + Double(k) / 10)) }
        for k in 0..<5 { piece(k) }
        await until("written") { r.frames == 24_000 && r.start != nil }
        hangs.set(true)
        for k in 5..<15 { piece(k) }
        await until("noticed") { r.phase == .off }
        #expect(!mouth.isOpen && end == .stalled && r.message?.contains("does not answer") == true)
        let l = try Store.load(try #require(saved)), f = try #require(l.found.first), s = try SoundReader(Store.sounds(saved!).appendingPathComponent(f.file))
        // Everything since the last time the disk had surely got it
        #expect(f.length == 72_000 && f.place?.track == "Voice")
        var a = [Float](repeating: 0, count: f.length), b = a
        #expect(s.read(0, f.length, &a, &b) && a == Array(x[0..<72_000]))
        // The disk answers after all: the recording there is told about, whole
        hangs.set(false); gate.signal()
        await until("late") { late != nil }
        #expect(late?.length == 72_000)
    }
    @Test func permission() async throws {
        mouth.permission = .notAsked; mouth.answer = false
        let r = recorder()
        #expect(mouth.asked == 0)
        begin(r, Transport(Ear()))
        await until("refused") { r.isRefused }
        #expect(mouth.asked == 1 && mouth.opened == 0 && r.phase == .off && r.message != nil && isEmpty)
        // Not enough room: the microphone is not even opened
        mouth.permission = .given
        let full = recorder { $0.room = .max }
        begin(full, Transport(Ear()))
        await until("full") { full.message != nil }
        #expect(mouth.opened == 0)
        // It cannot be opened: no empty file stays
        mouth.error = Trouble(.gone, "No microphone.")
        let bad = recorder()
        begin(bad, Transport(Ear()))
        await until("bad") { bad.message != nil }
        await until("nothing left") { (try? FileManager.default.contentsOfDirectory(atPath: t.url.path).isEmpty) == true }
        #expect(!mouth.isOpen && bad.phase == .off)
    }
    @Test func nothingCame() async throws {
        let r = recorder { $0.silence = 0.1 }
        begin(r, Transport(Ear()))
        await until("ended") { r.message != nil && r.phase == .off }
        #expect(await r.settled() == nil)
        #expect(!mouth.isOpen && isEmpty)
    }
}

final class Lock<T: Sendable>: @unchecked Sendable { private let l = NSLock(); private var x: T; init(_ x: T) { self.x = x }; func get() -> T { l.withLock { x } }; func set(_ y: T) { l.withLock { x = y } } }
