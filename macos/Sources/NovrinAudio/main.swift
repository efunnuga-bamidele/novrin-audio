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
        look = NSApp.observe(\.effectiveAppearance) { [weak self] _, _ in Task { @MainActor in self?.followLook() } }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.documents.forEach { if $0.model.isRecording { $0.model.stopRecording(.asleep) } } } }
        await recover(den, shows: shows)
        isReady = true
        for u in waiting { await open(u, shows: shows) }
        waiting = []
        if documents.isEmpty { await new(shows: shows) }
        if shows { NSApp.activate() }
    }
    /// Projects without a place, and changes that did not get into their project before the app stopped.
    private func recover(_ den: Den, shows: Bool) async {
        let (kept, homes) = await Recorder.apart { (den.left(), den.unsaved()) }
        var open = Set<String>()
        for (slot, k) in kept {
            let url = URL(fileURLWithPath: k.path, isDirectory: true)
            let l = await Recorder.apart { Result { try Store.load(url) } }
            open.insert(url.resolvingSymlinksInPath().path)
            switch l {
            case .success(let l) where l.project == k.project && !den.isOurs(url):
                // It had been saved after all
                den.forget(slot)
            case .success(let l):
                // With the stamp from then: if something else changed the project since, the user is asked
                let d = make(k.project, url, den.isOurs(url) ? l.stamp : Store.Stamp(digest: k.base), slot: slot, unsaved: true, shows: shows)
                d.model.setFound(l.found)
                d.model.say("The app stopped before the last changes were saved. They are here again.")
            case .failure(let e):
                // The notes are here, the folder is not: the project comes back in a new one, without its sounds
                guard let home = await Recorder.apart({ () -> (URL, Store.Stamp)? in let u = den.newPlace(); return (try? Store.create(u, Project(rate: k.project.rate))).map { (u, $0) } }) else { continue }
                let d = make(k.project, home.0, home.1, proposal: url.deletingPathExtension().lastPathComponent, unsaved: true, shows: shows)
                den.forget(slot)
                d.model.say("“\(url.lastPathComponent)” cannot be opened: \(reason(e)) What was kept of it is here, without its sounds.")
            }
        }
        for u in homes where !open.contains(u.resolvingSymlinksInPath().path) {
            guard let l = await Recorder.apart({ try? Store.load(u) }) else { continue }
            if l.project.sounds.isEmpty, l.found.isEmpty, l.project.tracks.allSatisfy({ $0.clips.isEmpty }) { den.remove(u); continue }
            let d = make(l.project, u, l.stamp, shows: shows)
            d.model.setFound(l.found)
            d.model.say("This project was not saved when the app stopped. It is here again.")
        }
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
        switch await Recorder.apart({ Result { try Store.load(url) } }) {
        case .success(let l):
            // Twice asked for in a row
            if let d = document(url) { if shows { d.window.makeKeyAndOrderFront(nil) }; return nil }
            // A window that nobody has used makes room
            let empty = documents.count == 1 && documents[0].model.showsStart ? documents[0] : nil
            make(l.project, url, l.stamp, shows: shows).model.setFound(l.found)
            if let empty { await empty.keeper.throwAway(); empty.window.close() }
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
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !documents.isEmpty else { return .terminateNow }
        guard !isEnding else { return .terminateLater }
        isEnding = true
        Task {
            for d in documents { guard await d.mayClose() else { isEnding = false; NSApp.reply(toApplicationShouldTerminate: false); return } }
            // Only now, when all agreed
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
