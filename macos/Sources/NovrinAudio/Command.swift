import AppKit
import AudioCore

/// Everything in the menu bar that belongs to the project. The File menu is made in main.swift.
enum Command: Int, CaseIterable {
    case split = 1, delete, deleteClose, trimStart, trimEnd, fadeIn, fadeOut, duplicate, `repeat`, useTake, insertSilence, silences, louder, quieter, trackUp, trackDown, selectAll, unselect
    case addTrack, deleteTrack, moveUp, moveDown, mute, solo, learnNoise, voice
    case play, record, toStart, toEnd, repeats, before, marker, nextMarker, lastMarker
    case zoomIn, zoomOut, fit, lines, beats, snap, clipTab, trackTab, recordTab, projectTab

    private var look: (String, String, NSEvent.ModifierFlags) {
        switch self {
        case .split: ("Split at the Play Position", "s", [])
        case .delete: ("Delete", "\u{8}", [])
        case .deleteClose: ("Delete and Close the Gap", "\u{8}", .shift)
        case .trimStart: ("Trim Start to the Play Position", "[", [])
        case .trimEnd: ("Trim End to the Play Position", "]", [])
        case .fadeIn: ("Fade In up to the Play Position", "[", .option)
        case .fadeOut: ("Fade Out from the Play Position", "]", .option)
        case .duplicate: ("Duplicate", "d", .command)
        case .repeat: ("Repeat the Clip", "r", .command)
        case .useTake: ("Use This Take", "t", [])
        case .insertSilence: ("Insert Silence on All Tracks", "", [])
        case .silences: ("Remove Long Silences…", "", [])
        case .louder: ("Louder by 1 dB", "+", .option)
        case .quieter: ("Quieter by 1 dB", "-", .option)
        case .trackUp: ("Move Clips to the Track Above", Self.up, [.command, .option])
        case .trackDown: ("Move Clips to the Track Below", Self.down, [.command, .option])
        case .selectAll: ("Select All Clips", "a", [.command, .shift])
        case .unselect: ("Select Nothing", "\u{1B}", [])
        case .addTrack: ("Add Track", "t", [.command])
        case .deleteTrack: ("Delete Track", "", [])
        case .moveUp: ("Move Track Up", "", [])
        case .moveDown: ("Move Track Down", "", [])
        case .mute: ("Mute", "m", .shift)
        case .solo: ("Solo", "s", .shift)
        case .learnNoise: ("Learn Noise from Selected Time", "", [])
        case .voice: ("Usual Cleaning for a Voice", "", [])
        case .play: ("Play or Stop", " ", [])
        case .record: ("Record", "r", [])
        case .toStart: ("Go to the Start", "\r", [])
        case .toEnd: ("Go to the End", "", [])
        case .repeats: ("Repeat While Playing", "l", [])
        case .before: ("Hear without Cleaning", "b", [])
        case .marker: ("Add Marker", "m", [])
        case .nextMarker: ("Next Marker", ".", [])
        case .lastMarker: ("Previous Marker", ",", [])
        case .zoomIn: ("Zoom In", "+", .command)
        case .zoomOut: ("Zoom Out", "-", .command)
        case .fit: ("Whole Project", "0", .command)
        case .lines: ("Volume Lines", "v", [])
        case .beats: ("Beats instead of Seconds", "", [])
        case .snap: ("Catch on Edges, Markers and Beats", "", [])
        case .clipTab: ("Show Clip", "1", .command)
        case .trackTab: ("Show Track", "2", .command)
        case .recordTab: ("Show Recording", "3", .command)
        case .projectTab: ("Show Project", "4", .command)
        }
    }
    private static let up = String(UnicodeScalar(NSUpArrowFunctionKey)!), down = String(UnicodeScalar(NSDownArrowFunctionKey)!)
    /// Keys without ⌘ are for the tracks only: not while a button or a field has the keyboard.
    var needsCanvas: Bool { !look.1.isEmpty && !look.2.contains(.command) }
    var title: String { look.0 }
    /// The command of a key without ⌘. The menu alone would take M for ⇧M.
    static func of(_ e: NSEvent) -> Command? {
        let f = e.modifierFlags.intersection([.command, .option, .control, .shift])
        var key = (e.charactersIgnoringModifiers ?? "").lowercased()
        if key == "\u{7F}" || key == "\u{F728}" { key = "\u{8}" }
        // Where a sign needs ⌥ on the keyboard, the sign itself counts
        return allCases.first { $0.needsCanvas && $0.look.1 == key && $0.look.2 == f } ?? allCases.first { $0.needsCanvas && $0.look.2.isEmpty && $0.look.1 == e.characters }
    }
    @MainActor func item() -> NSMenuItem {
        let (title, key, flags) = look, i = NSMenuItem(title: title, action: #selector(AppDelegate.command(_:)), keyEquivalent: key)
        i.keyEquivalentModifierMask = flags
        i.tag = rawValue
        return i
    }
    @MainActor static func menus() -> [NSMenuItem] {
        func menu(_ title: String, _ groups: [[Command]]) -> NSMenuItem {
            let m = NSMenu(title: title)
            for (n, g) in groups.enumerated() { if n > 0 { m.addItem(.separator()) }; g.forEach { m.addItem($0.item()) } }
            let holder = NSMenuItem()
            holder.submenu = m
            return holder
        }
        return [menu("Clip", [[.split, .trimStart, .trimEnd], [.fadeIn, .fadeOut, .louder, .quieter], [.duplicate, .repeat, .useTake, .trackUp, .trackDown], [.insertSilence, .silences], [.selectAll, .unselect], [.delete, .deleteClose]]),
                menu("Track", [[.addTrack, .moveUp, .moveDown], [.mute, .solo], [.voice, .learnNoise], [.deleteTrack]]),
                menu("Play", [[.play, .record], [.toStart, .toEnd, .repeats, .before], [.marker, .nextMarker, .lastMarker]]),
                menu("View", [[.clipTab, .trackTab, .recordTab, .projectTab], [.lines, .beats, .snap], [.zoomIn, .zoomOut, .fit]])]
    }
    /// The menu under the right mouse button.
    @MainActor static func short() -> NSMenu {
        let m = NSMenu()
        for g in [[Command.split, .useTake, .duplicate, .repeat], [.louder, .quieter, .learnNoise], [.delete, .deleteClose]] { if !m.items.isEmpty { m.addItem(.separator()) }; g.forEach { m.addItem($0.item()) } }
        return m
    }
    /// A tick in the menu; nil when it is not something that is on or off.
    @MainActor func isOn(_ m: AudioModel) -> Bool? {
        switch self {
        case .repeats: m.repeats
        case .before: m.isBefore
        case .lines: m.showsLines
        case .beats: m.showsBeats
        case .snap: m.snaps
        case .mute: m.track?.isMuted
        case .solo: m.track?.isSolo
        case .repeat: m.one.map { $0.loop > 0 }
        default: nil
        }
    }
    @MainActor func isPossible(_ m: AudioModel) -> Bool {
        switch self {
        case .play: return !m.showsStart
        case .record: return m.busy == nil && !m.isTaking
        case .zoomIn, .zoomOut, .fit, .lines, .beats, .snap, .clipTab, .trackTab, .recordTab, .projectTab: return !m.showsStart
        default: break
        }
        if m.showsStart || m.isRecording || m.busy != nil { return false }
        switch self {
        case .delete: return m.canDelete
        case .deleteClose: return m.stretch != nil || !m.picked.isEmpty
        case .duplicate, .trackUp, .trackDown: return !m.picked.isEmpty
        case .louder, .quieter: return !m.picked.isEmpty || m.stretch != nil
        case .repeat: return m.one != nil
        case .useTake: return m.one?.isOff == true
        case .split, .trimStart, .trimEnd, .fadeIn, .fadeOut, .silences, .selectAll, .toEnd: return m.project.length > 0
        case .deleteTrack, .mute, .solo, .voice: return m.track != nil
        case .learnNoise: return m.stretch != nil && m.track != nil
        case .moveUp: return (m.project.trackIndex(m.trackID) ?? 0) > 0
        case .moveDown: return m.project.trackIndex(m.trackID).map { $0 < m.project.tracks.count - 1 } ?? false
        case .addTrack: return m.project.tracks.count < Limits.tracks
        default: return true
        }
    }
    @MainActor func run(_ m: AudioModel, _ d: DocumentWindow) {
        let canvas = d.holder.canvas
        switch self {
        case .split: m.split()
        case .delete: m.delete()
        case .deleteClose: m.delete(closes: true)
        case .trimStart: m.trim(start: true)
        case .trimEnd: m.trim(start: false)
        case .fadeIn: m.fade(start: true)
        case .fadeOut: m.fade(start: false)
        case .duplicate: m.duplicate()
        case .repeat: if let c = m.one { m.attempt(c.loop > 0 ? "Stop Repeating" : "Repeat Clip") { $0.setLoop(c.id, c.loop == 0) } }
        case .useTake: m.useTake()
        case .insertSilence: m.insertSilence()
        case .silences: m.openQuiet()
        case .louder: m.louder(1)
        case .quieter: m.louder(-1)
        case .trackUp: m.move(by: 0, rows: -1)
        case .trackDown: m.move(by: 0, rows: 1)
        case .selectAll: m.pickAll()
        case .unselect: m.unselect()
        case .addTrack: m.addTrack()
        case .deleteTrack: if let t = m.trackID { m.deleteTrack(t) }
        case .moveUp: m.moveTrack(-1)
        case .moveDown: m.moveTrack(1)
        case .mute: if let t = m.trackID { m.change(track: t, "Mute") { $0.isMuted.toggle() }; m.endStep() }
        case .solo: if let t = m.trackID { m.change(track: t, "Solo") { $0.isSolo.toggle() }; m.endStep() }
        case .learnNoise: Task { await m.learnNoise() }
        case .voice: if let t = m.trackID { m.change(track: t, "Usual Cleaning for a Voice") { $0.effects.setUpForVoice() }; m.endStep(); m.tab = .track }
        case .play: m.playOrStop()
        case .record: m.record()
        case .toStart: m.go(to: 0); m.reveal(0)
        case .toEnd: m.go(to: m.project.length); m.reveal(m.project.length)
        case .repeats: m.repeats.toggle()
        case .before: m.isBefore.toggle()
        case .marker: m.addMarker()
        case .nextMarker: m.goToMarker(1)
        case .lastMarker: m.goToMarker(-1)
        case .zoomIn: canvas?.zoom(by: 2)
        case .zoomOut: canvas?.zoom(by: 0.5)
        case .fit: canvas?.fit()
        case .lines: m.showsLines.toggle()
        case .beats: m.showsBeats.toggle()
        case .snap: m.snaps.toggle()
        case .clipTab: m.tab = .clip
        case .trackTab: m.tab = .track
        case .recordTab: m.tab = .record
        case .projectTab: m.tab = .project
        }
    }
}
