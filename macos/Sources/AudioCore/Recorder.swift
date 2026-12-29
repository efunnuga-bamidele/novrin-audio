import CoreGraphics
import Foundation
import Observation

public enum Permission: Equatable, Sendable { case notAsked, given, refused }

public struct InputDevice: Equatable, Sendable, Identifiable {
    public var id: String, name: String, channels: Int
    public init(id: String, name: String, channels: Int) { self.id = id; self.name = name; self.channels = channels }
}
/// What is recorded: from which device, and which one or two of its channels.
public struct InputChoice: Equatable, Sendable, Codable {
    /// Nil: the one that is chosen in macOS.
    public var device: String?, first = 0, isStereo = false
    public init(device: String? = nil, first: Int = 0, isStereo: Bool = false) { self.device = device; self.first = first; self.isStereo = isStereo }
    public var channels: Int { isStereo ? 2 : 1 }
}

/// A piece of sound from a microphone: interleaved, with the time of the clock at which its first sample was heard.
public struct Piece: Sendable {
    public var samples: [Float], channels: Int, rate: Int, clock: Double
    public init(samples: [Float], channels: Int, rate: Int, clock: Double) { self.samples = samples; self.channels = channels; self.rate = rate; self.clock = clock }
    var frames: Int { samples.count / channels }
}

/// Where live sound comes from. In the app the microphone, in tests something invented.
@MainActor public protocol SoundInput: AnyObject {
    var permission: Permission { get }
    func askPermission() async -> Bool
    /// Looking at the list does not open a microphone.
    func devices() -> [InputDevice]
    /// `piece` comes from the sound system's own thread. `ended`: the sound stops by itself, for example because the microphone was pulled out.
    func start(_ choice: InputChoice, piece: @escaping @Sendable (Piece) -> Void, ended: @escaping @MainActor @Sendable () -> Void) throws
    /// Has stopped listening when it returns.
    func stop()
}

/// Where a recording belongs. Lies beside its sound until the project knows it, for after a crash.
public struct Place: Codable, Equatable, Sendable {
    /// The project time of the first sample; can lie before the project. `from`: where the user began.
    public var start: Int, from: Int, track: String
    public init(start: Int, from: Int, track: String) { self.start = start; self.from = from; self.track = track }
    /// Files can come from strangers.
    func isPossible(_ rate: Int) -> Bool { let most = Limits.longest(rate); return (-most...most).contains(start) && (0...most).contains(from) && track.count <= Limits.name }
}

/// Writes one recording. Everything here runs on one queue of its own.
final class RecordingFile: @unchecked Sendable {
    struct State { var frames = 0, last: Float = 0, lastClock = 0.0, firstClock: Double?, endClock = 0.0, failure: String?, free: Int64?, isLow = false
        /// Since when the disk has been busy with the same piece.
        var busySince: Double?
    }
    let url: URL
    private let queue = DispatchQueue(label: "org.novrin.audio.recording", qos: .userInteractive)
    private let rate: Int, channels: Int, writer: SoundWriter, room: Int64
    private var turn: (rate: Int, r: Resampler)?, maker: PeakMaker, peaks = Peaks(), synced = 0, looked = 0, due: Double?
    private let lock = NSLock()
    private var shared = State(), shown = Peaks(), top: Float = 0
    /// Pieces that are not surely on the disk, and how many of them are written.
    private var open: [Piece] = [], written = 0
    var unsafe: [Piece] { lock.withLock { open } }
    var state: State { lock.withLock { shared } }
    /// The highest sample since the last call.
    func level() -> Float { lock.withLock { defer { top = 0 }; return top } }
    var picture: Peaks { lock.withLock { shown } }

    /// Tests hold up the disk here.
    private let before: @Sendable () -> Void

