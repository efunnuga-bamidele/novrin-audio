import CryptoKit
import Foundation

/// Projects on the disk. Nothing here is called on the window's thread.
public enum Store {
    /// What was in `project.json` when the app last read or wrote it.
    public struct Stamp: Equatable, Sendable {
        public let digest: String
        init(_ data: Data) { digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
        public init(digest: String) { self.digest = digest }
    }
    public enum Over: Sendable { case known(Stamp), anything }
    /// A recording that the project does not know, because the app stopped before.
    public struct Found: Equatable, Sendable, Identifiable {
        public var file: String, length: Int, channels: Int, place: Place?
        public init(file: String, length: Int, channels: Int, place: Place?) { self.file = file; self.length = length; self.channels = channels; self.place = place }
        public var id: String { file }
    }
    public struct Loaded: Sendable { public var project: Project, stamp: Stamp, found: [Found] }

    public static func sounds(_ folder: URL) -> URL { folder.appendingPathComponent("Sounds", isDirectory: true) }
    static func notes(_ folder: URL) -> URL { folder.appendingPathComponent("project.json") }

    public static func freeSpace(_ folder: URL) -> Int64? {
        var s = statfs()
        return statfs(folder.path, &s) == 0 ? Int64(s.f_bavail) * Int64(s.f_bsize) : nil
    }
    /// Only for sounds of our own that never became part of a project.
    public static func removeSound(_ url: URL) { for e in ["caf", "peaks", "place"] { unlink(url.deletingPathExtension().appendingPathExtension(e).path) } }

    // MARK: Reading

