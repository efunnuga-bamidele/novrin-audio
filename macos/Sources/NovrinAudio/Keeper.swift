import AudioCore
import Foundation
import Observation

/// Keeps one project safe: first a copy of its notes in the app's own folder, then the notes in the project itself.
/// The two have queues of their own: a server that does not answer cannot hold up the copy.
@MainActor @Observable final class Keeper {
    /// Something the user has to decide.
    struct Problem: Equatable { let kind: Trouble.Kind; let text: String }

    private(set) var problem: Problem?
    /// Changes that are not in the project's folder.
    private(set) var hasUnsaved = false
    /// Still in the app's own folder: the user has not chosen a place.
    private(set) var isHome: Bool
    let slot: String
    /// The name before there is one.
    let proposal: String
    private let model: AudioModel
    private let den: Den?
    private let copy: Copy
    private var file: File
    private var timer: Task<Void, Never>?
    /// The first and the last change that are not kept yet.
    private var first: Date?
    private var last = Date()
    private(set) var revision = 0
    private var asked = 0
    /// One save at a time; what came meanwhile goes with the next one.
    private var isSaving = false
    private var again = false
    @ObservationIgnored var pause = 2.0
    @ObservationIgnored var latest = 5.0
    /// How long a disk may take to answer.
    @ObservationIgnored var patience = 10.0

    init(_ model: AudioModel, _ url: URL, _ stamp: Store.Stamp, den: Den?, slot: String = UUID().uuidString, proposal: String = "Untitled", unsaved: Bool = false) {
        self.model = model; self.den = den; self.slot = slot; self.proposal = proposal
        isHome = den?.isOurs(url) ?? false
        file = File(url, stamp)
        copy = Copy(den, slot)
        model.onChange = { [weak self] in self?.changed() }
        model.onRecorded = { [weak self] in self?.now() }
        model.folder = { [weak self] in self?.url ?? url }
        model.recorder.rescue = { [weak den] rate in den.flatMap { d in let u = d.newPlace(); return (try? Store.create(u, Project(rate: rate))) == nil ? nil : u } }
        if unsaved { changed() }
    }
    var url: URL { file.folder.url }
    var name: String { isHome ? proposal : url.deletingPathExtension().lastPathComponent }

    // MARK: By itself

    func changed() {
        hasUnsaved = true
        revision += 1
        last = Date()
        guard first == nil else { return }
        first = last
        // One timer until the save; a new change moves its end but never stops it
        timer = Task { [weak self] in
            while true {
                guard !Task.isCancelled, let self, let first else { return }
                let wait = min(last.addingTimeInterval(pause), first.addingTimeInterval(latest)).timeIntervalSinceNow
                guard wait > 0 else { break }
                try? await Task.sleep(for: .seconds(wait))
            }
            guard !Task.isCancelled else { return }
            self?.now()
        }
    }
    /// Keeps what is there without waiting any longer.
    func now() {
        timer?.cancel()
        first = nil
        guard hasUnsaved else { return }
        keepCopy()
        save()
    }
    private func keepCopy() {
        let p = model.project, n = revision, path = url.path, base = file.base
        copy.queue.async { [weak self, copy] in
            guard let r = copy.keep(p, path, base, n) else { return }
            Task { @MainActor in guard let self else { return }; self.problem = self.problem ?? Problem(kind: r.kind, text: r.text) }
        }
    }
    /// `anyway`: the user has agreed to write over what something else has changed.
    private func save(anyway: Bool = false) {
        // Once something else has changed the project, only the user can decide about it
        guard anyway || problem?.kind != .changedOutside else { return }
        guard !isSaving else { again = true; return }
        isSaving = true
        again = false
        asked += 1
        let p = model.project, n = revision, number = asked, file = file
        file.queue.async { [weak self] in
            let r = file.save(p, anyway: anyway)
            Task { @MainActor in self?.saved(r, n, in: file) }
        }
        Task { [weak self, patience] in
            try? await Task.sleep(for: .seconds(patience))
            guard let self, isSaving, asked == number, self.file === file else { return }
            problem = problem ?? Problem(kind: .slow, text: "“\(name)” does not answer. Your changes are kept safe in the app’s own folder meanwhile.")
        }
    }
    private func saved(_ r: Trouble?, _ n: Int, in f: File) {
        guard f === file else { return }
        isSaving = false
        problem = r.map { Problem(kind: $0.kind, text: $0.text) }
        if r == nil {
            // An older copy is not needed any more; a newer one stays
            copy.queue.async { [copy] in copy.forget(upTo: n) }
            if n == revision { hasUnsaved = false }
            if f.folder.isInTrash { problem = Problem(kind: .gone, text: "“\(name)” is in the Trash. Everything is saved there, but it goes when the Trash is emptied. Put it back in the Finder, or save the project as a new one.") }
        }
        if again, r == nil { save() }
    }

    // MARK: Asked for

    /// Saves now and waits for it, but not forever. True when everything is in the project's folder.
    @discardableResult func saveNow(anyway: Bool = false) async -> Bool {
        timer?.cancel()
        first = nil
        if hasUnsaved || problem != nil {
            keepCopy()
            save(anyway: anyway)
        } else if !(await isThere()) {
            // Without its folder, what is in the window is the only copy of the notes
            hasUnsaved = true
            save()
        }
        let end = Date() + patience
        while isSaving, Date() < end { try? await Task.sleep(for: .milliseconds(10)) }
        return !isSaving && !hasUnsaved && problem == nil
    }
    private func isThere() async -> Bool {
        let file = file, box = Answer()
        file.queue.async { box.put(FileManager.default.fileExists(atPath: file.folder.url.appendingPathComponent("project.json").path)) }
        let end = Date() + patience
        while box.get() == nil, Date() < end { try? await Task.sleep(for: .milliseconds(5)) }
        return box.get() ?? false
    }
    private final class Answer: @unchecked Sendable { private let lock = NSLock(); private var x: Bool?; func put(_ b: Bool) { lock.withLock { x = b } }; func get() -> Bool? { lock.withLock { x } } }

