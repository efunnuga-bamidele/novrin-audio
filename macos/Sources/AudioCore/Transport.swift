import Foundation
import os

/// Where sound goes. In the app the speakers, in tests something invented.
public protocol SoundOutput: AnyObject, Sendable {
    /// `pull` is called from the sound system's own thread: left, right, number of samples, and the clock time (in seconds) when the first of them is heard.
    func start(rate: Int, pull: @escaping @Sendable (UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>, Int, Double) -> Void) throws
    func stop()
}

/// What goes on while playing, for the window.
public struct Heard: Sendable {
    public var time = 0
    public var isPlaying = false
    public var tracks: [Int: (l: Float, r: Float)] = [:]
    public var left: Float = 0, right: Float = 0
    public var shortTerm: Double?, integrated: Double?, truePeak = -Double.infinity
    /// The disk was too slow this many times.
    public var gaps = 0
    public var isBroken = false
    public init() {}
}

/// Plays a project: works out sound ahead of time on a thread of its own and hands it over.
public final class Transport: @unchecked Sendable {
    public struct Plan: Sendable {
        public var project: Project, sources: Sources
        public var from: Int, end: Int?, loops: Range<Int>?
        public var isBefore = false
        /// Beats to be heard before this place, for the count-in.
        public var clicksUntil: Int?
        /// This track is silent, because it is being recorded.
        public var silent: Int?
        /// Goes up when a sound can be read that could not be read before, or is another one.
        public var sounds = 0
        public init(project: Project, sources: @escaping Sources, from: Int) { self.project = project; self.sources = sources; self.from = from }
        var heardProject: Project {
            guard let silent, let i = project.trackIndex(silent) else { return project }
            var p = project
            p.tracks[i].clips = []
            return p
        }
    }
    private struct Mark { var index: Int, time: Int }
    private struct Block { var index: Int, tracks: [Int: (l: Float, r: Float)], left: Float, right: Float, short: Double?, all: Double?, peak: Double }

    /// All that is shared, behind one lock that is held only for moments.
    private struct State {
        var written = 0, read = 0
        /// Which project time the samples of the store have. The store goes on when a repeat jumps back.
        var marks: [Mark] = []
        var blocks: [Block] = []
        var last: (index: Int, clock: Double)?
        var isRunning = false, isDone = false, gaps = 0, isBroken = false
        var plan: Plan?, number = 0
        var error: String?
    }
    private let output: any SoundOutput, ahead: Int
    private let lock = NSLock()
    private var current: Run?
    private var run: Run? { lock.withLock { current } }

    public init(_ output: any SoundOutput, ahead: Int = 7200) { self.output = output; self.ahead = ahead }

    public func play(_ plan: Plan) throws {
        stop()
        let r = Run(plan, ahead)
        lock.withLock { current = r }
        r.start()
        do { try output.start(rate: plan.project.rate, pull: { r.pull($0, $1, $2, $3) }) } catch { stop(); throw error }
    }
    /// Silent when this returns. It waits for no disk: the thread that works out the sound ends by itself.
    public func stop() {
        output.stop()
        run?.end()
    }
    /// The project has changed while playing. Volume, pan, mute and solo follow at once, the rest in about half a second.
    public func change(_ plan: Plan) { run?.change(plan) }
    /// For tests: how much is ready, and whether that is the end.
    var ready: (count: Int, isDone: Bool, isBegun: Bool) { run?.ready ?? (0, false, false) }
    public func heard() -> Heard { run?.heard() ?? Heard() }
    /// The project time that is heard at a time of the clock. Nil before the first sound.
    public func time(atClock c: Double) -> Double? { run?.time(atClock: c) }

    /// The clock used everywhere here, in seconds.
    public static var clock: Double { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9 }

/// From one Play to its Stop, with a store of its own: an old one that still waits for a disk disturbs nobody.
private final class Run: @unchecked Sendable {
    private let state: OSAllocatedUnfairLock<State>
    private let size = 1 << 16, ahead: Int, first: Plan
    private let store: UnsafeMutablePointer<Float>
    /// Prepares what takes long, beside the thread that plays.
    private let desk = DispatchQueue(label: "org.novrin.audio.prepare", qos: .userInitiated)

    init(_ plan: Plan, _ ahead: Int) {
        self.ahead = ahead
        first = plan
        var s = State()
        s.isRunning = true; s.plan = plan
        s.marks = [Mark(index: 0, time: plan.from)]
        state = OSAllocatedUnfairLock(uncheckedState: s)
        store = .allocate(capacity: 2 << 16)
        store.update(repeating: 0, count: 2 << 16)
    }
    deinit { store.deallocate() }
    func start() {
        let t = Thread { [self] in work(first) }
        t.qualityOfService = .userInteractive
        t.stackSize = 4 << 20
        t.name = "Novrin Audio: playing"
        t.start()
    }
    func end() { state.withLockUnchecked { $0.isRunning = false } }
    private var goesOn: Bool { state.withLockUnchecked { $0.isRunning } }
    func change(_ plan: Plan) { state.withLockUnchecked { if $0.isRunning { $0.plan = plan; $0.number += 1 } } }