    init(folder: URL, rate: Int, channels: Int, room: Int64, before: @escaping @Sendable () -> Void = {}) throws(Trouble) {
        self.before = before
        url = folder.appendingPathComponent(Project.newSoundName(isRecording: true))
        self.rate = rate
        self.channels = channels
        self.room = room
        writer = try SoundWriter(url, rate: rate, channels: channels)
        maker = PeakMaker(channels: channels)
    }
    func add(_ p: Piece) {
        let most = p.samples.reduce(Float(0)) { max($0, abs($1)) }
        lock.withLock { top = max(top, most.isFinite ? most : 0); shared.lastClock = Transport.clock; open.append(p) }
        queue.async { [self] in write(p) }
    }
    func note(_ place: Place) {
        queue.async { [self] in try? JSONEncoder().encode(place).write(to: url.deletingPathExtension().appendingPathExtension("place"), options: .atomic) }
    }
    private func write(_ p: Piece) {
        lock.withLock { shared.busySince = Transport.clock }
        defer { lock.withLock { shared.busySince = nil; written += 1 } }
        before()
        guard state.failure == nil, p.frames > 0, p.channels == channels else { return }
        do throws(Trouble) {
            // The device stopped for a moment: silence keeps the rest in time
            if let due, p.clock - due > 0.03, p.clock - due < 600 {
                let n = Int((p.clock - due) * Double(p.rate))
                try convert([Float](repeating: 0, count: min(n, 600 * p.rate) * channels), p.rate)
            }
            due = p.clock + Double(p.frames) / Double(p.rate)
            try convert(p.samples.map { abs($0) <= 1000 ? $0 : 0 }, p.rate)
            peaks.add(maker.take(), length: writer.frames)
            if writer.frames - synced > rate { writer.sync(); synced = writer.frames; lock.withLock { open.removeFirst(written); written = 0 } }
            if looked == 0 || writer.frames - looked > 3 * rate {
                looked = writer.frames
                let free = Store.freeSpace(url.deletingLastPathComponent())
                lock.withLock { shared.free = free; shared.isLow = free.map { $0 < room } ?? false }
            }
            lock.withLock { shared.frames = writer.frames; shared.firstClock = shared.firstClock ?? p.clock; shared.endClock = due!; shown = peaks }
        } catch { lock.withLock { shared.failure = error.text } }
    }
    private func convert(_ s: [Float], _ from: Int) throws(Trouble) {
        do {
            if from == rate { try s.withUnsafeBufferPointer { try put($0.baseAddress!, s.count / channels) }; return }
            if turn?.rate != from { try turn?.r.finish(put); turn = (from, Resampler(from: from, to: rate, channels: channels)) }
            try s.withUnsafeBufferPointer { try turn!.r.feed($0.baseAddress!, frames: s.count / channels, put) }
        } catch { throw error as? Trouble ?? Trouble(.disk, error.localizedDescription) }
    }
    private func put(_ p: UnsafePointer<Float>, _ n: Int) throws { try writer.append(p, frames: n); maker.add(p, n) }

    /// As below, but does not wait forever. Nil when the disk does not answer; `late` when it does after all.
    func finish(within s: Double, late: @escaping @Sendable (Int, Peaks) -> Void) async -> (frames: Int, peaks: Peaks)? {
        await withCheckedContinuation { c in
            let once = Once<(frames: Int, peaks: Peaks)>(c)
            Task { let r = await finish(); if !once.give(r) { late(r.frames, r.peaks) } }
            DispatchQueue.global().asyncAfter(deadline: .now() + s) { _ = once.give(nil) }
        }
    }
    /// Finishes the file. What is there stays there, whatever went wrong.
    func finish() async -> (frames: Int, peaks: Peaks) {
        await withCheckedContinuation { c in
            queue.async { [self] in
                if state.failure == nil { try? turn?.r.finish(put) }
                writer.finish()
                maker.finish()
                peaks.add(maker.take(), length: writer.frames)
                if peaks.levels[0].count == (writer.frames + Peaks.step - 1) / Peaks.step { try? peaks.data().write(to: url.deletingPathExtension().appendingPathExtension("peaks"), options: .atomic) }
                c.resume(returning: (writer.frames, peaks))
            }
        }
    }
}

/// The first answer counts.
private final class Once<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var c: CheckedContinuation<T?, Never>?
    init(_ c: CheckedContinuation<T?, Never>) { self.c = c }
    /// False when it came too late.
    func give(_ x: sending T?) -> Bool { guard let c = lock.withLock({ defer { self.c = nil }; return self.c }) else { return false }; c.resume(returning: x); return true }
}