    static func bytes(_ url: URL, most: Int) throws(Trouble) -> Data {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Trouble(errno == ENOENT || errno == ENOTDIR ? .gone : .disk, errno == ENOENT ? "“\(url.lastPathComponent)” is not there." : "“\(url.lastPathComponent)” could not be read: \(reason()).") }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw Trouble(.damaged, "“\(url.lastPathComponent)” is not a normal file.") }
        guard info.st_size <= most else { throw Trouble(.damaged, "The file is too big for a project.") }
        var d = Data(count: Int(info.st_size)), done = 0, e: Int32 = 0
        d.withUnsafeMutableBytes { raw in
            while done < raw.count {
                let n = Darwin.read(fd, raw.baseAddress! + done, raw.count - done)
                if n < 0 { if errno == EINTR { continue }; e = errno; return }
                if n == 0 { return }
                done += n
            }
        }
        guard e == 0, done == d.count else { throw Trouble(.disk, "“\(url.lastPathComponent)” could not be read: \(reason(e)).") }
        return d
    }
    public static func load(_ folder: URL) throws(Trouble) -> Loaded {
        var info = stat()
        guard stat(folder.path, &info) == 0 else { throw Trouble(.gone, "“\(folder.lastPathComponent)” is not there.") }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw Trouble(.damaged, "This is not a project of Novrin Audio.") }
        let d = try bytes(notes(folder), most: FileFormat.largest), p = try FileFormat.read(d)
        var found: [Found] = []
        let known = Set(p.sounds.map(\.file)), dir = sounds(folder)
        guard lstat(dir.path, &info) != 0 || info.st_mode & S_IFMT == S_IFDIR else { throw Trouble(.damaged, "The project is damaged: its folder of sounds is something else.") }
        for name in ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted().prefix(20_000) where name.hasPrefix("rec-") && Project.isSoundName(name) && !known.contains(name) && found.count < 50 {
            let url = dir.appendingPathComponent(name)
            guard let s = try? SoundReader(url), s.rate == p.rate, s.length > 0 else { continue }
            let place = (try? bytes(url.deletingPathExtension().appendingPathExtension("place"), most: 10_000)).flatMap { try? JSONDecoder().decode(Place.self, from: $0) }.flatMap { $0.isPossible(p.rate) ? $0 : nil }
            found.append(Found(file: name, length: s.length, channels: s.channels, place: place))
        }
        return Loaded(project: p, stamp: Stamp(d), found: found)
    }

    // MARK: Saving

    /// Writes a file completely, sends it to the disk and reads it back.
    static func put(_ data: Data, _ url: URL) throws(Trouble) {
        func failed(_ code: Int32) -> Trouble { Trouble(.disk, "“\(url.deletingLastPathComponent().lastPathComponent)” could not be saved: \(reason(code)).") }
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw failed(errno) }
        var e = data.withUnsafeBytes { $0.isEmpty ? 0 : SoundFile.write($0.baseAddress!, $0.count, to: fd) }
        if e == 0, fcntl(fd, F_FULLFSYNC) != 0, fsync(fd) != 0 { e = errno }
        if close(fd) != 0, e == 0 { e = errno }
        if e == 0, (try? Data(contentsOf: url)) != data { e = EIO }
        if e != 0 { unlink(url.path); throw failed(e) }
    }
    /// A new, empty project folder. Fails when something is there.
    public static func create(_ folder: URL, _ p: Project) throws(Trouble) -> Stamp {
        guard mkdir(folder.path, 0o755) == 0, mkdir(sounds(folder).path, 0o755) == 0 else { throw Trouble(.disk, "The project could not be made: \(reason()).") }
        let d = try FileFormat.write(p)
        try put(d, notes(folder))
        return Stamp(d)
    }
    /// Swaps in new notes. When something else changed the old ones, they stay.
    @discardableResult public static func save(_ p: Project, in folder: URL, over: Over) throws(Trouble) -> Stamp {
        let d = try FileFormat.write(p), url = notes(folder), name = folder.deletingPathExtension().lastPathComponent
        // Never write what could not be opened again
        guard let again = try? FileFormat.read(d), again == p else { throw Trouble(.damaged, "The project was not saved, because the app could not read it back. This is a mistake in the app.") }
        guard access(folder.path, F_OK) == 0 else { throw Trouble(.gone, "“\(name)” is not where it was. It was deleted, or its disk is gone.") }
        let new = folder.appendingPathComponent(".\(UUID().uuidString).saving")
        try put(d, new)
        defer { unlink(new.path) }
        let changed = Trouble(.changedOutside, "“\(name)” was changed by something else since you opened it. Your work was not saved over it.")
        if case .known(let stamp) = over {
            guard let now = try? bytes(url, most: FileFormat.largest), Stamp(now) == stamp else { throw changed }
            if renamex_np(new.path, url.path, UInt32(RENAME_SWAP)) == 0 {
                // `new` is the old one now. Somebody may have written it in the last moment
                if let old = try? bytes(new, most: FileFormat.largest), Stamp(old) != stamp { _ = renamex_np(new.path, url.path, UInt32(RENAME_SWAP)); throw changed }
                sync(folder)
                return Stamp(d)
            }
            guard errno == ENOTSUP || errno == EINVAL else { throw Trouble(.disk, "“\(name)” could not be saved: \(reason()).") }
        }
        guard rename(new.path, url.path) == 0 else { throw Trouble(.disk, "“\(name)” could not be saved: \(reason()).") }
        sync(folder)
        return Stamp(d)
    }
    private static func sync(_ folder: URL) { let fd = Darwin.open(folder.path, O_RDONLY | O_CLOEXEC); if fd >= 0 { fsync(fd); close(fd) } }

    /// Whether something at this place would be inside a project, also through links.
    static func isInProject(_ place: URL) -> Bool {
        let parent = place.deletingLastPathComponent()
        return (parent.pathComponents + parent.resolvingSymlinksInPath().pathComponents).contains { $0.lowercased().hasSuffix("." + FileFormat.ending) }
    }
    /// Whether there are recordings in the project's folder, known or not, readable or not.
    public static func hasRecordings(_ folder: URL) -> Bool { ((try? FileManager.default.contentsOfDirectory(atPath: sounds(folder).path)) ?? []).contains { $0.hasPrefix("rec-") && $0.hasSuffix(".caf") } }
    /// From the open file, whose name is gone.
    private static func copy(_ r: SoundReader, _ s: Sound, _ to: URL, _ progress: (Double) -> Bool) throws(Trouble) {
        let w = try SoundWriter(to, rate: r.rate, channels: r.channels)
        var b = [Float](repeating: 0, count: 65_536 * r.channels), at = 0
        while at < s.length {
            guard progress(Double(at) / Double(s.length)) else { throw Trouble(.stopped, "Stopped.") }
            guard let n = b.withUnsafeMutableBufferPointer({ r.raw(at, min(65_536, s.length - at), $0.baseAddress!) }), n > 0 else { throw Trouble(.disk, "The sound “\(s.name)” cannot be read any more. Its disk may be gone.") }
            try w.append(b, frames: n)
            at += n
        }
        guard w.finish() else { throw Trouble(.disk, "The sound “\(s.name)” could not be copied completely.") }
    }

    /// A copy of a project with all its sounds at a new place. Under a hidden name until everything is there.
    /// `replaces`: the user has agreed; what is there goes to the Trash. `extra`: recordings that a crash left behind and that the project does not know yet.
    /// `missing`: sounds that the user knows to be missing. Any other one that cannot be copied ends it. `open`: the sounds as the app holds them; they can be read although their folder was deleted.
    public static func copy(_ p: Project, from old: URL, to place: URL, replaces: Bool, extra: [String] = [], missing: Set<Int> = [], open: Sources = { _ in nil }, progress: (Double) -> Bool = { _ in true }) throws(Trouble) -> Stamp {
        let parent = place.deletingLastPathComponent(), hidden = parent.appendingPathComponent(".\(UUID().uuidString).saving"), name = place.deletingPathExtension().lastPathComponent
        // Inside itself it would never end, and a project in a project is lost to the eye
        guard !isInProject(place) else { throw Trouble(.disk, "A project cannot be saved inside another project.") }
        func real(_ u: URL) -> String { u.resolvingSymlinksInPath().path }
        guard real(place) != real(old) else { throw Trouble(.disk, "This is the project itself.") }
        var done = false
        defer { if !done { try? FileManager.default.removeItem(at: hidden) } }
        let need = p.sounds.reduce(Int64(0)) { $0 + Int64($1.length) * 4 * Int64($1.channels) }
        var a = stat(), b = stat()
        if stat(old.path, &a) == 0, stat(parent.path, &b) == 0, a.st_dev != b.st_dev, let free = freeSpace(parent), free < need + 100_000_000 { throw Trouble(.disk, "There is not enough room there. The project needs \(need / 1_000_000) MB.") }
        let stamp = try create(hidden, p)
        var sofar: Int64 = 0
        for s in p.sounds {
            guard progress(need > 0 ? Double(sofar) / Double(need) : 0) else { throw Trouble(.stopped, "Stopped.") }
            let from = sounds(old).appendingPathComponent(s.file), to = sounds(hidden).appendingPathComponent(s.file)
            sofar += Int64(s.length) * 4 * Int64(s.channels)
            guard lstat(from.path, &a) == 0, a.st_mode & S_IFMT == S_IFREG else {
                if let r = open(s.id) as? SoundReader { try copy(r, s, to, progress); continue }
                // What is known to be missing here is missing there
                if missing.contains(s.id) { continue }
                throw Trouble(.gone, "The sound “\(s.name)” cannot be read any more. Its disk may be gone.")
            }
            guard copyfile(from.path, to.path, nil, copyfile_flags_t(COPYFILE_CLONE | COPYFILE_DATA | COPYFILE_EXCL)) == 0 else { throw Trouble(.disk, "The sound “\(s.name)” could not be copied: \(reason()).") }
            let fd = Darwin.open(to.path, O_RDONLY | O_CLOEXEC)
            guard fd >= 0, fstat(fd, &b) == 0, a.st_size == b.st_size, fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0 else { let e = errno; if fd >= 0 { close(fd) }; throw Trouble(.disk, "The sound “\(s.name)” could not be copied completely: \(reason(e)).") }
            close(fd)
            let peaks = from.deletingPathExtension().appendingPathExtension("peaks")
            if access(peaks.path, F_OK) == 0 { _ = copyfile(peaks.path, to.deletingPathExtension().appendingPathExtension("peaks").path, nil, copyfile_flags_t(COPYFILE_CLONE | COPYFILE_DATA | COPYFILE_EXCL)) }
        }
        for f in extra where !p.sounds.contains(where: { $0.file == f }) {
            for e in ["caf", "place"] {
                let from = sounds(old).appendingPathComponent(f).deletingPathExtension().appendingPathExtension(e), to = sounds(hidden).appendingPathComponent(from.lastPathComponent)
                guard lstat(from.path, &a) == 0, a.st_mode & S_IFMT == S_IFREG else {
                    if e == "place" { continue }
                    throw Trouble(.gone, "A recording that was left over cannot be read any more. Its disk may be gone.")
                }
                guard copyfile(from.path, to.path, nil, copyfile_flags_t(COPYFILE_CLONE | COPYFILE_DATA | COPYFILE_EXCL)) == 0 else { throw Trouble(.disk, "A recording that was left over could not be copied: \(reason()).") }
            }
        }
        sync(hidden)
        if renamex_np(hidden.path, place.path, UInt32(RENAME_EXCL)) == 0 { done = true; sync(parent); return stamp }
        let e = errno
        var isThere = lstat(place.path, &a) == 0
        if isThere {
            guard replaces else { throw Trouble(.disk, "“\(place.lastPathComponent)” is already there.") }
            // First out of the way under a name that can be read, then to the Trash
            var aside = parent.appendingPathComponent("\(name) (replaced).\(FileFormat.ending)"), k = 2
            while lstat(aside.path, &a) == 0 { aside = parent.appendingPathComponent("\(name) (replaced \(k)).\(FileFormat.ending)"); k += 1 }
            guard rename(place.path, aside.path) == 0 else { throw Trouble(.disk, "“\(place.lastPathComponent)” could not be replaced: \(reason()).") }
            guard rename(hidden.path, place.path) == 0 else { let e = errno; rename(aside.path, place.path); throw Trouble(.disk, "The project could not be saved: \(reason(e)).") }
            done = true
            sync(parent)
            _ = Bin.put(aside)
            return stamp
        }
        // Some servers do not know the careful way
        isThere = access(place.path, F_OK) == 0
        guard e == ENOTSUP || e == EINVAL, !isThere, rename(hidden.path, place.path) == 0 else { throw Trouble(.disk, "The project could not be saved: \(reason(e)).") }
        done = true
        sync(parent)
        return stamp
    }
}

