import Darwin
import Foundation

func reason(_ code: Int32 = errno) -> String { String(cString: strerror(code)) }

/// Samples from anywhere. One channel comes on both sides.
public protocol SampleSource: AnyObject, Sendable {
    var length: Int { get }
    /// Outside of the sound there is silence. False when it could not be read.
    func read(_ at: Int, _ n: Int, _ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>) -> Bool
}

/// CAF, 32-bit float, one or two channels, always the same 68 bytes before the samples.
public enum SoundFile {
    static let head = 68
    static func header(rate: Int, channels: Int, bytes: Int?) -> Data {
        var d = Data("caff".utf8)
        func add<T: FixedWidthInteger>(_ n: T) { withUnsafeBytes(of: n.bigEndian) { d.append(contentsOf: $0) } }
        add(UInt16(1)); add(UInt16(0))
        d += Data("desc".utf8); add(Int64(32)); add(Double(rate).bitPattern); d += Data("lpcm".utf8)
        add(UInt32(3))      // float, little end first
        add(UInt32(4 * channels)); add(UInt32(1)); add(UInt32(channels)); add(UInt32(32))
        d += Data("data".utf8); add(Int64(bytes.map { $0 + 4 } ?? -1)); add(UInt32(0))
        return d
    }
    static func write(_ p: UnsafeRawPointer, _ n: Int, to fd: Int32) -> Int32 {
        var done = 0
        while done < n {
            let k = Darwin.write(fd, p + done, n - done)
            if k < 0 { if errno == EINTR { continue }; return errno }
            done += k
        }
        return 0
    }
}

/// Writes a sound that can be read at any moment. Never replaces a file.
public final class SoundWriter {
    private let fd: Int32, channels: Int
    public private(set) var frames = 0
    private var isOpen = true
    public let url: URL

    public init(_ url: URL, rate: Int, channels: Int) throws(Trouble) {
        self.url = url
        self.channels = channels
        fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
        guard fd >= 0 else { isOpen = false; throw Trouble(.disk, "The sound could not be written: \(reason()).") }
        let h = SoundFile.header(rate: rate, channels: channels, bytes: nil)
        let e = h.withUnsafeBytes { SoundFile.write($0.baseAddress!, $0.count, to: fd) }
        if e != 0 { close(fd); isOpen = false; unlink(url.path); throw Trouble(.disk, "The sound could not be written: \(reason(e)).") }
    }
    deinit { if isOpen { close(fd) } }

    /// Interleaved samples.
    public func append(_ p: UnsafePointer<Float>, frames n: Int) throws(Trouble) {
        guard isOpen, n > 0 else { return }
        let e = SoundFile.write(p, n * 4 * channels, to: fd)
        if e != 0 { throw Trouble(.disk, "The sound could not be written: \(reason(e)).") }
        frames += n
    }
    public func sync() { if isOpen { fsync(fd) } }

    /// After an error only whole samples stay, all that reached the disk.
    @discardableResult public func finish() -> Bool {
        guard isOpen else { return true }
        isOpen = false
        var info = stat()
        if fstat(fd, &info) == 0 { frames = max(frames, (Int(info.st_size) - SoundFile.head) / (4 * channels)) }
        var ok = ftruncate(fd, off_t(SoundFile.head + frames * 4 * channels)) == 0
        var size = Int64(frames * 4 * channels + 4).bigEndian
        ok = pwrite(fd, &size, 8, 56) == 8 && ok
        if fcntl(fd, F_FULLFSYNC) != 0, fsync(fd) != 0 { ok = false }
        return close(fd) == 0 && ok
    }
}

/// Reads a sound of ours. The file is held open, so it stays readable when its folder is moved.
public final class SoundReader: SampleSource, @unchecked Sendable {
    public let channels: Int, rate: Int, length: Int
    private let fd: Int32

    public init(_ url: URL) throws(Trouble) {
        // No links and nothing that could make opening wait
        fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Trouble(errno == ENOENT ? .gone : .disk, errno == ENOENT ? "The sound is not in the project any more." : "The sound cannot be opened: \(reason()).") }
        var info = stat(), h = [UInt8](repeating: 0, count: SoundFile.head)
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, pread(fd, &h, h.count, 0) == h.count else { close(fd); throw Trouble(.damaged, "The sound is damaged.") }
        let rate = Int(Double(bitPattern: h[20..<28].reduce(0) { $0 << 8 | UInt64($1) }).clamped(0, 1e6)), channels = Int(h[47])
        guard Limits.rates.contains(rate), (1...2).contains(channels), h[..<56].elementsEqual(SoundFile.header(rate: rate, channels: channels, bytes: nil)[..<56]) else { close(fd); throw Trouble(.damaged, "The sound is damaged or not of this app.") }
        self.rate = rate
        self.channels = channels
        length = min((Int(info.st_size) - SoundFile.head) / (4 * channels), Limits.longest(rate))
    }
    deinit { close(fd) }

    /// Interleaved, as in the file. Gives back how many frames were there, or nil.
    func raw(_ at: Int, _ n: Int, _ p: UnsafeMutablePointer<Float>) -> Int? {
        let want = max(0, min(n, length - at)) * 4 * channels
        var done = 0
        while done < want {
            let k = pread(fd, UnsafeMutableRawPointer(p) + done, want - done, off_t(SoundFile.head + at * 4 * channels + done))
            if k < 0 { if errno == EINTR { continue }; return nil }
            if k == 0 { break }
            done += k
        }
        let all = done / 4
        // Endless and impossible numbers would spoil every filter behind
        for i in 0..<all where !(abs(p[i]) <= 1000) { p[i] = 0 }
        return all / channels
    }
    public func read(_ at: Int, _ n: Int, _ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>) -> Bool {
        let from = max(0, at), skip = min(n, from - at)
        for i in 0..<skip { l[i] = 0; r[i] = 0 }
        let want = max(0, min(n - skip, length - from))
        var got = 0
        if want > 0 {
            if channels == 1 {
                guard let k = raw(from, want, l + skip) else { return false }
                got = k
                (r + skip).update(from: l + skip, count: got)
            } else {
                let ok = withUnsafeTemporaryAllocation(of: Float.self, capacity: want * 2) { b -> Bool in
                    guard let k = raw(from, want, b.baseAddress!) else { return false }
                    got = k
                    for i in 0..<k { l[skip + i] = b[2 * i]; r[skip + i] = b[2 * i + 1] }
                    return true
                }
                if !ok { return false }
            }
        }
        for i in (skip + got)..<max(skip + got, n) { l[i] = 0; r[i] = 0 }
        // The file got shorter while it was open
        return got == want
    }
}
extension Comparable { func clamped(_ a: Self, _ b: Self) -> Self { min(max(self, a), b) } }
extension Double { func clamped(_ a: Double, _ b: Double) -> Double { isNaN ? a : min(max(self, a), b) } }

/// Sound in memory.
public final class Samples: SampleSource, @unchecked Sendable {
    let l: [Float], r: [Float]
    public var length: Int { l.count }
    public init(_ l: [Float], _ r: [Float]? = nil) { self.l = l; self.r = r ?? l }
    public func read(_ at: Int, _ n: Int, _ a: UnsafeMutablePointer<Float>, _ b: UnsafeMutablePointer<Float>) -> Bool {
        for i in 0..<n { let k = at + i, ok = k >= 0 && k < l.count; a[i] = ok ? l[k] : 0; b[i] = ok ? r[k] : 0 }
        return true
    }
}