/// The one place that starts and stops the microphone.
@MainActor @Observable public final class Recorder {
    public enum Phase: Equatable, Sendable { case off, asking, opening, on, stopping }
    public enum End: Equatable, Sendable {
        case user, asleep, locked, switched, gone, silent, tooLong, diskFull, stalled, failed(String)
        public var message: String? {
            let kept = "What was recorded until then is kept."
            return switch self {
            case .user: nil
            case .asleep: "Recording stopped because the Mac went to sleep. \(kept)"
            case .locked: "Recording stopped because the screen was locked. \(kept)"
            case .switched: "Recording stopped because another user came to the Mac. \(kept)"
            case .gone: "Recording stopped because the microphone was gone. \(kept)"
            case .silent: "Recording stopped because nothing came from the microphone any more. \(kept)"
            case .tooLong: "Recording stopped after 12 hours, the longest in one go. \(kept)"
            case .diskFull: "Recording stopped because the disk is almost full. \(kept)"
            case .stalled: "Recording stopped because the disk does not answer. \(kept)"
            case .failed(let why): "Recording stopped. \(why) \(kept)"
            }
        }
    }
    public struct Limits: Sendable {
        public var longest = 12 * 3600.0, room: Int64 = 1_000_000_000, silence = 5.0, stall = 10.0, look = Duration.milliseconds(50)
        public init() {}
    }
    /// A finished recording. `start`: the project time of its first sample.
    public struct Take: Sendable {
        public var sound: Sound, peaks: Peaks, start: Int, from: Int, track: Int
        /// How many samples of the project went by meanwhile, when the clocks can be compared.
        public var span: Int?
    }

    public private(set) var phase = Phase.off
    public private(set) var frames = 0
    /// Highest sample since the last look.
    public private(set) var level: Float = 0
    public private(set) var picture = Peaks()
    public private(set) var start: Int?
    public private(set) var track: Int?
    public private(set) var isRefused = false
    public var message: String?

    @ObservationIgnored public let input: any SoundInput
    @ObservationIgnored private let limits: Limits
    @ObservationIgnored private let away: @Sendable () -> End?
    @ObservationIgnored private var file: RecordingFile?
    @ObservationIgnored private var why = End.user
    @ObservationIgnored private var isCalledOff = false
    @ObservationIgnored private var transport: Transport?
    @ObservationIgnored private var from = 0
    @ObservationIgnored private var shift = 0
    @ObservationIgnored private var name = ""
    /// The project time of the first sample, by the clocks alone.
    @ObservationIgnored private var first: Int?
    @ObservationIgnored private var ending: Task<Take?, Never>?
    @ObservationIgnored public var onEnd: (Take?, End) -> Void = { _, _ in }
    /// Makes an empty project on another disk for the end of a recording whose disk does not answer. Runs on a thread of its own.
    @ObservationIgnored public var rescue: @Sendable (_ rate: Int) -> URL? = { _ in nil }
    @ObservationIgnored public var onRescued: (URL) -> Void = { _ in }
    @ObservationIgnored var beforeWrite: @Sendable () -> Void = {}
    /// The disk answered after all: a recording that the project does not know.
    @ObservationIgnored public var onLate: (_ sound: URL, Store.Found) -> Void = { _, _ in }

    public init(_ input: any SoundInput, limits: Limits = Limits(), away: @escaping @Sendable () -> End? = { nil }) { self.input = input; self.limits = limits; self.away = away }

    /// What macOS says about the screen at this moment.
    public nonisolated static func awayNow() -> End? {
        guard let s = CGSessionCopyCurrentDictionary() as? [String: Any] else { return nil }
        if s["CGSSessionScreenIsLocked"] as? Bool == true { return .locked }
        return s[kCGSessionOnConsoleKey as String] as? Bool == false ? .switched : nil
    }