/// Where things go that the user does not want any more. Tests put them somewhere else than into the user's Trash.
public enum Bin {
    public nonisolated(unsafe) static var put: @Sendable (URL) -> Bool = { (try? FileManager.default.trashItem(at: $0, resultingItemURL: nil)) != nil }
}

/// Follows a project folder when it is moved or renamed while it is open.
public final class Folder: @unchecked Sendable {
    private let fd: Int32, first: URL
    public init(_ url: URL) { first = url; fd = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
    deinit { if fd >= 0 { close(fd) } }
    /// Where it is now.
    public var url: URL {
        var b = [CChar](repeating: 0, count: Int(MAXPATHLEN) + 1), info = stat()
        guard fd >= 0, fstat(fd, &info) == 0, info.st_nlink > 0, fcntl(fd, F_GETPATH, &b) == 0 else { return first }
        return URL(fileURLWithPath: String(decoding: b.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self), isDirectory: true)
    }
    public var isInTrash: Bool { url.pathComponents.contains { $0 == ".Trash" || $0 == ".Trashes" } }
}

/// The sounds of an open project, by their number.
public final class SoundBox: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [Int: SoundReader] = [:]
    public init() {}
    public var sources: Sources { { [self] id in lock.withLock { all[id] } } }
    /// Opens a sound. Gives back why it cannot be used, or nil.
    @discardableResult public func open(_ s: Sound, in folder: URL, rate: Int) -> String? {
        do throws(Trouble) {
            let r = try SoundReader(Store.sounds(folder).appendingPathComponent(s.file))
            guard r.rate == rate, r.channels == s.channels else { return "It is damaged." }
            guard r.length >= s.length else { return "It is shorter than it was." }
            lock.withLock { all[s.id] = r }
            return nil
        } catch { return error.text }
    }
    public func has(_ id: Int) -> Bool { lock.withLock { all[id] != nil } }
}