    /// The project with all its sounds at a new place. The old one is given up only when all is there. Nil when it worked.
    func save(as new: URL) async -> Trouble? {
        timer?.cancel()
        first = nil
        keepCopy()
        let p = model.project, n = revision, old = url, home = isHome, extra = model.found.map(\.file), missing = Set(model.missing.keys), open = model.box.sources
        let r = await model.work("Saving “\(new.deletingPathExtension().lastPathComponent)”") { f in try Store.copy(p, from: old, to: new, replaces: true, extra: extra, missing: missing, open: open, progress: f.step) }
        switch r {
        case .failure(let e):
            if hasUnsaved { changed() }
            return e as? Trouble ?? Trouble(.disk, e.localizedDescription)
        case .success(let stamp):
            file = File(new, stamp)
            isHome = den?.isOurs(new) ?? false
            isSaving = false; again = false; problem = nil
            if n == revision { hasUnsaved = false } else { changed() }
            model.moved()
            copy.queue.async { [copy] in copy.forget(upTo: n) }
            if home { await leave(old) }
            return nil
        }
    }
    /// The place in the app's own folder is not needed any more. A recording that is not in the project goes to the Trash, not away.
    private func leave(_ old: URL) async {
        let known = Set(model.project.sounds.map(\.file) + model.found.map(\.file)), den = den
        await Recorder.apart {
            let all = (try? FileManager.default.contentsOfDirectory(atPath: Store.sounds(old).path)) ?? []
            if all.contains(where: { $0.hasPrefix("rec-") && $0.hasSuffix(".caf") && !known.contains($0) }) { Self.trash(old, named: "Novrin Audio, recordings left over") } else { den?.remove(old) }
        }
    }
    /// Nothing was made in it. Should there be a recording all the same, it goes to the Trash.
    func discard() async {
        timer?.cancel()
        guard isHome else { return }
        copy.queue.sync { [copy] in copy.forget(upTo: .max) }
        await leave(url)
    }
    /// The user does not want this project: to the Trash, with a name that can be read.
    func throwAway() async {
        timer?.cancel()
        let old = url
        guard isHome else { return }
        copy.queue.sync { [copy] in copy.forget(upTo: .max) }
        await Recorder.apart { Self.trash(old, named: "Novrin Audio, not saved") }
    }
    nonisolated static func trash(_ u: URL, named name: String) {
        let to = u.deletingLastPathComponent().appendingPathComponent("\(name) \(UUID().uuidString.prefix(4)).\(FileFormat.ending)")
        guard rename(u.path, to.path) == 0 else { return }
        _ = Bin.put(to)
    }

    /// Takes the version in the folder. What was in the window goes.
    func readAgain() async -> Trouble? {
        let u = url
        switch await model.work("Reading the project", { _ in try Store.load(u) }) {
        case .failure(let e): return e as? Trouble ?? Trouble(.disk, e.localizedDescription)
        case .success(let l):
            file = File(u, l.stamp)
            isSaving = false; again = false
            model.replace(l.project, found: l.found)
            timer?.cancel()
            first = nil
            problem = nil
            hasUnsaved = false
            let n = revision
            copy.queue.async { [copy] in copy.forget(upTo: n) }
            return nil
        }
    }
    /// The window closes: what is saved needs no copy any more.
    func finish() {
        timer?.cancel()
        let n = revision, keeps = hasUnsaved
        copy.queue.sync { [copy] in if !keeps { copy.forget(upTo: n) } }
    }

    /// The copy in the app's own folder. Used only on its queue.
    private final class Copy: @unchecked Sendable {
        let queue = DispatchQueue(label: "org.novrin.audio.copy", qos: .userInitiated)
        private let den: Den?, slot: String
        private var newest = -1
        init(_ den: Den?, _ slot: String) { self.den = den; self.slot = slot }
        func keep(_ p: Project, _ path: String, _ base: String, _ n: Int) -> Trouble? {
            guard let den else { return nil }
            guard n >= newest else { return nil }
            do throws(Trouble) { try den.keep(.init(path: path, base: base, project: p), slot); newest = n; return nil }
            catch { return Trouble(.disk, "Your changes could not be kept safe. \(error.text)") }
        }
        func forget(upTo n: Int) { if newest <= n { den?.forget(slot); newest = -1 } }
    }
    /// The project's folder. Saves are done only on its queue.
    private final class File: @unchecked Sendable {
        let queue = DispatchQueue(label: "org.novrin.audio.file", qos: .userInitiated)
        let folder: Folder
        private let lock = NSLock()
        private var stamp: Store.Stamp
        init(_ url: URL, _ stamp: Store.Stamp) { folder = Folder(url); self.stamp = stamp }
        var base: String { lock.withLock { stamp.digest } }
        func save(_ p: Project, anyway: Bool) -> Trouble? {
            do throws(Trouble) { let s = try Store.save(p, in: folder.url, over: anyway ? .anything : .known(lock.withLock { stamp })); lock.withLock { stamp = s }; return nil } catch { return error }
        }
    }
}