    /// Called only by Record. Opens the microphone, waits for its first sound, then calls `play`, which starts the other tracks.
    /// `shift`: samples by which the recording is moved to an earlier place.
    public func record(into folder: URL, rate: Int, choice: InputChoice, track: Int, name: String, from: Int, shift: Int, transport: Transport, play: @escaping () throws -> Void) async {
        guard phase == .off else { return }
        phase = .asking
        message = nil; isRefused = false; isCalledOff = false
        var allowed = input.permission == .given
        if input.permission == .notAsked { allowed = await input.askPermission() }
        // Meanwhile the user may have changed their mind
        guard !isCalledOff else { phase = .off; return onEnd(nil, .user) }
        func no(_ text: String) { phase = .off; message = text; onEnd(nil, .user) }
        guard allowed else { isRefused = true; return no("macOS does not let Novrin Audio use the microphone. Allow it in System Settings, Privacy & Security, Microphone.") }
        guard away() == nil else { return no("Recording did not start, because the screen was locked or another user was at the Mac.") }
        phase = .opening
        let room = limits.room, before = beforeWrite
        let made = await Self.apart(within: limits.stall, late: { r in if case .success(let f) = r { Task { _ = await f.finish(); Store.removeSound(f.url) } } }) { () -> Result<RecordingFile, Trouble> in
            if let free = Store.freeSpace(folder), free < room { return .failure(Trouble(.disk, "The disk is almost full, so nothing is recorded. Make some room first.")) }
            do throws(Trouble) { return .success(try RecordingFile(folder: folder, rate: rate, channels: choice.channels, room: room, before: before)) } catch { return .failure(error) }
        }
        let file: RecordingFile
        switch made { case nil: return no("The disk does not answer, so nothing is recorded."); case .failure(let t): return no(t.text); case .success(let f): file = f }
        guard !isCalledOff else { discard(file); phase = .off; return onEnd(nil, .user) }
        do { try input.start(choice, piece: { file.add($0) }, ended: { [weak self] in self?.stop(.gone) }) } catch {
            input.stop()
            discard(file)
            return no("Recording could not start. \(error.localizedDescription)")
        }
        self.file = file
        self.transport = transport
        (self.from, self.shift, self.name, self.track) = (from, shift, name, track)
        (frames, level, picture, start, why, first) = (0, 0, Peaks(), nil, .user, nil)
        // The microphone is open from here on, and every way out goes through stop()
        phase = .on
        let end = ContinuousClock.now + .seconds(limits.silence)
        while phase == .on, file.state.firstClock == nil, file.state.failure == nil, ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(5)) }
        guard phase == .on else { return }
        // Without speakers it records all the same
        do { try play() } catch { message = "The other tracks cannot be heard: \(error.localizedDescription)"; self.transport = nil }
        await watch(file)
    }
    private func watch(_ file: RecordingFile) async {
        let began = Transport.clock
        while phase == .on {
            let s = file.state, now = Transport.clock
            frames = s.frames
            level = file.level()
            picture = file.picture
            if first == nil, let c = s.firstClock {
                // While the other tracks are being prepared, the place is only a guess. It is put right with their first sound
                if let t = transport?.time(atClock: c) { first = Int(t.rounded()); begin(first!) } else if start == nil, transport == nil || now - began > 2 { begin(from) }
            }
            if let why = away() { return stop(why) }
            if let why = s.failure { return stop(.failed(why)) }
            if let b = s.busySince, now - b > limits.stall { return stop(.stalled) }
            if s.isLow { return stop(.diskFull) }
            if now - max(s.lastClock, began) > limits.silence { return stop(.silent) }
            if s.endClock - (s.firstClock ?? s.endClock) > limits.longest { return stop(.tooLong) }
            try? await Task.sleep(for: limits.look)
        }
    }
    private func begin(_ t: Int) {
        start = t - shift
        file?.note(Place(start: t - shift, from: from, track: name))
    }
    private func discard(_ f: RecordingFile) { Task { _ = await f.finish(); Store.removeSound(f.url) } }

    /// The microphone is off when this returns. The file is finished a moment later.
    public func stop(_ why: End = .user) {
        if phase == .asking || phase == .opening { isCalledOff = true }
        guard phase == .on, let file else { return }
        self.why = why
        input.stop()
        // As long as the other tracks still play, the clocks can be compared
        let s = file.state
        if first == nil, let c = s.firstClock {
            if let t = transport?.time(atClock: c) { first = Int(t.rounded()); begin(first!) } else if start == nil { begin(from) }
        }
        var span: Int?
        if let t = transport, t.heard().gaps == 0, let a = first, let y = t.time(atClock: s.endClock) { span = Int(y.rounded()) - a }
        let seen = s.endClock
        phase = .stopping
        level = 0
        let start = start ?? from, from = from, track = track ?? 0, name = name
        ending = Task { [self] in
            let place = Place(start: start, from: from, track: name)
            guard let (n, peaks) = await file.finish(within: why == .stalled ? 0.5 : limits.stall, late: { [weak self] n, _ in
                if n > 0 { Task { @MainActor in self?.onLate(file.url, .init(file: file.url.lastPathComponent, length: n, channels: file.channelCount, place: place)) } }
            }) else {
                let saved = await rescue(file, place)
                self.file = nil
                self.transport = nil
                phase = .off
                message = saved == nil ? "The disk does not answer, so recording stopped. Its last seconds could not be kept." : "The disk does not answer, so recording stopped. Its last seconds are kept in a project of their own. The rest is offered when the disk answers again."
                onEnd(nil, .stalled)
                if let saved { onRescued(saved) }
                return nil
            }
            // The last pieces were still on their way to the file when Stop came
            if let x = span { span = x + Int(((file.state.endClock - seen) * Double(file.projectRate)).rounded()) }
            self.file = nil
            self.transport = nil
            phase = .off
            message = why.message ?? message
            guard n > 0 else {
                Store.removeSound(file.url)
                message = "Nothing came from the microphone, so nothing was recorded."
                onEnd(nil, why)
                return nil
            }
            // A difference of more than a hundredth has other reasons than two clocks
            let take = Take(sound: Sound(id: 0, file: file.url.lastPathComponent, name: name, channels: file.channelCount, length: n, isRecording: true), peaks: peaks, start: start, from: from, track: track, span: span.flatMap { abs($0 - n) < n / 100 + 100 ? $0 : nil })
            onEnd(take, why)
            return take
        }
    }
    /// Puts what did not surely reach the disk into a project on another one.
    private func rescue(_ f: RecordingFile, _ p: Place) async -> URL? {
        let all = f.unsafe, make = rescue, rate = f.projectRate, channels = f.channelCount
        guard let first = all.first else { return nil }
        let made = await Self.apart(within: limits.stall) { () -> (URL, RecordingFile)? in make(rate).flatMap { u in (try? RecordingFile(folder: Store.sounds(u), rate: rate, channels: channels, room: 0)).map { (u, $0) } } }
        guard let (u, g) = made ?? nil else { return nil }
        let start = p.start + Int((first.clock - (f.state.firstClock ?? first.clock)) * Double(rate))
        g.note(Place(start: start, from: max(0, start), track: p.track))
        for x in all { g.add(x) }
        guard let r = await g.finish(within: limits.stall, late: { _, _ in }), r.frames > 0, g.state.failure == nil else { return nil }
        return u
    }
    @discardableResult public func settled() async -> Take? { await ending?.value }

    /// As below, but waits only so long. `late` gets what came after that.
    public nonisolated static func apart<T: Sendable>(within s: Double, late: @escaping @Sendable (T) -> Void = { _ in }, _ body: @escaping @Sendable () -> T) async -> T? {
        await withCheckedContinuation { c in
            let once = Once<T>(c), t = Thread { let x = body(); if !once.give(x) { late(x) } }
            t.stackSize = 4 << 20
            t.qualityOfService = .userInitiated
            t.start()
            DispatchQueue.global().asyncAfter(deadline: .now() + s) { _ = once.give(nil) }
        }
    }
    /// Files on a thread of their own: a disk that does not answer holds up nothing else.
    public nonisolated static func apart<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { c in
            let t = Thread { c.resume(returning: body()) }
            t.stackSize = 4 << 20
            t.qualityOfService = .userInitiated
            t.start()
        }
    }
}
extension RecordingFile { var channelCount: Int { channels }; var projectRate: Int { rate } }