    // MARK: The sound system's thread

    func pull(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, _ n: Int, _ clock: Double) {
        // It begins only with a full store, so that it does not stumble over its first steps
        let (from, there) = state.withLockUnchecked { ($0.read, $0.isRunning && ($0.read > 0 || $0.isDone || $0.written > ahead) ? min(n, $0.written - $0.read) : 0) }
        let mask = size - 1
        for i in 0..<there { let k = (from + i) & mask; l[i] = store[2 * k]; r[i] = store[2 * k + 1] }
        for i in max(0, there)..<n { l[i] = 0; r[i] = 0 }
        state.withLockUnchecked { s in
            if there > 0 {
                // The sound system stood still, for example because headphones were changed
                if let last = s.last, let rate = s.plan?.project.rate, abs(clock - last.clock - Double(from - last.index) / Double(rate)) > 0.03 { s.gaps += 1 }
                s.last = (from, clock)
                s.read = from + there
            }
            // Nothing is skipped: what comes late is played late
            if there < n, s.isRunning, !s.isDone, s.read > 0 { s.gaps += 1 }
        }
    }

    // MARK: The working thread

    private func work(_ first: Plan) {
        var plan = first, number = 0
        let rate = plan.project.rate
        @Sendable func make(_ p: Plan, _ at: Int) -> Mixer { Mixer(p.heardProject, p.sources, at: at, isBefore: p.isBefore, all: true, goesOn: { [weak self] in self?.goesOn ?? false }) }
        var mixer = make(plan, plan.from), applied = plan
        guard goesOn else { return }
        var meter = LoudnessMeter(rate), click = 0.0
        /// What the desk has ready.
        final class Box: @unchecked Sendable { let lock = NSLock(); var tracks: (at: Int, all: [TrackRenderer], plan: Plan)?; var lap: (number: Int, mixer: Mixer)?; var isBusy = false; var isLapBusy = false }
        let box = Box()
        let n = 512
        var l = [Float](repeating: 0, count: n), r = l
        while true {
            let (isRunning, written, read, newPlan, newNumber) = state.withLockUnchecked { ($0.isRunning, $0.written, $0.read, $0.plan!, $0.number) }
            guard isRunning else { return }
            if newNumber != number {
                number = newNumber
                plan = newPlan
                mixer.setFaders(plan.heardProject)
                box.lock.withLock { box.lap = nil }
            }
            // Tracks that have to be made anew
            if !mixer.isPlanned {
                if let ready = box.lock.withLock({ defer { box.tracks = nil }; return box.tracks }) {
                    let q = plan.heardProject
                    for t in ready.all { if let x = q.track(t.id) { t.set(Fader(x, isHeard: q.isHeard(x))) } }
                    mixer.plan(ready.all, at: max(ready.at, mixer.trackTime))
                    applied = ready.plan
                } else if Self.differs(applied, plan), !box.lock.withLock({ box.isBusy }) {
                    box.lock.withLock { box.isBusy = true }
                    let old = mixer.tracks, was = applied, want = plan, at = mixer.trackTime + rate / 4
                    desk.async {
                        let q = want.heardProject, p = was.heardProject
                        let all = q.tracks.map { t -> TrackRenderer in
                            if let o = p.track(t.id), let k = old.first(where: { $0.id == t.id }), !Self.differs(o, t, was, want) { return k }
                            return TrackRenderer(t, rate, want.sources, isHeard: q.isHeard(t), isBefore: want.isBefore, at: at, goesOn: { [weak self] in self?.goesOn ?? false })
                        }
                        box.lock.withLock { box.tracks = (at, all, want); box.isBusy = false }
                    }
                }
            }
            // The next round of a repeat
            // One that was begun before the last change is of no use
            if let loop = plan.loops, mixer.time <= loop.upperBound, !box.lock.withLock({ if box.lap?.number != number { box.lap = nil }; return box.isLapBusy || box.lap != nil }) {
                box.lock.withLock { box.isLapBusy = true }
                let want = plan, k = number
                desk.async { let m = make(want, loop.lowerBound); box.lock.withLock { box.lap = (k, m); box.isLapBusy = false } }
            }
            guard written - read <= ahead else { Thread.sleep(forTimeInterval: 0.003); continue }
            var k = n
            if let loop = plan.loops, mixer.time < loop.upperBound {
                k = min(k, loop.upperBound - mixer.time)
            } else if plan.loops != nil, let loop = plan.loops, mixer.time == loop.upperBound {
                // A change of the project a moment ago: rather wait shortly than play what is not there any more
                guard let lap = box.lock.withLock({ defer { box.lap = nil }; return box.lap }) else { Thread.sleep(forTimeInterval: 0.002); continue }
                mixer = lap.mixer
                applied = plan
                box.lock.withLock { box.tracks = nil }
                state.withLockUnchecked { $0.marks.append(Mark(index: written, time: loop.lowerBound)) }
                continue
            } else if let end = plan.end {
                guard mixer.time < end else {
                    state.withLockUnchecked { $0.isDone = true }
                    Thread.sleep(forTimeInterval: 0.005)
                    continue
                }
                k = min(k, end - mixer.time)
            }
            let t = mixer.time
            mixer.next(k, &l, &r)
            meter.add(l, r, k)
            var pl: Float = 0, pr: Float = 0
            for i in 0..<k { pl = max(pl, abs(l[i])); pr = max(pr, abs(r[i])) }
            if let until = plan.clicksUntil, t < until {
                let beat = Int(60 / plan.project.beat.tempo * Double(rate)), bar = beat * plan.project.beat.beats
                for i in 0..<k where t + i < until {
                    // Counted back from where the recording starts
                    let to = until - t - i, inBeat = (beat - to % beat) % beat
                    if inBeat < rate / 20 {
                        click = sin(2 * .pi * (to % bar == 0 || (to + inBeat) % bar == 0 ? 1600 : 1000) * Double(inBeat) / Double(rate)) * exp(-Double(inBeat) / Double(rate) * 90) * 0.4
                        l[i] += Float(click); r[i] += Float(click)
                    }
                }
            }
            let mask = size - 1
            for i in 0..<k { let j = (written + i) & mask; store[2 * j] = l[i]; store[2 * j + 1] = r[i] }
            var levels: [Int: (l: Float, r: Float)] = [:]
            for p in mixer.peaks { levels[p.id] = (p.l, p.r) }
            let b = Block(index: written, tracks: levels, left: pl, right: pr, short: meter.shortTerm, all: meter.integrated, peak: meter.truePeakDB), broken = mixer.isBroken
            state.withLockUnchecked { s in
                s.blocks.append(b)
                if s.blocks.count > 200 { s.blocks.removeFirst(100) }
                if s.marks.count > 50 { s.marks.removeFirst(25) }
                s.written += k
                s.isBroken = s.isBroken || broken
            }
        }
    }
    /// Whether tracks have to be made anew, not only their faders set.
    private static func differs(_ a: Plan, _ b: Plan) -> Bool {
        let p = a.heardProject, q = b.heardProject
        guard p.tracks.count == q.tracks.count else { return true }
        return zip(p.tracks, q.tracks).contains { $0.id != $1.id || differs($0, $1, a, b) }
    }
    private static func differs(_ x: Track, _ y: Track, _ a: Plan, _ b: Plan) -> Bool {
        a.sounds != b.sounds || x.clips != y.clips || x.effects != y.effects || (a.isBefore != b.isBefore && x.effects.isAnyOn)
    }

