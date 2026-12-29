#if DEBUG
import AppKit
import AudioCore
import AVFoundation
import NovrinUI

/// Speakers that nobody hears. They take the sound by the clock, as real ones do.
final class Hush: SoundOutput, @unchecked Sendable {
    private let lock = NSLock()
    private var number = 0
    /// The loudest sample so far, so that tests know that something was played.
    private var top: Float = 0
    var loudest: Float { lock.withLock { top } }
    private var held = 0.0
    /// As if the device had stood still for so many seconds.
    func stumble(_ s: Double) { lock.withLock { held += s } }
    func start(rate: Int, pull: @escaping @Sendable (UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>, Int, Double) -> Void) throws {
        let mine = lock.withLock { number += 1; return number }
        let t = Thread { [self] in
            var l = [Float](repeating: 0, count: 480), r = l, taken = 0
            let began = Transport.clock + 0.03
            while lock.withLock({ number == mine }) {
                let due = began + Double(taken) / Double(rate)
                if Transport.clock < due { Thread.sleep(forTimeInterval: 0.002); continue }
                pull(&l, &r, 480, due + 0.01 + lock.withLock { held })
                taken += 480
                let m = l.reduce(Float(0)) { max($0, abs($1)) }
                lock.withLock { top = max(top, m) }
            }
        }
        t.start()
    }
    func stop() { lock.withLock { number += 1 } }
}
/// A microphone that hears an invented voice. The real one is never opened by a demo or a test.
@MainActor final class Pretend: SoundInput {
    var permission = Permission.notAsked
    private(set) var isOpen = false, asked = 0
    private var ended: (@MainActor @Sendable () -> Void)?
    private let running = Flag2()
    final class Flag2: @unchecked Sendable { private let lock = NSLock(); private var n = 0; var now: Int { lock.withLock { n } }; func next() -> Int { lock.withLock { n += 1; return n } } }
    func askPermission() async -> Bool { asked += 1; permission = .given; return true }
    func devices() -> [InputDevice] { [.init(id: "invented", name: "Invented microphone", channels: 1), .init(id: "desk", name: "Invented mixing desk", channels: 8)] }
    func start(_ choice: InputChoice, piece: @escaping @Sendable (Piece) -> Void, ended: @escaping @MainActor @Sendable () -> Void) throws {
        isOpen = true
        self.ended = ended
        let mine = running.next(), running = running, n = choice.channels
        Thread {
            let voice = Demo.voice(12, pitch: 130, seed: 9), began = Transport.clock
            var at = 0
            while running.now == mine {
                let due = began + Double(at + 480) / 48_000
                if Transport.clock < due { Thread.sleep(forTimeInterval: 0.002); continue }
                var x: [Float] = []
                for i in 0..<480 { for _ in 0..<n { x.append(voice[(at + i) % voice.count]) } }
                piece(Piece(samples: x, channels: n, rate: 48_000, clock: due - 0.01))
                at += 480
            }
        }.start()
    }
    func stop() { isOpen = false; _ = running.next() }
    func pullOut() { ended?() }
}