/// The app's own folder: projects that are not saved yet, and copies of the notes of open ones, for after a crash.
public final class Den: @unchecked Sendable {
    public struct Kept: Codable, Sendable {
        public var path: String, base: String, project: Project
        public init(path: String, base: String, project: Project) { self.path = path; self.base = base; self.project = project }
    }
    public let folder: URL
    private let lock: Int32
    var projects: URL { folder.appendingPathComponent("Projects", isDirectory: true) }
    private var safety: URL { folder.appendingPathComponent("Safety", isDirectory: true) }

    /// Nil when another copy of the app uses the folder.
    public init?(_ folder: URL) {
        self.folder = folder
        for f in ["Projects", "Safety"] { try? FileManager.default.createDirectory(at: folder.appendingPathComponent(f), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
        lock = Darwin.open(folder.appendingPathComponent("in use").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard lock >= 0, flock(lock, LOCK_EX | LOCK_NB) == 0 else { if lock >= 0 { close(lock) }; return nil }
    }
    deinit { close(lock) }

    public func newPlace() -> URL { projects.appendingPathComponent(UUID().uuidString + "." + FileFormat.ending, isDirectory: true) }
    public func isOurs(_ url: URL) -> Bool { url.deletingLastPathComponent().resolvingSymlinksInPath().path == projects.resolvingSymlinksInPath().path }
    /// Projects that were not saved when the app stopped.
    public func unsaved() -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: projects, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []).filter { $0.pathExtension == FileFormat.ending }
            .sorted { ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) < ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
    }
    /// The project is safe elsewhere, or there was nothing in it.
    public func remove(_ url: URL) { if isOurs(url) { try? FileManager.default.removeItem(at: url) } }

    public func keep(_ k: Kept, _ slot: String) throws(Trouble) {
        let e = JSONEncoder()
        guard let d = try? e.encode(k) else { throw Trouble(.damaged, "The project could not be written down.") }
        let new = safety.appendingPathComponent(".\(UUID().uuidString)"), url = safety.appendingPathComponent(slot + ".json")
        try Store.put(d, new)
        guard rename(new.path, url.path) == 0 else { unlink(new.path); throw Trouble(.disk, "The project could not be kept safe: \(reason()).") }
    }
    public func forget(_ slot: String) { unlink(safety.appendingPathComponent(slot + ".json").path) }
    /// Copies that were not needed any more are gone, so whatever is here was not saved. Unreadable ones stay under another name.
    public func left() -> [(slot: String, kept: Kept)] {
        var out: [(String, Kept)] = []
        for u in (try? FileManager.default.contentsOfDirectory(at: safety, includingPropertiesForKeys: nil)) ?? [] where u.pathExtension == "json" {
            let slot = u.deletingPathExtension().lastPathComponent
            if let d = try? Data(contentsOf: u), let k = try? JSONDecoder().decode(Kept.self, from: d), k.project.problem == nil { out.append((slot, k)) } else { try? FileManager.default.moveItem(at: u, to: u.deletingPathExtension().appendingPathExtension("unreadable")) }
        }
        return out
    }
}
