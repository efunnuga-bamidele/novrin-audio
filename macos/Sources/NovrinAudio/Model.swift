import AppKit
import AudioCore
import Observation

/// What moves many times a second. Apart from the rest, so that only the meters are drawn again.
@MainActor @Observable final class Live {
    var time = 0
    var isPlaying = false
    var tracks: [Int: (l: Float, r: Float)] = [:]
    var left: Float = 0
    var right: Float = 0
    var shortTerm: Double?
    var integrated: Double?
    var truePeak = -Double.infinity
}

/// One open project and what is being done to it. The window only shows this and passes on clicks and keys.
@MainActor @Observable final class AudioModel {
    enum Tab: String, CaseIterable { case clip = "Clip", track = "Track", record = "Record", project = "Project" }
    /// Selected time, on one track or on all.
    struct Stretch: Equatable { var from: Int, to: Int, track: Int?; var length: Int { to - from } }
    /// Long silences that would go.
    struct Quiet { var settings = Silence.Settings(); var found: [(Int, Int)] = []; var isReady = false; var saved: Int { found.reduce(0) { $0 + $1.1 - $1.0 } } }
    struct Measured: Equatable, Sendable { let loudness: Double?, truePeak: Double, revision: Int }

    private(set) var project: Project
    private(set) var revision = 0
    private(set) var showsStart: Bool
    var tab = Tab.clip
    /// One line about the last thing that happened.
    private(set) var said = ""
    var isLight = false

    private(set) var picked: Set<Int> = []
    private(set) var trackID: Int?
    /// The play position while nothing plays.
    private(set) var cursor = 0
    private(set) var stretch: Stretch?
    /// The chosen point of a volume line.
    private(set) var point: (track: Int, at: Int)?
    var snaps = true
    var showsBeats = false
    var showsLines = false
    var repeats = false { didSet { if repeats != oldValue { follow() } } }
    /// Listening without the cleaning.
    var isBefore = false { didSet { if isBefore != oldValue { follow(); say(isBefore ? "You hear the tracks as they were before cleaning. An export always has the cleaning." : "You hear the tracks with their cleaning.") } } }
    /// Bars before a recording.
    var countIn = 0
    var choice = InputChoice()
    /// Moves recordings to an earlier place, in thousandths of a second.
    var shift = 0.0

    private(set) var missing: [Int: String] = [:]
    private(set) var found: [Store.Found] = []
    private(set) var busy: Busy?
    private(set) var quiet: Quiet?
    private(set) var measured: Measured?
    var showsExport = false
    /// What was chosen for the last export.
    var export = ExportSettings()
    /// Changes when a picture of a sound is ready.
    private(set) var pictures = 0
    @ObservationIgnored private(set) var peaks: [Int: Peaks] = [:]
    @ObservationIgnored private(set) var box = SoundBox()

    /// How it would be if the mouse were let go now.
    private(set) var draft: Project?

    let live = Live()
    @ObservationIgnored let transport: Transport
    let recorder: Recorder
    /// Where the project lies now. Set by the keeper.
    @ObservationIgnored var folder: () -> URL = { FileManager.default.temporaryDirectory }
    /// The files that were brought in since the app was started, in any window. An export must not replace them.
    private(set) static var origins: [URL] = [], originIDs = Set<FileID>()
    private static func remember(_ u: URL) async { origins.append(u); if let id = await Recorder.apart({ FileID(u) }) { originIDs.insert(id) } }
    /// Opens a project in a window of its own. Set by the app.
    @ObservationIgnored var openAnother: (URL) -> Void = { _ in }
    @ObservationIgnored var onChange: () -> Void = {}
    @ObservationIgnored var onRecorded: () -> Void = {}
    @ObservationIgnored var onTick: () -> Void = {}
    @ObservationIgnored var onStart: () -> Void = {}
    /// Shows this place. Set by the canvas.
    @ObservationIgnored var reveal: (Int) -> Void = { _ in }

    init(_ project: Project, showsStart: Bool = false, output: any SoundOutput, input: any SoundInput, recording: Recorder.Limits = .init()) {
        self.project = project
        self.showsStart = showsStart
        trackID = project.tracks.first?.id
        transport = Transport(output)
        recorder = Recorder(input, limits: recording, away: { Recorder.awayNow() })
        recorder.onEnd = { [weak self] take, _ in self?.recorded(take) }
        recorder.onRescued = { [weak self] in self?.openAnother($0) }
        recorder.onLate = { [weak self] u, f in
            guard let self, u.deletingLastPathComponent().path == Store.sounds(folder()).path, !project.sounds.contains(where: { $0.file == f.file }), !found.contains(where: { $0.id == f.id }) else { return }
            found.append(f)
        }
    }

    // MARK: What is seen