/// Invented sound for pictures, trials and tests, in folders of their own.
@MainActor enum Demo {
    /// Like speech: syllables, pauses, a little noise under it.
    nonisolated static func voice(_ seconds: Double, pitch: Double, seed: UInt64, from: Double = 0, to: Double = 1) -> [Float] {
        var s = seed &* 0x9E3779B97F4A7C15 | 1
        func next() -> Double { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return Double(s >> 11) / Double(1 << 53) }
        let n = Int(seconds * 48_000)
        var x = [Float](repeating: 0, count: n), t = 0.4 + from * seconds
        x.withUnsafeMutableBufferPointer { x in
            for i in 0..<n { x[i] = Float((next() - 0.5) * 0.006) }
            while t < min(seconds, to * seconds) - 0.4 {
                for _ in 0..<Int(5 + next() * 9) {
                    let d = 0.09 + next() * 0.16, a = 0.12 + next() * 0.3, f = pitch * (0.85 + next() * 0.35), k = Int(d * 48_000), at = Int(t * 48_000), w = 2 * Double.pi * f / 48_000, bright = 2 + next() * 5
                    for i in 0..<k where at + i < n { let e = sin(Double.pi * Double(i) / Double(k)), p = w * Double(i); x[at + i] += Float(a * e * (sin(p) + 0.5 * sin(2 * p + 1) + 0.3 * sin(bright.rounded() * p)) * 0.6) }
                    t += d + 0.02 + next() * 0.06
                    if t > seconds - 0.4 { break }
                }
                t += 0.3 + next() * 1.1
            }
        }
        return x
    }
    /// Soft chords that fade away, in two channels.
    nonisolated static func music(_ seconds: Double) -> [[Float]] {
        let n = Int(seconds * 48_000), chords: [[Double]] = [[220, 277.2, 329.6], [196, 246.9, 293.7], [174.6, 220, 261.6], [196, 246.9, 329.6]]
        var l = [Float](repeating: 0, count: n), r = l
        for i in 0..<n {
            let t = Double(i) / 48_000, bar = Int(t / 1.2), e = exp(-(t - Double(bar) * 1.2) * 2.2) * min(1, (t - Double(bar) * 1.2) * 200), c = chords[bar / 2 % 4]
            l[i] = Float(0.16 * e * (sin(2 * .pi * c[0] * t) + sin(2 * .pi * c[1] * t)))
            r[i] = Float(0.16 * e * (sin(2 * .pi * c[2] * t) + sin(2 * .pi * c[1] * t)))
        }
        return [l, r]
    }
    nonisolated static func write(_ x: [[Float]], to u: URL, rate: Double = 48_000) throws {
        let f = AVAudioFormat(standardFormatWithSampleRate: rate, channels: AVAudioChannelCount(x.count))!, file = try AVAudioFile(forWriting: u, settings: f.settings), b = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(x[0].count))!
        b.frameLength = b.frameCapacity
        for (k, c) in x.enumerated() { c.withUnsafeBufferPointer { b.floatChannelData![k].update(from: $0.baseAddress!, count: c.count) } }
        try file.write(from: b)
    }
    /// A small invented conversation with music, through the same way that files of the user take.
    static func fill(_ m: AudioModel, _ folder: URL) async {
        let made = folder.appendingPathComponent("made")
        let files = await Recorder.apart { () -> [URL] in
            try? FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
            let all = ["Host", "Guest", "Theme"].map { made.appendingPathComponent("\($0).wav") }
            try? write([voice(48, pitch: 118, seed: 3, to: 0.55)], to: all[0])
            try? write([voice(30, pitch: 196, seed: 5)], to: all[1])
            try? write(music(24), to: all[2])
            return all
        }
        m.begin(["Host", "Guest", "Music"])
        for (k, u) in files.enumerated() { await m.bring([u], at: [0, 20, 0][k] * 48_000, on: m.project.tracks[k].id) }
        m.attempt("x") { p in
            for i in 0..<2 { p.tracks[i].effects.setUpForVoice() }
            p.tracks[2].volume = -9
            let theme = p.tracks[2].clips[0].id
            p.change(clip: theme) { $0.length = 9 * 48_000; $0.fadeIn = 24_000; $0.fadeOut = 4 * 48_000 }
            let end = p.duplicate([theme]).first!
            p.move([end], by: 34 * 48_000, rows: 0)
            p.split(at: 12 * 48_000, tracks: [p.tracks[0].id])
            p.split(at: 31 * 48_000, tracks: [p.tracks[1].id])
            let g = p.tracks[1].clips[1].id
            p.move([g], by: 48_000, rows: 0)
            p.change(clip: g) { $0.gain = 2.5 }
            for (t, db) in [(0, 0.0), (6, 0), (8, -14), (40, -14), (44, 0)] { p.setPoint(p.tracks[2].id, at: t * 48_000, db: db) }
            for (k, x) in [(0, "Welcome"), (20, "First question"), (43, "Goodbye")].enumerated() { p.markers.append(Marker(id: p.nextID, at: x.0 * 48_000, name: x.1)); _ = k }
            p.info.title = "Example talk"; p.info.artist = "Example Radio"
        }
        m.unselect()
        m.say("")
    }

    static func runIfAsked(_ app: AppDelegate) -> Bool {
        let e = ProcessInfo.processInfo.environment
        guard ["NOVRIN_SELFTEST", "NOVRIN_DEMO", "NOVRIN_SNAPSHOT", "NOVRIN_DATA"].contains(where: { e[$0] != nil }) else { return false }
        // Never a real microphone, never a sound from the speakers
        app.makeOutput = { Hush() }
        app.makeInput = { Pretend() }
        app.recording.room = 1_000_000
        if let path = e["NOVRIN_SELFTEST"] { SelfTest.run(app, URL(fileURLWithPath: path, isDirectory: true)); return true }
        let folder = e["NOVRIN_DATA"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory.appendingPathComponent("novrin-audio-demo-\(getpid())"), picture = e["NOVRIN_SNAPSHOT"]
        Task {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            await app.start(folder, shows: picture == nil)
            guard e["NOVRIN_DEMO"] != nil || picture != nil, let d = app.documents.first else { return }
            if e["NOVRIN_SCENE"] != "start" { await fill(d.model, folder) }
            d.ready()
            if let picture { await snapshot(app, d, picture, e, folder); if e["NOVRIN_DATA"] == nil { try? FileManager.default.removeItem(at: folder) }; exit(0) }
        }
        return true
    }
    /// `NOVRIN_SCENE`: `start`, `clip`, `clips`, `close`, `closer`, `stretch`, `lines`, `quiet`, `track`, `record`, `recording`, `project`, `missing`, `found`, `export`, `playing`, `busy`, `takes`, `empty`, `many` or `problem`;
    /// `NOVRIN_SIZE`: `1400x900` or `smallest`; `NOVRIN_LOOK`: `light` or `dark`; `NOVRIN_DOWN`: how far the panel is scrolled.
    private static func snapshot(_ app: AppDelegate, _ d: DocumentWindow, _ path: String, _ e: [String: String], _ folder: URL) async {
        let w = d.window, m = d.model, r = 48_000
        if let look = e["NOVRIN_LOOK"] { NSApp.appearance = NSAppearance(named: look == "light" ? .aqua : .darkAqua); app.followLook() }
        w.setFrameAutosaveName("")
        let size = e["NOVRIN_SIZE"] == "smallest" ? [w.contentMinSize.width, w.contentMinSize.height] : (e["NOVRIN_SIZE"] ?? "1440x900").split(separator: "x").compactMap { Double($0) }
        w.setContentSize(NSSize(width: size[0], height: size[1]))
        w.alphaValue = 0
        w.ignoresMouseEvents = true
        w.orderFrontRegardless()
        d.ready()
        try? await Task.sleep(for: .seconds(0.5))
        let c = d.holder.canvas, host = m.project.tracks.first
        switch e["NOVRIN_SCENE"] {
        case "clips": m.pick([host!.clips[0].id]); m.pick([host!.clips[1].id], adds: true)
        case "close", "closer": m.go(to: 4 * r + 9000); c?.zoom(by: e["NOVRIN_SCENE"] == "close" ? 14 : 3000); m.reveal(4 * r + 9000)
        case "stretch": m.select(14 * r, 17 * r, track: host!.id)
        case "lines": m.showsLines = true; m.pick(point: 8 * r, on: m.project.tracks[2].id); m.showsBeats = true
        case "quiet": m.openQuiet()
        case "track": m.pick(track: host!.id); m.change(track: host!.id, "x") { $0.effects.lowCut.isOn = true; $0.effects.hum.isOn = true; $0.effects.noise.isOn = true }; m.tab = .track
        case "record": m.tab = .record
        case "recording", "takes":
            m.tab = .record
            m.go(to: 13 * r)
            m.pick(track: host!.id)
            m.record()
            try? await Task.sleep(for: .seconds(4.2))
            if e["NOVRIN_SCENE"] == "takes" { m.stopRecording(); while m.isRecording || m.isTaking { try? await Task.sleep(for: .milliseconds(20)) } }
        case "project": m.tab = .project; await m.measure()
        case "missing": unlink(Store.sounds(d.keeper.url).appendingPathComponent(m.project.sounds[1].file).path); m.moved()
        case "found": m.setFound([.init(file: "rec-1.caf", length: 95 * r, channels: 1, place: .init(start: 0, from: 0, track: "Host"))])
        case "export": m.attempt("x") { $0.info.title = "Example" }; m.showsExport = true
        case "playing": m.go(to: 3 * r); m.playOrStop(); try? await Task.sleep(for: .seconds(3.4))
        case "busy": Task { _ = await m.work("Exporting") { f in while f.step(0.4) { Thread.sleep(forTimeInterval: 0.02) } } }
        case "empty": m.attempt("x") { p in p.tracks = []; p.markers = [] }
        case "many": m.attempt("x") { p in for k in 0..<9 { let t = p.addTrack("Track \(k + 4)"); _ = p.place(p.sounds[k % 3], on: t, at: k * r * 3) } }; m.pickTrack(1); m.go(to: 0)
        case "problem":
            let u = folder.appendingPathComponent("Example talk.naudio")
            _ = await d.keeper.save(as: u)
            try? Data("{}".utf8).write(to: u.appendingPathComponent("project.json"))
            m.go(to: 5 * r)
            m.addMarker()
            await d.keeper.saveNow()
        case "start": break
        default: if let h = host { m.pick([h.clips[1].id]) }
        }
        try? await Task.sleep(for: .seconds(0.9))
        if let down = e["NOVRIN_DOWN"].flatMap(Double.init) {
            func scrolls(_ v: NSView) -> [NSScrollView] { ((v as? NSScrollView).map { [$0] } ?? []) + v.subviews.flatMap(scrolls) }
            if let s = scrolls(w.contentView!).max(by: { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }) { s.contentView.scroll(to: NSPoint(x: 0, y: down)); s.reflectScrolledClipView(s.contentView) }
            try? await Task.sleep(for: .seconds(0.4))
        }
        write(w.attachedSheet ?? w, to: path)
    }
    static func write(_ window: NSWindow, to path: String) {
        guard let view = window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
}
#endif
