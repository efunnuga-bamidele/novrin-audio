#if DEBUG
import AppKit
import AudioCore
import AVFoundation

/// `NOVRIN_SELFTEST=<empty folder>` drives the app with invented sound through its own canvas, keys, menu, fields and buttons.
/// Nothing is shown or heard, the microphone is an invented one, and the user's files are not touched. Exit code 0 when everything was right.
@MainActor enum SelfTest {
    private static var bad = 0, checks = 0

    static func run(_ app: AppDelegate, _ folder: URL) {
        // The user's Trash stays out of it
        let bin = folder.appendingPathComponent("bin")
        try? FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        Bin.put = { (try? FileManager.default.moveItem(at: $0, to: bin.appendingPathComponent($0.lastPathComponent))) != nil }
        if ProcessInfo.processInfo.environment["NOVRIN_CRASH"] != nil { Task { await crash(app, folder) }; return }
        Task { try? await Task.sleep(for: .seconds(55)); say("done within a minute", false); exit(1) }
        Task {
            await all(app, folder, bin)
            print(bad == 0 ? "ok   all \(checks) checks" : "BAD  \(bad) of \(checks) wrong")
            exit(bad == 0 ? 0 : 1)
        }
    }
    private static func say(_ what: String, _ ok: Bool) { checks += 1; if !ok { bad += 1 }; print(ok ? "ok  " : "BAD ", what); fflush(stdout) }
    private static func expect(_ what: String, within seconds: Double = 5, _ check: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !check(), Date() < end { try? await Task.sleep(for: .milliseconds(15)) }
        say(what, check())
    }
    private static func rest(_ s: Double = 0.08) async { try? await Task.sleep(for: .seconds(s)) }