    var ready: (count: Int, isDone: Bool, isBegun: Bool) { state.withLockUnchecked { ($0.written - $0.read, $0.isDone, $0.read > 0) } }

    // MARK: What is heard now

    func heard() -> Heard {
        let now = Transport.clock
        return state.withLockUnchecked { s in
            var h = Heard()
            h.gaps = s.gaps
            h.isBroken = s.isBroken
            guard let last = s.last, let rate = s.plan?.project.rate else { h.time = s.marks.first?.time ?? 0; h.isPlaying = s.isRunning; return h }
            // Between two calls the clock tells how far it is; never further than what was handed over
            let i = max(0, min(last.index + Int((now - last.clock) * Double(rate)), s.read))
            h.isPlaying = s.isRunning && !(s.isDone && s.read == s.written && i >= s.read - 1)
            h.time = Self.time(s.marks, i)
            if let b = s.blocks.last(where: { $0.index <= i }) { h.tracks = b.tracks; h.left = b.left; h.right = b.right; h.shortTerm = b.short; h.integrated = b.all; h.truePeak = b.peak }
            return h
        }
    }
    func time(atClock c: Double) -> Double? {
        state.withLockUnchecked { s in
            guard let last = s.last, let rate = s.plan?.project.rate else { return nil }
            return Double(Self.time(s.marks, last.index)) + (c - last.clock) * Double(rate)
        }
    }
    private static func time(_ marks: [Mark], _ i: Int) -> Int { (marks.last { $0.index <= i } ?? marks.first).map { $0.time + max(0, i - $0.index) } ?? 0 }
}
}