/// Brings a recording to the length that the other tracks had meanwhile, when the two devices did not run equally fast.
public enum ClockRepair {
    /// Samples of difference that are worth it: 5 ms.
    public static func isNeeded(_ take: Recorder.Take, rate: Int) -> Bool { take.span.map { abs($0 - take.sound.length) > rate / 200 } ?? false }
    /// Writes a second sound; the first stays.
    public static func run(_ url: URL, to length: Int, into folder: URL) throws(Trouble) -> Importer.Result {
        let s = try SoundReader(url), target = folder.appendingPathComponent(Project.newSoundName()), out = try SoundWriter(target, rate: s.rate, channels: s.channels)
        var ok = false
        defer { if !ok { unlink(target.path) } }
        let turn = Resampler(from: s.length, to: length, channels: s.channels)
        var maker = PeakMaker(channels: s.channels), peaks = Peaks(), b = [Float](repeating: 0, count: 32_768 * s.channels), at = 0
        func put(_ p: UnsafePointer<Float>, _ n: Int) throws { try out.append(p, frames: n); maker.add(p, n) }
        do {
            while at < s.length {
                guard let n = b.withUnsafeMutableBufferPointer({ s.raw(at, 32_768, $0.baseAddress!) }), n > 0 else { throw Trouble(.disk, "The recording cannot be read.") }
                try b.withUnsafeBufferPointer { try turn.feed($0.baseAddress!, frames: n, put) }
                at += n
            }
            try turn.finish(put)
        } catch { throw error as? Trouble ?? Trouble(.disk, error.localizedDescription) }
        guard out.finish() else { throw Trouble(.disk, "The sound could not be written safely.") }
        maker.finish()
        peaks.add(maker.take(), length: out.frames)
        try? peaks.data().write(to: target.deletingPathExtension().appendingPathExtension("peaks"), options: .atomic)
        ok = true
        return .init(sound: Sound(id: 0, file: target.lastPathComponent, name: "", channels: s.channels, length: out.frames), peaks: peaks)
    }
}
