import AppKit
import AudioCore
import NovrinUI
import UniformTypeIdentifiers

/// A window with one project.
@MainActor final class DocumentWindow: NSObject, NSWindowDelegate {
    let model: AudioModel
    let keeper: Keeper
    let holder = CanvasHolder()
    let window: NSWindow
    var onClose: (DocumentWindow) -> Void = { _ in }
    /// Asks for a place. Tests answer by themselves.
    var askPlace: (NSSavePanel) -> URL? = { $0.runModal() == .OK ? $0.url : nil }
    var askFiles: (NSOpenPanel) -> [URL] = { $0.runModal() == .OK ? $0.urls : [] }
    var ask: (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }
    /// Is this project open in another window?
    var isOpenElsewhere: (URL) -> Bool = { _ in false }
    static let type = UTType("org.novrin.audio.project") ?? UTType(filenameExtension: FileFormat.ending, conformingTo: .package) ?? .package

    init(_ model: AudioModel, _ keeper: Keeper) {
        self.model = model
        self.keeper = keeper
        let actions = DocumentActions()
        window = AppWindow.make(title: "Novrin Audio", minimum: NSSize(width: 1100, height: 660), content: RootView(model: model, keeper: keeper, holder: holder, actions: actions))
        super.init()
        window.delegate = self
        holder.onCommand = { [weak self] c in guard let self, self.window.attachedSheet == nil, c.isPossible(self.model) else { return }; c.run(self.model, self) }
        window.tabbingMode = .disallowed
        actions.save = { [weak self] in Task { await self?.save() } }
        actions.saveAs = { [weak self] in Task { await self?.saveAs() } }
        actions.replace = { [weak self] in Task { await self?.keeper.saveNow(anyway: true) } }
        actions.readAgain = { [weak self] in Task { guard let self else { return }; if let t = await self.keeper.readAgain() { self.alert("The project cannot be opened.", t.text + " What is in the window is still here.") } } }
        actions.bring = { [weak self] in self?.bringFiles() }
        actions.cleanUp = { [weak self] in Task { await self?.cleanUp() } }
        actions.find = { [weak self] in self?.find($0) }
        actions.export = { [weak self] in self?.export($0) }
        named()
    }
    func show(after other: NSWindow? = nil) {
        if let other { window.setFrameOrigin(NSPoint(x: other.frame.minX + 26, y: other.frame.minY - 26)) }
        window.makeKeyAndOrderFront(nil)
        ready()
    }
    func ready() {
        window.contentView?.layoutSubtreeIfNeeded()
        holder.canvas?.fit()
        holder.focus()
    }
    private func named() {
        window.title = keeper.name
        guard !keeper.isHome else { return }
        window.representedURL = keeper.url
        NSDocumentController.shared.noteNewRecentDocumentURL(keeper.url)
    }
    func alert(_ title: String, _ text: String) { let a = NSAlert(); a.messageText = title; a.informativeText = text; _ = ask(a) }

    // MARK: Saving