    /// A second copy of the app: makes a marker, records, and dies in the middle of it.
    private static func crash(_ app: AppDelegate, _ folder: URL) async {
        await app.start(folder, shows: false)
        let m = app.documents[0].model
        m.begin(["Voice"])
        m.go(to: 96_000)
        m.addMarker()
        m.record()
        while m.recorder.frames < 144_000 { try? await Task.sleep(for: .milliseconds(20)) }
        try? Data("\(m.recorder.frames)".utf8).write(to: folder.appendingPathComponent("frames"))
        kill(getpid(), SIGKILL)
    }
    private static func press(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = [], in w: NSWindow) async {
        if flags.contains(.command) {
            // As the keyboard makes it: only then macOS compares it with the menu as usual
            let k = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)!
            k.flags = flags.contains(.shift) ? [.maskCommand, .maskShift] : .maskCommand
            let e = NSEvent(cgEvent: k)!
            if !w.performKeyEquivalent(with: e) { _ = NSApp.mainMenu?.performKeyEquivalent(with: e) }
            return await rest()
        }
        let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!
        NSApp.sendEvent(e)
        await rest()
    }
    /// Everything that VoiceOver finds in the window. Its buttons are pressed like VoiceOver does it.
    private static func elements(_ root: Any, _ depth: Int = 0) -> [NSObject] {
        guard depth < 60, let o = root as? NSObject else { return [] }
        return [o] + ((o.ask("accessibilityChildren") as? [Any]) ?? []).flatMap { elements($0, depth + 1) }
    }
    /// The ground of a sheet knows its contents itself, that of a window through its views.
    private static func all(in w: NSWindow) -> [NSObject] { (w.contentView?.subviews ?? []).flatMap { elements($0) } + (w.sheetParent != nil ? w.contentView.map { elements($0) } ?? [] : []) }
    private static func find(_ label: String, in w: NSWindow) -> NSObject? { all(in: w).first { $0.ask("accessibilityLabel") as? String == label } }
    private static func push(_ label: String, in w: NSWindow) async {
        var b = find(label, in: w)
        for _ in 0..<20 where b == nil { await rest(0.05); b = find(label, in: w) }
        guard let b else {
            print("     ", all(in: w).compactMap { $0.ask("accessibilityLabel") as? String }.filter { !$0.isEmpty }.prefix(90))
            return say("there is a button “\(label)”", false)
        }
        _ = b.perform(NSSelectorFromString("accessibilityPerformPress"))
        await rest(0.12)
    }
    private static func load(_ u: URL) -> [Float]? {
        guard let f = try? AVAudioFile(forReading: u), f.length > 0, let b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length)), (try? f.read(into: b)) != nil else { return nil }
        return Array(UnsafeBufferPointer(start: b.floatChannelData![0], count: Int(b.frameLength)))
    }

    private static func all(_ app: AppDelegate, _ folder: URL, _ bin: URL) async {
        // The crash runs beside the other checks
        let crashFolder = folder.appendingPathComponent("crash"), child = Process()
        child.executableURL = Bundle.main.executableURL
        child.environment = ProcessInfo.processInfo.environment.merging(["NOVRIN_SELFTEST": crashFolder.path, "NOVRIN_CRASH": "1"]) { $1 }
        try? child.run()

        // SwiftUI makes its list of buttons only when something like VoiceOver asks
        _ = NSApp.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: true as NSNumber, with: "AXEnhancedUserInterface")
        let output = Hush(), mouth = Pretend()
        app.makeOutput = { output }
        app.makeInput = { mouth }
        app.staysOpen = true
        await app.start(folder.appendingPathComponent("data"), shows: false)
        guard let d = app.documents.first else { return say("the app starts", false) }
        let m = d.model, w = d.window, r = 48_000
        w.setFrameAutosaveName("")
        w.setContentSize(NSSize(width: 1360, height: 850))
        w.alphaValue = 0
        // The real mouse passes over it while somebody works on this Mac
        w.ignoresMouseEvents = true
        w.orderFrontRegardless()
        w.makeKey()
        d.keeper.pause = 0.3
        await rest(0.4)

        // Start
        say("the app begins with its start page and asks for no microphone", m.showsStart && mouth.asked == 0)
        await push("One voice. A track with the usual cleaning for speech", in: w)
        await expect("one voice: a track, cleaned for speech") { !m.showsStart && m.project.tracks.map(\.name) == ["Voice"] && m.project.tracks[0].effects.isAnyOn && d.holder.canvas?.window != nil }
        guard let c = d.holder.canvas else { return }
        d.ready()
        await rest(0.2)
        /// Through the canvas' own mouse handling: macOS ignores made-up events in a window that is not in front
        func mouse(_ kind: NSEvent.EventType, _ p: CGPoint, _ flags: NSEvent.ModifierFlags = []) {
            let e = NSEvent.mouseEvent(with: kind, location: c.convert(p, to: nil), modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            switch kind { case .leftMouseDown: c.mouseDown(with: e); case .leftMouseUp: c.mouseUp(with: e); default: c.mouseDragged(with: e) }
        }
        func click(_ p: CGPoint, _ flags: NSEvent.ModifierFlags = []) async { mouse(.leftMouseDown, p, flags); mouse(.leftMouseUp, p, flags); await rest() }
        func pull(_ a: CGPoint, _ b: CGPoint, _ flags: NSEvent.ModifierFlags = []) async { mouse(.leftMouseDown, a, flags); for i in 1...6 { mouse(.leftMouseDragged, CGPoint(x: a.x + (b.x - a.x) * Double(i) / 6, y: a.y + (b.y - a.y) * Double(i) / 6), flags); await rest(0.01) }; mouse(.leftMouseUp, b, flags); await rest() }
        func key(_ s: String, _ flags: NSEvent.ModifierFlags = []) async { await press(["r": 15, " ": 49, "s": 1, "m": 46, "v": 9, "b": 11, "[": 33, "]": 30, "l": 37, "\t": 48, "\u{7F}": 51, "\u{1B}": 53, "t": 17][s] ?? 0, s, flags, in: w) }
        func fields(_ v: NSView) -> [NSTextField] { ((v as? NSTextField).map { [$0] } ?? []) + v.subviews.flatMap(fields) }
        func write(_ s: String, into label: String) async {
            d.holder.focus()
            await rest()
            guard let v = w.contentView, let f = fields(v).first(where: { $0.accessibilityLabel() == label }) else { print("     ", fields(w.contentView!).map { $0.accessibilityLabel() ?? "" }); return say("there is a field “\(label)”", false) }
            w.makeFirstResponder(f)
            f.currentEditor()?.selectAll(nil)
            await rest()
            (w.firstResponder as? NSTextView)?.insertText(s, replacementRange: NSRange(location: NSNotFound, length: 0))
            await rest()
        }
        /// Middle of the bar and of the picture of a clip
        func bar(_ x: Clip) -> CGPoint { let i = m.project.trackIndex(m.project.track(ofClip: x.id)!.id)!, q = c.rect(x, row: i); return CGPoint(x: q.midX, y: q.minY + 8) }
        func wave(_ x: Clip, _ part: Double) -> CGPoint { let i = m.project.trackIndex(m.project.track(ofClip: x.id)!.id)!, q = c.rect(x, row: i); return CGPoint(x: q.minX + q.width * part, y: q.midY + 10) }

        // Recording
        d.holder.focus()
        await key("r")
        await expect("R asks for the microphone, then records") { mouth.asked == 1 && m.recorder.phase == .on && m.recorder.frames > r / 2 }
        say("the level is seen", m.recorder.level > 0.001 || m.recorder.picture.range(0, r / 2) != nil)
        let running = Store.sounds(d.keeper.url)
        say("the recording is on the disk while it runs", ((try? FileManager.default.contentsOfDirectory(atPath: running.path)) ?? []).contains { $0.hasPrefix("rec-") && $0.hasSuffix(".caf") })
        await expect("three seconds go by") { m.recorder.frames > 3 * r }
        await key(" ")
        await expect("the space bar stops: microphone off, a clip on the track") { !mouth.isOpen && !m.isRecording && !m.isTaking && m.project.tracks[0].clips.count == 1 && m.picked.count == 1 }
        guard let take = m.one else { return }
        await expect("it is saved") { !d.keeper.hasUnsaved && (try? Store.load(d.keeper.url).project) == m.project }

        // Playing
        d.ready()
        await key(" ")
        say("the space bar plays", m.live.isPlaying)
        await expect("and it is heard") { output.loudest > 0.02 && m.live.time > r / 4 && m.live.left > 0 }
        await push("Cleaning: Before", in: w)
        say("Before: heard without the cleaning, and it plays on", m.isBefore && m.live.isPlaying)
        await push("Cleaning: After", in: w)
        await key(" ")
        say("the space bar stops at this place", !m.live.isPlaying && m.cursor > 0 && !m.isBefore)

        // Bringing in files
        let made = folder.appendingPathComponent("My song.wav"), song = Demo.music(6)
        try? Demo.write(song, to: made)
        let bytes = try? Data(contentsOf: made)
        d.askFiles = { _ in [made] }
        m.go(to: 0); m.unselect()
        await press(34, "i", .command, in: w)
        await expect("⌘I brings a file in, onto a track of its own") { m.busy == nil && m.project.tracks.count == 2 && m.project.tracks[1].clips.first?.length == 6 * r }
        say("my file is as it was", (try? Data(contentsOf: made)) == bytes)
        d.ready()
        await rest(0.15)
        guard let music = m.project.tracks.last?.clips.first else { return }

        // Mouse: move, trim, select
        await pull(bar(music), CGPoint(x: bar(music).x + 60, y: bar(music).y), .control)
        let moved = m.project.clip(music.id)!
        say("a pulled clip moves", moved.start > r / 2 && moved.length == music.length)
        await press(6, "z", .command, in: w)
        say("⌘Z puts it back", m.project.clip(music.id) == music)
        await press(6, "z", [.command, .shift], in: w)
        say("⇧⌘Z moves it again", m.project.clip(music.id) == moved)
        await pull(bar(moved), CGPoint(x: bar(moved).x - 57, y: bar(moved).y))
        say("near another edge it catches exactly", m.project.clip(music.id)?.start == 0)
        let end = c.rect(m.project.clip(music.id)!, row: 1)
        await pull(CGPoint(x: end.maxX - 2, y: end.midY + 12), CGPoint(x: end.maxX - 90, y: end.midY + 12), .control)
        let short = m.project.clip(music.id)!
        say("a pulled edge trims, the sound stays whole", short.length < music.length && m.project.sound(music.sound)?.length == 6 * r)
        m.unselect()
        await pull(wave(short, 0.25), wave(short, 0.5), .control)
        say("pulling over the picture selects time on this track", m.stretch?.track == m.project.tracks[1].id && abs((m.stretch?.length ?? 0) - short.length / 4) < r / 20)
        await key("\u{7F}")
        say("Delete takes it out, the rest stays where it is", m.project.tracks[1].clips.count == 2 && m.project.tracks[1].clips[1].end == short.end)

        // Keys: split, marker, choose
        m.unselect()
        await click(CGPoint(x: c.x(r / 2), y: 10), .control)
        m.pick(track: m.project.tracks[0].id)
        d.holder.focus()
        await key("s")
        say("S splits the clip on the track in use", m.project.tracks[0].clips.count == 2)
        await key("m")
        say("M adds a marker", m.project.markers.count == 1)
        await press(48, "\t", in: w)
        say("Tab goes to a clip", m.picked.count == 1 && m.project.tracks[0].clips.contains { m.picked == [$0.id] })
        m.pick([m.project.tracks[0].clips[0].id])
        await push("Duplicate", in: w)
        say("a button duplicates the clip", m.project.tracks[0].clips.count == 3)
        await key("v")
        say("V shows the volume lines", m.showsLines)
        await key("v")

        // Fields
        m.pick([m.project.tracks[0].clips[0].id])
        await rest(0.2)
        await write("0.25", into: "Fade in")
        say("a typed fade is in use at once", m.one?.fadeIn == r / 4)
        await press(36, "\r", in: w)
        await write("-3,5", into: "Volume")
        say("and a typed volume, with a comma", m.one?.gain == -3.5)
        await key("s")
        say("letters in a field are no commands", m.project.tracks[0].clips.count == 3)
        d.holder.focus()

        // What VoiceOver finds
        let names = all(in: w).compactMap { $0.ask("accessibilityLabel") as? String }
        say("VoiceOver finds tracks, clips and markers by name", names.contains { $0.hasPrefix("Voice: ") } && names.contains { $0.hasPrefix("Marker Marker 1") } && names.contains("Mute Voice"))
        let nameless = all(in: w).filter { ($0.ask("accessibilityRole") as? String) == "AXButton" && (($0.ask("accessibilityLabel") as? String) ?? "").isEmpty && (($0.ask("accessibilityTitle") as? String) ?? "").isEmpty }
        say("no button is without a name", nameless.isEmpty)

        // Cleaning
        await push("Show: Track", in: w)
        m.select(0, r / 2, track: m.project.tracks[0].id)
        await rest(0.2)
        m.change(track: m.project.tracks[0].id, "Noise") { $0.effects.noise.isOn = true }
        await rest(0.2)
        await push("Learn from Selected Time", in: w)
        await expect("noise is learnt from the selected time") { m.busy == nil && m.project.tracks[0].effects.noise.isOn && !m.project.tracks[0].effects.noise.profile.isEmpty }
        m.unselect()
        await push("Show: Clip", in: w)
        await push("Remove Long Silences…", in: w)
        await expect("silences are shown before anything goes") { m.quiet?.isReady == true }
        await push("Cancel", in: w)
        say("and nothing has changed", m.quiet == nil && m.project.problem == nil)

        // Saving
        let place = folder.appendingPathComponent("Talk.naudio")
        d.askPlace = { _ in place }
        let home = d.keeper.url
        await press(1, "s", .command, in: w)
        await expect("⌘S asks for a place and saves the project with its sounds there") { !d.keeper.isHome && d.keeper.name == "Talk" && (try? Store.load(place).project) == m.project }
        say("nothing is left in the app’s own folder", !FileManager.default.fileExists(atPath: home.path))
        await expect("its sounds are open there") { m.project.sounds.allSatisfy { m.box.has($0.id) } }

        // Export: the same as what is heard
        let out = folder.appendingPathComponent("Out.wav")
        d.askPlace = { _ in out }
        await press(14, "e", .command, in: w)
        await expect("⌘E opens the export") { w.attachedSheet != nil }
        if let sheet = w.attachedSheet { await push("Export…", in: sheet) }
        await expect("a file is written", within: 10) { m.busy == nil && m.said.hasPrefix("Exported") }
        if !m.said.hasPrefix("Exported") { print("     ", m.said) }
        let heard = Mixer(m.project, m.box.sources, at: 0), n = m.project.heardLength
        var l = [Float](repeating: 0, count: n), right = l
        heard.next(n, &l, &right)
        let got = load(out) ?? []
        say("and holds what is heard", got.count == n && zip(got, l).allSatisfy { abs($0 - $1) < 3e-7 * 2 } && (l.map(abs).max() ?? 0) > 0.02)
        say("without anything about the user in it", (try? Data(contentsOf: out)).map { $0.range(of: Data(NSUserName().utf8)) == nil && $0.range(of: Data("LIST".utf8)) == nil } == true)
        // The sound that was brought in is never replaced
        d.askPlace = { _ in made }
        var alerts: [String] = []
        d.ask = { alerts.append($0.messageText); return .alertFirstButtonReturn }
        await d.run(.init(settings: ExportSettings(), what: .whole))
        say("an export over my own file is refused", alerts.count == 1 && (try? Data(contentsOf: made)) == bytes)
        // Files that are there are replaced only with a yes
        d.askFiles = { _ in [folder] }
        await d.run(.init(settings: ExportSettings(), what: .tracks))
        let tracks = Exporter.names(m.project, base: "Talk", .wav).map { folder.appendingPathComponent($0.name) }
        say("each track becomes a file", tracks.count == 2 && tracks.allSatisfy { load($0) != nil })
        let first = try? Data(contentsOf: tracks[0])
        try? Data("mine".utf8).write(to: tracks[0])
        await d.run(.init(settings: ExportSettings(), what: .tracks))
        say("what is there stays when I say no", alerts.count == 2 && (try? Data(contentsOf: tracks[0])) == Data("mine".utf8))
        d.ask = { alerts.append($0.messageText); return .alertSecondButtonReturn }
        await d.run(.init(settings: ExportSettings(), what: .tracks))
        say("and is replaced when I say yes", (try? Data(contentsOf: tracks[0]))?.count == first?.count)

        // Another recording that ends by itself
        m.go(to: r)
        m.pick(track: m.project.tracks[0].id)
        d.holder.focus()
        let known = m.project.sounds.count
        // Until the button is drawn as possible again
        await rest(0.4)
        await push("Record", in: w)
        await expect("it records again, without asking again") { m.recorder.phase == .on && m.recorder.frames > r / 2 && mouth.asked == 1 }
        mouth.pullOut()
        await expect("the microphone is pulled out: said, and kept") { !m.isRecording && !m.isTaking && m.said.contains("microphone was gone") && m.project.sounds.count > known }
        await expect("the other take is still there") { m.project.tracks[0].clips.contains { $0.isOff } }

        // Closing and opening again
        let last = m.project
        d.ask = { alerts.append($0.messageText); return .alertSecondButtonReturn }
        let count = alerts.count
        w.performClose(nil)
        await expect("the window closes without a question: all is saved") { app.documents.isEmpty && alerts.count == count }
        _ = await app.open(place, shows: false)
        say("the project opens as it was", app.documents.first?.model.project == last && app.documents.count == 1)
        let newer = folder.appendingPathComponent("Newer.naudio")
        _ = try? Store.create(newer, Project())
        let json = newer.appendingPathComponent("project.json"), text = ((try? String(contentsOf: json, encoding: .utf8)) ?? "").replacingOccurrences(of: "\"version\":1", with: "\"version\":99").replacingOccurrences(of: "\"version\" : 1", with: "\"version\" : 99")
        try? Data(text.utf8).write(to: json)
        let t = await app.open(newer, shows: false)
        say("a project of a newer version is not opened and not touched", t?.kind == .newer && (try? String(contentsOf: json, encoding: .utf8)) == text)
        _ = take

        // After the crash
        await expect("the other copy was stopped in the middle of recording", within: 15) { !child.isRunning }
        let frames = (try? String(contentsOf: crashFolder.appendingPathComponent("frames"), encoding: .utf8)).flatMap { Int($0) } ?? 0
        let again = AppDelegate()
        again.makeOutput = { Hush() }; again.makeInput = { Pretend() }
        await again.start(crashFolder, shows: false)
        guard let x = again.documents.first else { return say("its project is there again", false) }
        say("its project is there again, with the marker", x.model.project.tracks.map(\.name) == ["Voice"] && x.model.project.markers.map(\.at) == [96_000])
        say("and its recording, with at most a second missing", x.model.found.count == 1 && frames > 0 && x.model.found[0].length > frames - r)
        if let f = x.model.found.first { await x.model.take(f) }
        say("it comes back at its place", x.model.found.isEmpty && x.model.one?.start == 96_000 && x.model.project.problem == nil)
        // Not wanted: to the Trash, not away
        x.ask = { _ in .alertThirdButtonReturn }
        let goes = await x.mayClose(); await x.leave()
        say("a project without a place goes to the Trash when I say so", goes && ((try? FileManager.default.contentsOfDirectory(atPath: bin.path)) ?? []).contains { $0.hasPrefix("Novrin Audio, not saved") })
        for d in app.documents { _ = await d.mayClose(); await d.leave() }
    }
}
private extension NSObject {
    func ask(_ name: String) -> Any? { let s = NSSelectorFromString(name); return responds(to: s) ? perform(s)?.takeUnretainedValue() : nil }
}
#endif
