import AppKit
import AudioCore
import NovrinKit
import NovrinUI
import UniformTypeIdentifiers

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private(set) var documents: [DocumentWindow] = []
    private(set) var den: Den?
    private var waiting: [URL] = []
    private var isReady = false
    private var look: NSKeyValueObservation?
    /// Tests put something invented here.
    var makeOutput: () -> any SoundOutput = { Speaker() }
    var makeInput: () -> any SoundInput = { Microphone() }
    var recording = Recorder.Limits()
    var staysOpen = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = menu()
        #if DEBUG
        if Demo.runIfAsked(self) { return }
        #endif
        let folder = AppFolder(app: "Novrin Audio")
        NoInternet.shut(marksIn: folder)
        Task { await start(folder.url) }
    }
    /// Opens what was not saved, then what was asked for, or else a new project.
    func start(_ folder: URL, shows: Bool = true) async {
        // Each sound of a project is an open file
        var n = rlimit()
        if getrlimit(RLIMIT_NOFILE, &n) == 0 { n.rlim_cur = min(n.rlim_max, 10_240); setrlimit(RLIMIT_NOFILE, &n) }
        den = Den(folder)
        guard let den else {
            if shows { alert("Novrin Audio is running already.", "Two copies cannot use the same folder at once. Close the other one first."); NSApp.terminate(nil) }
            return
        }
        look = NSApplication.shared.observe(\.effectiveAppearance) { [weak self] _, _ in Task { @MainActor in self?.followLook() } }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.documents.forEach { if $0.model.isRecording { $0.model.stopRecording(.asleep) } } } }
        await recoverHome(den, shows: shows)
        isReady = true
        for u in waiting { await open(u, shows: shows) }
        waiting = []
        if documents.isEmpty { await new(shows: shows) }
        if shows { NSApp.activate() }
        // Last, because their disks may take long or not answer
        await recoverOthers(den, shows: shows)
    }
    /// How long a disk may take to answer. Tests are less patient.
    var patience = 20.0
    /// Asks the user. Tests answer by themselves.
    var ask: (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }
    private func path(_ u: URL) -> String { u.resolvingSymlinksInPath().path }

    /// Projects without a place.
    private func recoverHome(_ den: Den, shows: Bool) async {
        let (kept, homes) = await Recorder.apart { (den.left().filter { den.isOurs(URL(fileURLWithPath: $0.kept.path, isDirectory: true)) }, den.unsaved()) }
        var unreadable: [URL] = []
        for u in homes {
            let k = kept.first { path(URL(fileURLWithPath: $0.kept.path, isDirectory: true)) == path(u) }
            switch await Recorder.apart({ Result { try Store.load(u) } }) {
            case .success(let l):
                if k == nil, l.project.sounds.isEmpty, l.found.isEmpty, l.project.tracks.allSatisfy({ $0.clips.isEmpty }) { await remove(u, den); continue }
                let d = make(k?.kept.project ?? l.project, u, l.stamp, slot: k?.slot ?? UUID().uuidString, unsaved: k != nil, shows: shows)
                d.model.setFound(l.found)
                d.model.say("This project was not saved when the app stopped. It is here again.")
            case .failure(let e):
                // The app stopped while it made the folder
                if (e as? Trouble)?.kind == .gone, k == nil, !Store.hasRecordings(u) { den.remove(u) } else if let k { await withoutSounds(k, den, reason(e), shows: shows); unreadable.append(u) } else { unreadable.append(u) }
            }
        }
        for k in kept where !homes.contains(where: { path($0) == path(URL(fileURLWithPath: k.kept.path, isDirectory: true)) }) { await withoutSounds(k, den, "It is not there.", shows: shows) }
        if !unreadable.isEmpty, shows {
            let a = NSAlert()
            a.messageText = unreadable.count == 1 ? "A project that was not saved cannot be read." : "\(unreadable.count) projects that were not saved cannot be read."
            a.informativeText = "They were not touched. Their recordings, if there are any, are in the folder “Sounds” inside them."
            a.addButton(withTitle: "Later")
            a.addButton(withTitle: "Show in Finder")
            if ask(a) == .alertSecondButtonReturn { NSWorkspace.shared.activateFileViewerSelecting(unreadable) }
        }
    }
    private func remove(_ u: URL, _ den: Den) async { await Recorder.apart { if Store.hasRecordings(u) { Keeper.trash(u, named: "Novrin Audio, recordings left over") } else { den.remove(u) } } }
    /// The notes are here, the folder is not: the project comes back in a new one, without its sounds.
    private func withoutSounds(_ k: (slot: String, kept: Den.Kept), _ den: Den, _ why: String, shows: Bool) async {
        let p = k.kept.project, url = URL(fileURLWithPath: k.kept.path, isDirectory: true)
        guard let home = await Recorder.apart({ () -> (URL, Store.Stamp)? in let u = den.newPlace(); return (try? Store.create(u, p)).map { (u, $0) } }) else { return }
        // The new folder has everything that the copy had
        den.forget(k.slot)
        make(p, home.0, home.1, proposal: den.isOurs(url) ? "Untitled" : url.deletingPathExtension().lastPathComponent, shows: shows).model.say("“\(url.lastPathComponent)” cannot be opened: \(why) What was kept of it is here, without its sounds.")
    }
    /// Changes that did not get into their project before the app stopped.
    private func recoverOthers(_ den: Den, shows: Bool) async {
        let kept = await Recorder.apart { den.left().filter { !den.isOurs(URL(fileURLWithPath: $0.kept.path, isDirectory: true)) } }, patience = patience
        // All at the same time: one that does not answer holds up no other
        let loads = kept.map { k in (k, Task { await Recorder.apart(within: patience) { Result { try Store.load(URL(fileURLWithPath: k.kept.path, isDirectory: true)) } } }) }
        for (k, load) in loads {
            let url = URL(fileURLWithPath: k.kept.path, isDirectory: true), l = await load.value
            // Opened by the user meanwhile, with its changes
            guard document(url) == nil else { continue }
            switch l {
            case .success(let l): again(k, url, l, den, shows: shows)
            case .failure(let e as Trouble) where e.kind != .gone && e.kind != .disk: await withoutSounds(k, den, e.text, shows: shows)
            default:
                // Its disk may only be away
                guard shows else { continue }
                let a = NSAlert(), name = url.deletingPathExtension().lastPathComponent
                a.messageText = "“\(name)” cannot be reached."
                a.informativeText = "Its last changes were not saved when the app stopped. They are kept in the app’s own folder. If its disk is only not connected, choose Later: the changes come back when you open the project, or at the next start."
                a.addButton(withTitle: "Later")
                a.addButton(withTitle: "Open without Sounds")
                if ask(a) == .alertSecondButtonReturn { await withoutSounds(k, den, "It cannot be reached.", shows: shows) }
            }
        }
    }
    /// A project with the changes that did not get into it.
    @discardableResult private func again(_ k: (slot: String, kept: Den.Kept), _ url: URL, _ l: Store.Loaded, _ den: Den, shows: Bool) -> DocumentWindow {
        let isSaved = l.project == k.kept.project
        // It had been saved after all
        if isSaved { den.forget(k.slot) }
        // With the stamp from then: if something else changed the project since, the user is asked
        let d = isSaved ? make(l.project, url, l.stamp, shows: shows) : make(k.kept.project, url, .init(digest: k.kept.base), slot: k.slot, unsaved: true, shows: shows)
        d.model.setFound(l.found)
        if !isSaved { d.model.say("The app stopped before the last changes were saved. They are here again.") }
        return d
    }

    /// The tracks are light or dark like the Mac; the window around them is always dark.
    func followLook() {
        let light = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua
        for d in documents where d.model.isLight != light { d.model.isLight = light }
    }

    // MARK: Projects

    var current: DocumentWindow? { documents.first { $0.window.isKeyWindow } ?? documents.first { $0.window.isMainWindow } ?? documents.last }
    @discardableResult func new(_ p: Project = Project(), start: Bool = true, proposal: String = "Untitled", shows: Bool = true) async -> DocumentWindow? {
        guard let den else { return nil }
        switch await Recorder.apart({ () -> Result<(URL, Store.Stamp), any Error> in Result { let u = den.newPlace(); return (u, try Store.create(u, p)) } }) {
        case .success(let (u, s)): return make(p, u, s, proposal: proposal, start: start, shows: shows)
        case .failure(let e): if shows { alert("A new project could not be made.", reason(e)) }; return nil
        }
    }
    @discardableResult func make(_ p: Project, _ url: URL, _ stamp: Store.Stamp, slot: String = UUID().uuidString, proposal: String = "Untitled", unsaved: Bool = false, start: Bool = false, shows: Bool = true) -> DocumentWindow {
        let output = makeOutput(), m = AudioModel(p, showsStart: start, output: output, input: makeInput(), recording: recording)
        (output as? Speaker)?.onLost = { [weak m] why in Task { @MainActor in m?.lostOutput(why) } }
        let d = DocumentWindow(m, Keeper(m, url, stamp, den: den, slot: slot, proposal: proposal, unsaved: unsaved))
        d.onClose = { [weak self] d in self?.documents.removeAll { $0 === d } }
        d.isOpenElsewhere = { [weak self, weak d] url in self?.document(url).map { $0 !== d } ?? false }
        m.openAnother = { [weak self] u in Task { await self?.open(u, shows: shows) } }
        // Only one window is heard at a time
        m.onStart = { [weak self, weak m] in for o in self?.documents ?? [] where o.model !== m { o.model.isRecording ? o.model.stopRecording() : o.model.stop() } }
        let last = documents.last
        documents.append(d)
        followLook()
        if !p.sounds.isEmpty { m.openSounds() }
        if shows { d.show(after: last?.window) }
        return d
    }
    private func document(_ url: URL) -> DocumentWindow? {
        func id(_ u: URL) -> NSObject? { try? u.resolvingSymlinksInPath().resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier as? NSObject }
        return documents.first { d in let u = d.keeper.url; return u.resolvingSymlinksInPath().path == url.resolvingSymlinksInPath().path || (id(u) != nil && id(u) == id(url)) }
    }
    /// Nil when the project cannot be opened; it is not touched then.
    @discardableResult func open(_ url: URL, shows: Bool = true) async -> Trouble? {
        guard isReady else { waiting.append(url); return nil }
        if let d = document(url) { if shows { d.window.makeKeyAndOrderFront(nil) }; return nil }
        // A sound is brought into the project in front, or into a new one
        if url.pathExtension.lowercased() != FileFormat.ending {
            var d = current
            if d == nil { d = await new(shows: shows) }
            await d?.model.bring([url])
            return nil
        }
        let den = den, all = await Recorder.apart { den?.left() ?? [] }, path = path(url)
        let l = await Recorder.apart(within: patience) { Result { try Store.load(url) } } ?? .failure(Trouble(.slow, "Its disk does not answer."))
        switch l {
        case .success(let l):
            // Twice asked for in a row
            if let d = document(url) { if shows { d.window.makeKeyAndOrderFront(nil) }; return nil }
            // A window that nobody has used makes room
            let empty = documents.count == 1 && documents[0].model.showsStart ? documents[0] : nil
            // Changes that did not get into it, because it could not be reached at the start
            if let den, let k = all.first(where: { self.path(URL(fileURLWithPath: $0.kept.path, isDirectory: true)) == path }) { again(k, url, l, den, shows: shows) } else { make(l.project, url, l.stamp, shows: shows).model.setFound(l.found) }
            if let empty { await empty.keeper.discard(); empty.window.close() }
            return nil
        case .failure(let e):
            if shows { alert("“\(url.lastPathComponent)” could not be opened.", reason(e)) }
            return e as? Trouble
        }
    }
    private func alert(_ title: String, _ text: String) { let a = NSAlert(); a.messageText = title; a.informativeText = text; a.runModal() }

    func application(_ application: NSApplication, open urls: [URL]) { let u = urls.filter(\.isFileURL); Task { for x in u { await open(x) } } }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { if isReady, documents.isEmpty { Task { await new() } }; return true }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { isReady && !staysOpen }
    private var isEnding = false
    /// Every window is asked. Only when all agreed something goes to the Trash.
    func mayEnd() async -> Bool {
        for d in documents { guard await d.mayClose() else { documents.forEach { $0.stay() }; return false } }
        for d in documents { await d.leave() }
        return true
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !documents.isEmpty else { return .terminateNow }
        guard !isEnding else { return .terminateLater }
        isEnding = true
        Task {
            guard await mayEnd() else { isEnding = false; NSApp.reply(toApplicationShouldTerminate: false); return }
            documents.forEach { $0.keeper.finish() }
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    // MARK: Menu

    private func menu() -> NSMenu {
        func item(_ title: String, _ action: Selector, _ key: String = "", _ flags: NSEvent.ModifierFlags = .command) -> NSMenuItem { let i = NSMenuItem(title: title, action: action, keyEquivalent: key); i.keyEquivalentModifierMask = flags; return i }
        let file = NSMenu(title: "File"), recent = NSMenu(title: "Open Recent"), holder = NSMenuItem(), recentItem = NSMenuItem(title: "Open Recent", action: nil, keyEquivalent: "")
        recent.delegate = self
        recentItem.submenu = recent
        for i in [item("New", #selector(newProject), "n"), item("Open…", #selector(openProject), "o"), recentItem, .separator(), item("Save…", #selector(saveProject), "s"), item("Save As…", #selector(saveProjectAs), "s", [.command, .shift]), .separator(),
                  item("Bring In Sound Files…", #selector(bring), "i"), item("Export…", #selector(export), "e")] { file.addItem(i) }
        holder.submenu = file
        let main = MainMenu.make(app: "Novrin Audio", extra: [holder] + Command.menus())
        // The family has Edit after our menus; here it comes second, as usual on the Mac
        if let edit = main.items.first(where: { $0.submenu?.title == "Edit" }) {
            main.removeItem(edit)
            main.insertItem(edit, at: 2)
            for (title, action) in [("Undo", #selector(undoStep(_:))), ("Redo", #selector(redoStep(_:))), ("Cut", #selector(cutClips(_:))), ("Copy", #selector(copyClips(_:))), ("Paste", #selector(pasteClips(_:)))] { edit.submenu?.item(withTitle: title)?.action = action }
        }
        return main
    }
    /// Whether the keyboard writes text now. Also true while a panel is in front: its keys are never meant for the tracks.
    var isTyping: Bool {
        if let key = NSApp.keyWindow, !documents.contains(where: { $0.window === key }) { return true }
        guard let w = current?.window else { return false }
        return w.attachedSheet != nil || w.firstResponder is NSText
    }
    private func isPossible(_ c: Command, _ d: DocumentWindow) -> Bool {
        guard c.isPossible(d.model), d.window.attachedSheet == nil else { return false }
        // A letter alone belongs to what has the keyboard; it is a command only for the tracks
        if c.needsCanvas, let e = NSApp.currentEvent, e.type == .keyDown { return !isTyping && (d.window.firstResponder === d.holder.canvas || d.window.firstResponder === d.window) }
        return !(isTyping && [.duplicate, .selectAll, .repeat, .trackUp, .trackDown].contains(c))
    }

    @objc func command(_ sender: NSMenuItem) { if let c = Command(rawValue: sender.tag), let d = current, isPossible(c, d) { c.run(d.model, d) } }
    @objc func newProject() { Task { await new() } }
    @objc func openProject() {
        let p = NSOpenPanel()
        p.allowedContentTypes = [DocumentWindow.type]
        p.allowsMultipleSelection = true
        if p.runModal() == .OK { let u = p.urls; Task { for x in u { await open(x) } } }
    }
    @objc func openRecent(_ sender: NSMenuItem) { if let u = sender.representedObject as? URL { Task { await open(u) } } }
    @objc func saveProject() { let d = current; Task { await d?.save() } }
    @objc func saveProjectAs() { let d = current; Task { await d?.saveAs() } }
    @objc func bring() { current?.bringFiles() }
    @objc func export() { current?.model.showsExport = true }
    private func text(_ action: String, _ sender: Any?) -> Bool { guard isTyping else { return false }; NSApp.sendAction(Selector((action)), to: nil, from: sender); return true }
    @objc func undoStep(_ sender: Any?) { if !text("undo:", sender) { current?.model.undo() } }
    @objc func redoStep(_ sender: Any?) { if !text("redo:", sender) { current?.model.redo() } }
    @objc func cutClips(_ sender: Any?) { if !text("cut:", sender) { current?.model.cut() } }
    @objc func copyClips(_ sender: Any?) { if !text("copy:", sender) { current?.model.copy() } }
    @objc func pasteClips(_ sender: Any?) { if !text("paste:", sender) { current?.model.paste() } }

    func validateMenuItem(_ i: NSMenuItem) -> Bool {
        guard let d = current else { return [#selector(newProject), #selector(openProject), #selector(openRecent(_:))].contains(i.action) }
        let m = d.model, isFree = !m.isRecording && !m.isTaking && m.busy == nil && d.window.attachedSheet == nil
        switch i.action {
        case #selector(command(_:)):
            guard let c = Command(rawValue: i.tag) else { return false }
            i.state = c.isOn(m) == true ? .on : .off
            return isPossible(c, d)
        case #selector(undoStep(_:)): i.title = isTyping ? "Undo" : "Undo" + (m.undoTitle.map { " \($0)" } ?? ""); return isTyping || (isFree && m.undoTitle != nil)
        case #selector(redoStep(_:)): i.title = isTyping ? "Redo" : "Redo" + (m.redoTitle.map { " \($0)" } ?? ""); return isTyping || (isFree && m.redoTitle != nil)
        case #selector(cutClips(_:)): return isTyping || (isFree && (m.stretch != nil || !m.picked.isEmpty))
        case #selector(copyClips(_:)): return isTyping || m.stretch != nil || !m.picked.isEmpty
        case #selector(pasteClips(_:)): return isTyping || (isFree && m.canPaste)
        case #selector(saveProject): i.title = d.keeper.isHome ? "Save…" : "Save"; return !m.showsStart && isFree
        case #selector(saveProjectAs): return !m.showsStart && isFree
        case #selector(bring): return isFree
        case #selector(export): return isFree && m.project.heardLength > 0
        default: return true
        }
    }
}
extension AppDelegate: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        for u in NSDocumentController.shared.recentDocumentURLs { let i = NSMenuItem(title: u.deletingPathExtension().lastPathComponent, action: #selector(openRecent(_:)), keyEquivalent: ""); i.representedObject = u; i.target = self; menu.addItem(i) }
        if menu.items.isEmpty { let i = NSMenuItem(title: "None yet", action: nil, keyEquivalent: ""); i.isEnabled = false; menu.addItem(i) }
    }
}

IconExport.runIfAsked(emblem: .tracks, palette: .sea)
let delegate = AppDelegate()
NSApplication.shared.delegate = delegate
NSApp.setActivationPolicy(.regular)
NSApp.run()