    var shown: Project { draft ?? project }
    var rate: Int { project.rate }
    var track: Track? { shown.track(trackID) }
    var isRecording: Bool { recorder.phase != .off }
    var isPlaying: Bool { live.isPlaying }
    var one: Clip? { picked.count == 1 ? shown.clip(picked.first) : nil }
    /// The heard place while playing, else the play position.
    var now: Int { live.isPlaying ? live.time : cursor }
    func text(_ t: Int) -> String { TimeText.full(t, rate) }
    func say(_ s: String) {
        said = s
        guard !s.isEmpty else { return }
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [.announcement: s, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }

    // MARK: Changing, undo

    private struct Step { let title: String; let project: Project; let picked: Set<Int>, track: Int? }
    private var undos: [Step] = []
    private var redos: [Step] = []
    @ObservationIgnored private var lastKey: String?
    var undoTitle: String? { undos.last?.title }
    var redoTitle: String? { redos.last?.title }
    static let steps = 200

    /// The only way the project changes. Changes with the same `key` one after another are one step for undo.
    /// `typed`: each one counts from how it was before the first, so that “2” on the way to “24” leaves no marks.
    /// What is not possible is refused as a whole; then the words say why.
    @discardableResult func attempt(_ title: String, key: String? = nil, typed: Bool = false, _ change: (inout Project) -> Void) -> String? {
        guard !isRecording else { say("Stop the recording first."); return "Stop the recording first." }
        guard busy == nil else { say("Please wait until “\(busy!.title)” is done."); return "Something else is being done." }
        let goesOn = key != nil && key == lastKey && !undos.isEmpty
        var new = goesOn && typed ? merged(undos.last!.project) : project
        change(&new)
        if let why = new.problem { say("Not changed: \(why)"); return why }
        guard new != project else { return nil }
        if !goesOn {
            undos.append(Step(title: title, project: project, picked: picked, track: trackID))
            if undos.count > Self.steps { undos.removeFirst() }
        }
        lastKey = key
        redos = []
        become(new)
        return nil
    }
    /// The next change is a new step for undo.
    func endStep() { lastKey = nil }
    /// Sounds stay in the project whatever is undone: their files are there, and nobody would find them again.
    private func merged(_ old: Project) -> Project {
        var p = old
        let known = Set(p.sounds.map(\.id))
        p.sounds += project.sounds.filter { !known.contains($0.id) }
        // And with them the rate in which they are
        if !p.sounds.isEmpty, p.rate != project.rate {
            func turn(_ x: Int) -> Int { Int((Double(x) / Double(p.rate) * Double(project.rate)).rounded(.down)) }
            for i in p.markers.indices { p.markers[i].at = turn(p.markers[i].at) }
            for t in p.tracks.indices { var last = -1; for i in p.tracks[t].line.indices { last = max(last + 1, turn(p.tracks[t].line[i].at)); p.tracks[t].line[i].at = last } }
            p.rate = project.rate
        }
        return p
    }
    /// A number for a new sound that nothing has had in any earlier step, because sounds are carried back into those.
    private var freshID: Int { undos.reduce(project.nextID) { max($0, $1.project.nextID) } }
    private func become(_ p: Project) {
        project = p
        draft = nil
        revision += 1
        let ids = Set(p.tracks.flatMap { $0.clips.map(\.id) })
        picked.formIntersection(ids)
        if p.track(trackID) == nil { trackID = p.tracks.first?.id }
        if let s = stretch, let t = s.track, p.track(t) == nil { stretch = nil }
        if let x = point, p.track(x.track)?.line.contains(where: { $0.at == x.at }) != true { point = nil }
        if quiet != nil { search() }
        onChange()
        follow()
    }
    func undo() { step(&undos, &redos, "Undone") }
    func redo() { step(&redos, &undos, "Done again") }
    private func step(_ from: inout [Step], _ to: inout [Step], _ word: String) {
        guard !isRecording, busy == nil, let s = from.last else { return }
        let p = merged(s.project)
        guard p.problem == nil else { say("This step cannot be taken back any more."); return }
        from.removeLast()
        to.append(Step(title: s.title, project: project, picked: picked, track: trackID))
        lastKey = nil
        picked = s.picked
        trackID = s.track
        become(p)
        say("\(word): \(s.title).")
    }
    /// Another version of the whole project, from its file.
    func replace(_ p: Project, found: [Store.Found]) {
        stop()
        undos = []; redos = []; lastKey = nil
        picked = []; stretch = nil; quiet = nil
        self.found = found
        box = SoundBox(); peaks = [:]; missing = [:]
        project = p
        become(p)
        openSounds()
    }
    func preview(_ change: (inout Project) -> Void) { guard !isRecording, busy == nil else { return }; var p = project; change(&p); draft = p }
    func drop() { draft = nil }

    // MARK: Choosing

    func begin(_ tracks: [String], voice: Bool = false) {
        showsStart = false
        guard !tracks.isEmpty else { return }
        attempt("New Project") { p in for t in tracks { let id = p.addTrack(t); if voice, let i = p.trackIndex(id) { p.tracks[i].effects.setUpForVoice() } } }
        undos = []
        trackID = project.tracks.first?.id
        tab = .track
    }
    func leaveStart() { showsStart = false }
    func pick(_ ids: Set<Int>, adds: Bool = false) {
        endStep()
        picked = adds ? picked.symmetricDifference(ids) : ids
        if let id = ids.first, let t = shown.track(ofClip: id) { trackID = t.id }
        if !picked.isEmpty { stretch = nil; tab = .clip }
        point = nil
    }
    func pick(track id: Int?) { if id != trackID { endStep(); trackID = id } }
    func pick(point at: Int?, on track: Int) { endStep(); point = at.map { (track, $0) }; trackID = track; if at != nil { picked = []; stretch = nil } }
    func pickAll() { picked = Set(project.tracks.flatMap { $0.clips.map(\.id) }); stretch = nil }
    func select(_ a: Int, _ b: Int, track: Int?) {
        let lo = max(0, min(a, b)), hi = min(max(a, b), Limits.longest(rate))
        endStep()
        point = nil
        stretch = hi > lo ? Stretch(from: lo, to: hi, track: track) : nil
        if stretch != nil { picked = [] }
        if let track { trackID = track }
        if quiet != nil { quiet = nil }
    }
    func unselect() { endStep(); picked = []; stretch = nil; point = nil; quiet = nil; draft = nil }
    /// Puts the play position somewhere. While playing, it goes on from there.
    func go(to t: Int) {
        let t = min(max(0, t), Limits.longest(rate))
        guard !isRecording else { return }
        cursor = t
        if live.isPlaying { start(from: t, stretch: nil) } else { live.time = t; onTick() }
    }
    func pickNext(_ d: Int) {
        guard let all = track?.clips, !all.isEmpty else { return }
        let i = all.firstIndex { picked.contains($0.id) }
        let n = i.map { ($0 + d + all.count) % all.count } ?? (all.firstIndex { $0.end > cursor } ?? 0)
        pick([all[n].id])
        go(to: all[n].start)
        reveal(all[n].start)
        say(words(all[n]))
    }
    func pickTrack(_ d: Int) {
        guard !project.tracks.isEmpty else { return }
        let i = min(max(0, (project.trackIndex(trackID) ?? 0) + d), project.tracks.count - 1)
        pick(track: project.tracks[i].id)
        say("“\(project.tracks[i].name)”, track \(i + 1) of \(project.tracks.count)")
    }
    /// A clip in words, for the eye and for VoiceOver.
    func words(_ c: Clip) -> String {
        "\(c.name), from \(TimeText.spoken(c.start, rate)), \(TimeText.spoken(c.length, rate)) long" + (c.loop > 0 ? ", repeats" : "") + (c.isOff ? ", another take, not heard" : "") + (missing[c.sound] != nil ? ", its sound is missing" : "")
    }

    /// The nearest place that catches: edges of clips, markers, the play position, beats. Nil when none is near.
    func catching(_ t: Int, within: Int, except: Set<Int> = [], cursor withCursor: Bool = true) -> Int? {
        guard snaps else { return nil }
        var best: Int?
        func look(_ x: Int) { if abs(x - t) <= within, best.map({ abs(x - t) < abs($0 - t) }) ?? true { best = x } }
        look(0)
        if withCursor { look(cursor) }
        for m in project.markers { look(m.at) }
        for k in project.tracks { for c in k.clips where !except.contains(c.id) { look(c.start); look(c.end) } }
        if best == nil, showsBeats { let b = beat; look(Int((Double(t) / b).rounded() * b)) }
        return best
    }
    /// Samples of one beat.
    var beat: Double { Double(rate) * 60 / project.beat.tempo }

    // MARK: Editing

    private var chosenTracks: Set<Int>? { stretch?.track.map { [$0] } }
    func split() {
        let t = now
        if let s = stretch {
            attempt("Split") { $0.split(at: s.from, tracks: s.track.map { [$0] }); $0.split(at: s.to, tracks: s.track.map { [$0] }) }
            return
        }
        // The chosen clips, else those of the track in use
        let ids = picked.filter { project.clip($0).map { $0.start < t && t < $0.end } ?? false }
        var new: [Int] = []
        attempt("Split") { new = $0.split(at: t, clips: ids.isEmpty ? nil : ids, tracks: ids.isEmpty ? (trackID.map { [$0] } ?? []) : nil) }
        if new.isEmpty { say("There is no clip at the play position on this track.") } else { picked = Set(new) }
    }
    func delete(closes: Bool = false) {
        if let x = point { attempt("Delete Point") { p in if let i = p.trackIndex(x.track) { p.tracks[i].line.removeAll { $0.at == x.at } } }; point = nil; return }
        if let s = stretch {
            attempt(closes ? "Delete and Close the Gap" : "Delete") { $0.cut(s.from, s.to, tracks: s.track.map { [$0] }, closes: closes) }
            if closes { cursor = s.from; if !live.isPlaying { live.time = cursor; onTick() } }
            stretch = nil
            return
        }
        let ids = picked
        guard !ids.isEmpty else { return }
        attempt(ids.count == 1 ? "Delete Clip" : "Delete Clips") { p in
            guard closes else { p.delete(clips: ids); return }
            p.deleteClosing(ids)
        }
    }
    var canDelete: Bool { stretch != nil || !picked.isEmpty || point != nil }
    func insertSilence() { let t = stretch?.from ?? cursor, n = stretch?.length ?? rate; attempt("Insert Silence") { $0.insertSilence(n, at: t) }; say("\(TimeText.spoken(n, rate)) of silence on all tracks.") }

    /// What was copied, and in which window: a clip needs the sounds of its project.
    private static var clipboard: (from: ObjectIdentifier, what: Copied, length: Int)?
    var canPaste: Bool { Self.clipboard != nil }
    @discardableResult func copy() -> Bool {
        if let s = stretch {
            var p = project
            p.split(at: s.from, tracks: chosenTracks); p.split(at: s.to, tracks: chosenTracks)
            let ids = Set(p.tracks.filter { s.track == nil || $0.id == s.track }.flatMap(\.clips).filter { $0.start >= s.from && $0.end <= s.to }.map(\.id))
            guard var c = p.copy(ids), let first = p.tracks.flatMap(\.clips).filter({ ids.contains($0.id) }).map(\.start).min() else { say("There is nothing in the selected time."); return false }
            for i in c.clips.indices { c.clips[i].clip.start += first - s.from }
            Self.clipboard = (ObjectIdentifier(self), c, s.length)
        } else {
            guard let c = project.copy(picked) else { return false }
            Self.clipboard = (ObjectIdentifier(self), c, c.clips.map(\.clip.end).max() ?? 0)
        }
        return true
    }
    func cut() { if copy() { delete() } }
    func paste() {
        guard let b = Self.clipboard else { return }
        guard b.from == ObjectIdentifier(self) else { say("Clips can only be pasted in their own project. Bring the sound file into this one instead."); return }
        let t = stretch?.from ?? cursor
        var new = Set<Int>()
        attempt("Paste") { p in let id = trackID ?? p.addTrack(); new = p.paste(b.what, at: t, track: id) }
        if !new.isEmpty { pick(new); cursor = t + b.length; if !live.isPlaying { live.time = cursor; onTick() } }
    }
    func duplicate() { let ids = picked; var new = Set<Int>(); attempt("Duplicate") { new = $0.duplicate(ids) }; if !new.isEmpty { pick(new) } }
    func move(by dt: Int, rows: Int = 0) { let ids = picked; attempt("Move", key: "nudge\(rows)") { $0.move(ids, by: dt, rows: rows) } }
    func trim(start: Bool) {
        let t = now
        guard let c = one ?? track?.clips.first(where: { !$0.isOff && $0.start < t && t < $0.end }), c.start < t, t < c.end else { say("Put the play position inside a clip first."); return }
        attempt(start ? "Trim Start" : "Trim End") { $0.trim(c.id, start: start, to: t) }
    }
    func fade(start: Bool) {
        let t = now
        guard let c = one ?? track?.clips.first(where: { !$0.isOff && $0.start < t && t < $0.end }), c.start < t, t < c.end else { say("Put the play position inside a clip first."); return }
        attempt(start ? "Fade In" : "Fade Out") { $0.change(clip: c.id) { if start { $0.inLength = t - c.start } else { $0.outLength = c.end - t } } }
    }
    @discardableResult func change(_ id: Int, _ title: String, typed: Bool = true, _ f: @escaping (inout Clip) -> Void) -> String? { attempt(title, key: "\(title) \(id)", typed: typed) { $0.change(clip: id, f) } }
    @discardableResult func change(track id: Int, _ title: String, _ f: (inout Track) -> Void) -> String? { attempt(title, key: "\(title) \(id)", typed: true) { p in if let i = p.trackIndex(id) { f(&p.tracks[i]) } } }
    @discardableResult func change(_ title: String, _ f: (inout Project) -> Void) -> String? { attempt(title, key: title, typed: true, f) }
    func useTake() { if let c = one, c.isOff { attempt("Use This Take") { $0.use(take: c.id) } } }
    func louder(_ db: Double) {
        if let s = stretch, let t = s.track ?? trackID { attempt("Volume of Selected Time", key: "louder") { $0.changeVolume(t, s.from, s.to, by: db) }; showsLines = true; return }
        let ids = picked
        attempt("Volume of Clip", key: "louder") { p in for id in ids { p.change(clip: id) { $0.gain = min(max($0.gain + db, Limits.gain.lowerBound), Limits.gain.upperBound) } } }
    }
    func addTrack() { var id = 0; attempt("Add Track") { p in id = p.addTrack(at: p.trackIndex(self.trackID).map { $0 + 1 }) }; if project.track(id) != nil { trackID = id; tab = .track } }
    func deleteTrack(_ id: Int) { attempt("Delete Track") { $0.tracks.removeAll { $0.id == id } } }
    func moveTrack(_ d: Int) {
        guard let i = project.trackIndex(trackID), project.tracks.indices.contains(i + d) else { return }
        attempt("Move Track") { $0.tracks.swapAt(i, i + d) }
    }
    func addMarker() {
        let t = now
        guard !project.markers.contains(where: { $0.at == t }) else { say("There is a marker already."); return }
        attempt("Add Marker") { p in p.markers.append(Marker(id: p.nextID, at: t, name: "Marker \(p.markers.count + 1)")); p.markers.sort { $0.at < $1.at } }
    }
    func goToMarker(_ d: Int) {
        let all = [0] + project.markers.map(\.at) + [project.length], t = now
        if let x = d > 0 ? all.first(where: { $0 > t }) : all.last(where: { $0 < t }) { go(to: x); reveal(x); if let m = project.markers.first(where: { $0.at == x }) { say(m.name) } }
    }

    // MARK: Playing

    func playOrStop() {
        if isRecording { stopRecording(); return }
        if live.isPlaying { let t = live.time; stop(); cursor = min(t, Limits.longest(rate)); live.time = cursor; onTick(); return }
        start(from: cursor, stretch: stretch)
    }
    /// What plays now: from where, and which selected time.
    @ObservationIgnored private var playing: (from: Int, stretch: Stretch?, limiter: Master)?
    private func plan(_ from: Int, _ s: Stretch?) -> Transport.Plan {
        var p = Transport.Plan(project: project, sources: box.sources, from: from)
        let end = s?.to ?? project.heardLength, first = s?.from ?? 0
        p.end = end
        if repeats, end - first >= rate / 10 { p.loops = first..<end }
        p.isBefore = isBefore
        p.sounds = soundChanges
        return p
    }
    /// Counts the times when sounds could be read that could not be read before.
    @ObservationIgnored private var soundChanges = 0
    private func start(from t: Int, stretch s: Stretch?) {
        let end = s?.to ?? project.heardLength
        guard end > 0 else { live.isPlaying = false; say("There is nothing to hear yet. Record something, or bring in a sound file."); return }
        var from = s?.from ?? t
        if from >= end { from = 0 }
        onStart()
        do { try transport.play(plan(from, s)) } catch { live.isPlaying = false; say("Nothing can be played. \(reason(error))"); return }
        playing = (from, s, project.master)
        live.isPlaying = true
        live.time = from
        tick()
    }
    func stop() {
        guard live.isPlaying else { return }
        transport.stop()
        quietMeters()
    }
    private func quietMeters() { live.isPlaying = false; live.tracks = [:]; live.left = 0; live.right = 0; playing = nil; onTick() }
    /// The project changed: what plays follows.
    private func follow() {
        guard live.isPlaying, !isRecording, let p = playing else { return }
        // The limiter looks ahead for the whole mix, so another one begins anew
        if p.limiter.limits != project.master.limits || p.limiter.ceiling != project.master.ceiling { start(from: live.time, stretch: p.stretch.flatMap { live.time < $0.to ? $0 : nil }); return }
        transport.change(plan(p.from, p.stretch))
    }
    @ObservationIgnored private var ticking: Task<Void, Never>?
    private func tick() {
        guard ticking == nil else { return }
        ticking = Task { [weak self] in
            var gaps = 0
            while let self, live.isPlaying {
                let h = transport.heard()
                live.time = isRecording ? h.time : max(0, h.time)
                live.tracks = h.tracks; live.left = h.left; live.right = h.right
                live.shortTerm = h.shortTerm; live.integrated = h.integrated; live.truePeak = h.truePeak
                if h.gaps > gaps + 3 { gaps = h.gaps; say("The disk or the Mac is too slow at the moment; the sound stops now and then. An export is not affected.") }
                if h.isBroken { say("A sound could not be read from the disk. It is silent.") }
                if !h.isPlaying, !isRecording {
                    // At the end back to where it began
                    let from = playing?.from ?? cursor
                    transport.stop()
                    quietMeters()
                    cursor = playing?.from ?? from
                    live.time = cursor
                }
                onTick()
                try? await Task.sleep(for: .milliseconds(33))
            }
            self?.ticking = nil
        }
    }
    func lostOutput(_ why: String) { if live.isPlaying, !isRecording { stop() }; say("There is nothing to play the sound on. \(why)") }

    // MARK: Recording

    @ObservationIgnored private var awake: (any NSObjectProtocol)?
    func record() {
        if isRecording { stopRecording(); return }
        guard busy == nil, !isTaking else { say("Please wait a moment."); return }
        stop()
        quiet = nil
        showsStart = false
        if project.tracks.isEmpty { addTrack() }
        guard let t = project.track(trackID) ?? project.tracks.first else { return }
        trackID = t.id
        onStart()
        let from = stretch?.from ?? cursor, bar = Int(beat * Double(project.beat.beats)), before = countIn * bar
        var p = Transport.Plan(project: project, sources: box.sources, from: from - before)
        p.clicksUntil = before > 0 ? from : nil
        p.silent = t.id
        p.isBefore = isBefore
        stretch = nil
        cursor = from
        awake = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .userInitiated], reason: "Recording")
        let into = Store.sounds(folder()), choice = choice, shift = Int(shift / 1000 * Double(rate))
        say(before > 0 ? "Recording begins after the count-in." : "Recording. The space bar stops.")
        Task {
            await recorder.record(into: into, rate: rate, choice: choice, track: t.id, name: t.name, from: from, shift: shift, transport: transport) { [self] in
                live.isPlaying = true
                live.time = p.from
                tick()
                try transport.play(p)
            }
        }
    }
    /// A finished recording is on its way into the project.
    private(set) var isTaking = false
    func stopRecording(_ why: Recorder.End = .user) { recorder.stop(why) }
    private func recorded(_ take: Recorder.Take?) {
        let stood = live.isPlaying && transport.heard().gaps > 0 ? " The other tracks stood still for a moment meanwhile. Listen whether the recording is in time with them." : ""
        transport.stop()
        quietMeters()
        live.time = cursor
        onTick()
        if let awake { ProcessInfo.processInfo.endActivity(awake) }
        awake = nil
        let words = recorder.message
        guard let take else { say(words ?? "Nothing was recorded."); return }
        isTaking = true
        Task {
            defer { isTaking = false }
            // Nothing else may hold up its way into the project
            while busy != nil { try? await Task.sleep(for: .milliseconds(20)) }
            var sound = take.sound, pictures = take.peaks, second: Importer.Result?
            let folder = Store.sounds(folder()), rate = rate
            if let n = take.span, ClockRepair.isNeeded(take, rate: rate) {
                let r = await work("Bringing the recording in time") { _ in try ClockRepair.run(folder.appendingPathComponent(take.sound.file), to: n, into: folder) }
                if case .success(let x) = r { second = x }
            }
            while busy != nil { try? await Task.sleep(for: .milliseconds(20)) }
            sound.id = freshID
            var used = sound
            if var s = second?.sound { s.id = sound.id + 1; s.name = sound.name + " (in time)"; s.isRecording = true; peaks[sound.id] = pictures; used = s; pictures = second!.peaks }
            let both = Set([sound.id, used.id]), box = box, project = self.folder(), first = sound, last = used
            await Recorder.apart { if both.count > 1 { box.open(first, in: project, rate: rate) }; _ = box.open(last, in: project, rate: rate) }
            peaks[used.id] = pictures
            self.pictures += 1
            let a = max(take.from, take.start), n = used.length - (a - take.start)
            var id: Int?
            let why = attempt("Record") { p in
                p.sounds.append(sound)
                if used.id != sound.id { p.sounds.append(used) }
                guard n > 0 else { return }
                p.makeRoom(a, a + n, on: take.track)
                let c = Clip(id: p.nextID, sound: used.id, name: used.name, start: a, offset: a - take.start, length: n)
                guard let i = p.trackIndex(take.track) else { return }
                p.tracks[i].clips.append(c)
                p.tracks[i].clips.sort { ($0.start, $0.id) < ($1.start, $1.id) }
                id = c.id
            }
            onRecorded()
            if let why { say("The recording could not be put on its track: \(why) It is kept in the project’s folder."); found.append(.init(file: sound.file, length: sound.length, channels: sound.channels, place: Place(start: take.start, from: take.from, track: take.sound.name))) } else if let id { pick([id]); cursor = a; live.time = a; onTick(); say((words ?? "Recorded \(TimeText.spoken(n, rate)).") + stood) } else { say(words ?? "Stopped before the count-in was over. What was heard until then is in the list of sounds.") }
        }
    }

    // MARK: Long work

    /// Does something on a thread of its own, and shows it. Only one at a time.
    func work<T: Sendable>(_ title: String, _ body: @escaping @Sendable (Flag) throws -> T) async -> Result<T, any Error> {
        guard busy == nil else { return .failure(Trouble(.stopped, "Something else is being done.")) }
        let b = Busy(title), flag = b.flag
        busy = b
        let show = Task { while !Task.isCancelled { b.part = flag.part; try? await Task.sleep(for: .milliseconds(80)) } }
        let r = await Recorder.apart { Result { try body(flag) } }
        show.cancel()
        busy = nil
        return r
    }

    /// Brings files in: the first on the track in use when it is free there, each other one on a track of its own.
    func bring(_ urls: [URL], at place: Int? = nil, on target: Int? = nil) async {
        guard !isRecording, !isTaking, busy == nil else { say("Please wait a moment."); return }
        showsStart = false
        let into = Store.sounds(folder()), rate = rate, start = place ?? stretch?.from ?? cursor
        var bad: [String] = [], new = Set<Int>(), last = target ?? trackID
        for (k, u) in urls.enumerated() {
            let r = await work(urls.count > 1 ? "Reading “\(u.lastPathComponent)” (\(k + 1) of \(urls.count))" : "Reading “\(u.lastPathComponent)”") { f in try Importer.run(u, rate: rate, into: into, progress: f.step) }
            switch r {
            case .failure(let e):
                if (e as? Trouble)?.kind == .stopped { say("Stopped."); return pick(new) }
                bad.append(reason(e))
            case .success(let x):
                var s = x.sound
                s.id = freshID
                let box = box, project = folder(), sound = s
                await Recorder.apart { _ = box.open(sound, in: project, rate: rate) }
                await Self.remember(u)
                peaks[s.id] = x.peaks
                var id: Int?
                let why = attempt("Bring In “\(s.name)”") { p in
                    p.sounds.append(s)
                    let free = p.track(last).map { t in k == 0 && !t.clips.contains { !$0.isOff && $0.end > start && $0.start < start + s.length } } ?? false
                    let t = free ? last! : p.addTrack(s.name, at: p.trackIndex(last).map { $0 + 1 })
                    last = t
                    id = p.place(s, on: t, at: start)
                }
                if let why {
                    bad.append("“\(s.name)” was not brought in: \(why)")
                    await Recorder.apart { Store.removeSound(into.appendingPathComponent(sound.file)) }
                } else if let id { new.insert(id) }
            }
        }
        pictures += 1
        if !new.isEmpty { pick(new) }
        say(bad.isEmpty ? (new.count == 1 ? "The sound is on its track. Your file stays as it is." : "\(new.count) sounds, each on a track.") : bad.joined(separator: " "))
    }

    /// Opens all sounds of the project and their pictures, away from the window.
    func openSounds() {
        let p = project, folder = folder(), box = box
        Task {
            let gone = await Recorder.apart { () -> [Int: String] in
                var gone: [Int: String] = [:]
                for s in p.sounds { if let why = box.open(s, in: folder, rate: p.rate) { gone[s.id] = why } }
                return gone
            }
            guard box === self.box else { return }
            missing = gone
            soundChanges += 1
            if !gone.isEmpty { tab = .project; say(gone.count == 1 ? "One sound is missing. Its clips are marked and silent; nothing else is lost." : "\(gone.count) sounds are missing. Their clips are marked and silent; nothing else is lost.") }
            follow()
            for s in p.sounds where gone[s.id] == nil && peaks[s.id] == nil {
                let made = await Recorder.apart { try? Peaks.of(Store.sounds(folder).appendingPathComponent(s.file)) }
                guard box === self.box else { return }
                if let made { peaks[s.id] = made }
                pictures += 1
            }
        }
    }
    /// The project lies somewhere else now.
    func moved() { box = SoundBox(); openSounds() }
    /// A file for a sound that is missing.
    func find(_ id: Int, _ url: URL) async {
        guard let old = project.sound(id) else { return }
        let into = Store.sounds(folder()), rate = rate
        switch await work("Reading “\(url.lastPathComponent)”", { f in try Importer.run(url, rate: rate, into: into, progress: f.step) }) {
        case .failure(let e): say(reason(e))
        case .success(let x):
            var s = x.sound
            s.id = id; s.name = old.name; s.isRecording = old.isRecording
            await Self.remember(url)
            if let why = attempt("Replace Sound", { p in if let i = p.sounds.firstIndex(where: { $0.id == id }) { p.sounds[i] = s } }) { say("This file does not fit: \(why)"); return }
            let box = box, project = folder(), sound = s
            missing[id] = await Recorder.apart { box.open(sound, in: project, rate: rate) }
            peaks[id] = x.peaks
            pictures += 1
            soundChanges += 1
            // An older step would look for the old file
            undos = []; redos = []
            follow()
            say("The sound is there again.")
        }
    }
    /// Puts a recording that was left behind by a crash on a track of its own.
    func take(_ f: Store.Found) async {
        let s = Sound(id: freshID, file: f.file, name: String((f.place?.track ?? "Recording").prefix(200)) + " (found)", channels: f.channels, length: f.length, isRecording: true)
        let start = f.place?.start ?? 0, from = max(0, max(f.place?.from ?? 0, start)), skip = min(max(0, from - start), f.length - 1)
        let box = box, folder = folder(), rate = rate
        guard await Recorder.apart({ box.open(s, in: folder, rate: rate) }) == nil else { say("The recording cannot be read."); return }
        guard found.contains(where: { $0.id == f.id }), !project.sounds.contains(where: { $0.id == s.id }) else { say("Please try again."); return }
        var id: Int?
        let why = attempt("Bring Back Recording") { p in
            p.sounds.append(s)
            let t = p.addTrack(s.name)
            id = p.place(s, on: t, at: from)
            if let id, skip > 0 { p.change(clip: id) { $0.offset = skip; $0.length -= skip } }
        }
        guard why == nil, let id else { say("The recording could not be put on a track: \(why ?? "") It is still offered here."); return }
        found.removeAll { $0.id == f.id }
        pick([id])
        openSounds()
        onRecorded()
        say("The recording is back, on a track of its own.")
    }
    /// Puts a sound of the project on the track in use.
    func use(_ s: Sound) {
        let t = stretch?.from ?? cursor
        var id: Int?
        let why = attempt("Use Sound") { p in id = p.place(s, on: self.trackID ?? p.addTrack(), at: t) }
        if why == nil, let id { pick([id]) }
    }
    func setFound(_ f: [Store.Found]) { found = f }
    func forget(_ f: Store.Found) { found.removeAll { $0.id == f.id } }
    func putBack(_ f: [Store.Found]) { found = f }

    /// Sounds that nothing uses.
    var unused: [Sound] { let used = Set(project.tracks.flatMap { $0.clips.map(\.sound) }); return project.sounds.filter { !used.contains($0.id) } }
    /// Takes them out of the project. Gives back what belongs to the Trash once the project is saved.
    func takeOutUnused() -> [Sound] {
        let gone = unused, ids = Set(gone.map(\.id))
        guard !gone.isEmpty, attempt("Clean Up", { $0.sounds.removeAll { ids.contains($0.id) } }) == nil else { return [] }
        undos = []; redos = []
        for id in ids { missing[id] = nil; peaks[id] = nil }
        return gone
    }

    // MARK: Cleaning, loudness

    func learnNoise() async {
        guard let s = stretch, let t = s.track ?? trackID, s.length >= rate / 5 else { say("First select a piece of this track where only the noise is heard, at least 0.2 s. Drag over its picture."); return }
        let p = project, src = box.sources
        switch await work("Listening to the noise", { _ in Listen.noise(p, track: t, from: s.from, to: s.to, src) }) {
        case .success(.some(let profile)): change(track: t, "Learn Noise") { $0.effects.noise.profile = profile; $0.effects.noise.isOn = true }; endStep(); say("The noise is learnt and is turned down on the whole track.")
        default: say("There is no noise in this piece. Choose one with sound in it.")
        }
    }
    func measure() async {
        let p = project, src = box.sources, n = p.heardLength, r = revision
        guard n > 0 else { return }
        if case .success(.some(let m)) = await work("Measuring the loudness", { f in Listen.measure(p, src, to: n, progress: f.step).map { Measured(loudness: $0.meter.integrated, truePeak: $0.meter.truePeakDB, revision: r) } }) { measured = m }
    }

    @ObservationIgnored private var searching: Flag?
    func openQuiet() { stop(); picked = []; stretch = nil; quiet = Quiet(); search() }
    func closeQuiet() { searching?.stop(); quiet = nil }
    func setQuiet(_ s: Silence.Settings) { guard quiet != nil, quiet!.settings != s else { return }; quiet!.settings = s; search() }
    private func search() {
        guard let q = quiet else { return }
        searching?.stop()
        let f = Flag(), p = project, pics = peaks
        searching = f
        quiet!.isReady = false
        Task {
            // Not for every step of a slider
            try? await Task.sleep(for: .milliseconds(60))
            guard !f.isStopped, let all = await Recorder.apart({ Silence.find(p, pics, q.settings, stop: { f.isStopped }) }), searching === f, quiet != nil else { return }
            quiet!.found = all
            quiet!.isReady = true
        }
    }
    func removeQuiet() {
        guard let q = quiet, q.isReady, !q.found.isEmpty else { return }
        quiet = nil
        attempt("Remove Silences") { $0.cut(q.found, closes: true) }
        say("\(q.found.count) silences removed: \(TimeText.spoken(q.saved, rate)) shorter.")
    }
}