    /// Text that is still being composed goes into the project first.
    private func endTyping() { if window.firstResponder is NSText { window.makeFirstResponder(nil); holder.focus() } }
    /// False when it is still not done after a while: a disk may not answer.
    private func endRecording() async -> Bool {
        if model.isRecording { model.stopRecording() }
        return await wait { self.model.isRecording || self.model.isTaking }
    }
    var patience = 40.0
    private func wait(_ goesOn: () -> Bool) async -> Bool {
        let end = Date() + patience
        while goesOn(), Date() < end { try? await Task.sleep(for: .milliseconds(10)) }
        return !goesOn()
    }
    @discardableResult func save() async -> Bool {
        endTyping()
        if keeper.isHome { return await saveAs() }
        return await keeper.saveNow()
    }
    @discardableResult func saveAs() async -> Bool {
        endTyping()
        guard await endRecording() else { model.say("Please wait a moment: the disk does not answer yet."); return false }
        model.leaveStart()
        guard model.busy == nil else { model.say("Please wait a moment."); return false }
        let p = NSSavePanel()
        p.allowedContentTypes = [Self.type]
        p.nameFieldStringValue = keeper.name
        p.message = "The project is one file with all its sounds."
        if !keeper.isHome { p.directoryURL = keeper.url.deletingLastPathComponent() }
        guard let url = askPlace(p) else { return false }
        guard !isOpenElsewhere(url) else { alert("“\(url.lastPathComponent)” is open in another window.", "Choose another name, or close that window first."); return false }
        if let t = await keeper.save(as: url) {
            if t.kind != .stopped { alert("The project was not saved there.", t.text + " It is still safe where it was.") }
            return false
        }
        named()
        return true
    }
    /// The user does not want this project. It goes to the Trash when all windows may close, not before.
    private(set) var isUnwanted = false
    func stay() { isUnwanted = false }
    /// The last step before the window goes.
    func leave() async { if isUnwanted { if isEmpty { await keeper.discard() } else { await keeper.throwAway() } } }
    private var isEmpty: Bool { model.project.sounds.isEmpty && model.project.tracks.allSatisfy { $0.clips.isEmpty } && model.found.isEmpty }
    /// True when the window may go: everything is in the project, or the user does not want it. Nothing is thrown away yet.
    func mayClose() async -> Bool {
        isUnwanted = false
        endTyping()
        model.drop()
        model.stop()
        var isDone = await endRecording()
        if let b = model.busy { b.flag.stop(); isDone = await wait { self.model.busy != nil } && isDone }
        if !isDone {
            let a = NSAlert()
            a.messageText = "“\(keeper.name)” is not finished yet."
            a.informativeText = "The disk does not answer, or the work takes long. What was recorded is offered when the project is opened again."
            a.addButton(withTitle: "Cancel")
            a.addButton(withTitle: "Close Anyway").hasDestructiveAction = true
            return ask(a) == .alertSecondButtonReturn
        }
        if keeper.isHome {
            // Nothing was made: nothing is asked
            if isEmpty { isUnwanted = true; return true }
            let a = NSAlert()
            a.messageText = "Save “\(keeper.name)”?"
            a.informativeText = "The project has no place of its own yet. If you do not save it, it goes to the Trash with its recordings."
            a.addButton(withTitle: "Save…")
            a.addButton(withTitle: "Cancel")
            a.addButton(withTitle: "Move to Trash").hasDestructiveAction = true
            window.deminiaturize(nil)
            switch ask(a) {
            case .alertFirstButtonReturn: return await saveAs()
            case .alertThirdButtonReturn: isUnwanted = true; return true
            default: return false
            }
        }
        if await keeper.saveNow() { return true }
        let a = NSAlert()
        a.messageText = "The last changes in “\(keeper.name)” are not saved."
        a.informativeText = (keeper.problem?.text ?? "The disk does not answer.") + " A copy of your changes is kept in the app’s own folder and is offered at the next start."
        a.addButton(withTitle: "Save as New…")
        a.addButton(withTitle: "Cancel")
        a.addButton(withTitle: "Close Anyway").hasDestructiveAction = true
        window.deminiaturize(nil)
        return switch ask(a) { case .alertFirstButtonReturn: await saveAs(); case .alertThirdButtonReturn: true; default: false }
    }
    private var isClosing = false
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !isClosing else { return false }
        isClosing = true
        Task { let ok = await mayClose(); isClosing = false; if ok { await leave(); window.close() } }
        return false
    }
    func windowWillClose(_ notification: Notification) { model.stop(); keeper.finish(); onClose(self) }

    // MARK: Files

    func bringFiles() {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.audio]
        p.allowsMultipleSelection = true
        p.message = "The sounds are copied into the project. Your files stay as they are."
        let urls = askFiles(p)
        if !urls.isEmpty { Task { await model.bring(urls); if model.project.length > 0, model.undoTitle != nil, model.project.sounds.count == urls.count { holder.canvas?.fit() } } }
    }
    func find(_ id: Int) {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.audio]
        p.message = "Choose the file for “\(model.project.sound(id)?.name ?? "")”. It is copied into the project."
        if let u = askFiles(p).first { Task { await model.find(id, u) } }
    }
    func cleanUp() async {
        let gone = model.unused
        guard !gone.isEmpty else { return }
        let size = gone.reduce(0) { $0 + Double($1.length * $1.channels * 4) } / 1e6, a = NSAlert()
        a.messageText = "Move \(gone.count == 1 ? "one sound" : "\(gone.count) sounds") to the Trash?"
        a.informativeText = "No clip uses \(gone.count == 1 ? "it" : "them") (\(gone.prefix(5).map { "“\($0.name)”" }.joined(separator: ", "))\(gone.count > 5 ? ", …" : "")). That frees \(Int(size.rounded(.up))) MB once the Trash is emptied. Undo is not possible after this."
        a.addButton(withTitle: "Move to Trash")
        a.addButton(withTitle: "Cancel")
        guard ask(a) == .alertFirstButtonReturn else { return }
        let old = model.takeOutUnused()
        // Only when the project does without them on the disk too
        guard !old.isEmpty, await keeper.saveNow() else { return }
        let folder = Store.sounds(keeper.url)
        await Recorder.apart { for s in old { let u = folder.appendingPathComponent(s.file); if Bin.put(u) { for e in ["peaks", "place"] { unlink(u.deletingPathExtension().appendingPathExtension(e).path) } } } }
        model.say("Cleaned up.")
    }

    // MARK: Export

    struct Wish { var settings: ExportSettings; var what: What; enum What: Int { case whole, selected, tracks } }
    /// Asks for the place, then writes. Nothing is replaced without a yes.
    func export(_ w: Wish) {
        model.showsExport = false
        Task { await run(w) }
    }
    func run(_ w: Wish) async {
        model.stop()
        guard model.busy == nil, !model.isRecording else { model.say("Please wait a moment."); return }
        let p = model.project, s = w.settings, src = model.box.sources, origins = AudioModel.origins, ids = AudioModel.originIDs
        let range = w.what == .selected ? model.stretch.map { $0.from..<$0.to } : p.heardLength > 0 ? 0..<p.heardLength : nil
        guard let range else { alert("There is nothing to export.", "No clip can be heard."); return }
        let silent = Set(p.tracks.filter { p.isHeard($0) }.flatMap(\.clips).filter { !$0.isOff }.map(\.sound)).filter { !model.box.has($0) }
        if !silent.isEmpty {
            let a = NSAlert()
            a.messageText = silent.count == 1 ? "One sound is missing." : "\(silent.count) sounds are missing."
            a.informativeText = "Their clips would be silent in the export: " + silent.compactMap { p.sound($0)?.name }.sorted().prefix(8).map { "“\($0)”" }.joined(separator: ", ") + "."
            a.addButton(withTitle: "Cancel")
            a.addButton(withTitle: "Export Anyway")
            guard ask(a) == .alertSecondButtonReturn else { return }
        }
        var jobs: [(url: URL, track: Int?, replaces: Bool)] = []
        if w.what == .tracks {
            let o = NSOpenPanel()
            o.canChooseDirectories = true; o.canChooseFiles = false; o.canCreateDirectories = true
            o.prompt = "Export Here"
            o.message = "Each track becomes a file in this folder."
            guard let folder = askFiles(o).first else { return }
            jobs = Exporter.names(p, base: keeper.name, s.kind).map { (folder.appendingPathComponent($0.name), $0.track, false) }
            // Only what the user has seen in the question is replaced
            jobs = await Recorder.apart { [jobs] in jobs.map { ($0.url, $0.track, FileManager.default.fileExists(atPath: $0.url.path)) } }
            let there = jobs.filter(\.replaces)
            if !there.isEmpty {
                let a = NSAlert()
                a.messageText = there.count == 1 ? "“\(there[0].url.lastPathComponent)” is already there." : "\(there.count) of these files are already there."
                a.informativeText = "They would be replaced: " + there.prefix(8).map(\.url.lastPathComponent).joined(separator: ", ")
                a.addButton(withTitle: "Cancel")
                a.addButton(withTitle: "Replace").hasDestructiveAction = true
                guard ask(a) == .alertSecondButtonReturn else { return }
            }
        } else {
            let o = NSSavePanel()
            o.allowedContentTypes = [UTType(filenameExtension: s.kind.rawValue) ?? .audio]
            o.nameFieldStringValue = keeper.name + (w.what == .selected ? " part" : "")
            guard let u = askPlace(o) else { return }
            jobs = [(u, nil, await Recorder.apart { FileManager.default.fileExists(atPath: u.path) })]
        }
        guard !jobs.isEmpty else { return }
        for j in jobs { if let why = await Recorder.apart({ Exporter.refusal(j.url, sources: origins, known: ids) }) { alert("The export did not start.", why); return } }
        let r = await model.work("Exporting") { [jobs] f in
            var all: [Exporter.Outcome] = []
            for (k, j) in jobs.enumerated() { all.append(try Exporter.run(p, src, range, track: j.track, to: j.url, replaces: j.replaces, s) { f.step((Double(k) + $0) / Double(jobs.count)) }) }
            return all
        }
        switch r {
        case .success(let all):
            let o = all[0], loud = all.count == 1 ? o.loudness.map { ", \($0.formatted(.number.precision(.fractionLength(1)))) LUFS" } ?? "" : ""
            model.say((all.count == 1 ? "Exported as “\(jobs[0].url.lastPathComponent)”" : "Exported \(all.count) files") + loud + "." + (o.note.map { " \($0)" } ?? ""))
        case .failure(let e): if (e as? Trouble)?.kind == .stopped { model.say("The export was stopped. Nothing incomplete was left.") } else { alert("The export did not work.", reason(e)) }
        }
    }
}
