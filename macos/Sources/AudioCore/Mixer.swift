import Foundation

/// Where the sound with this number comes from. Nil: it is missing.
public typealias Sources = @Sendable (Int) -> (any SampleSource)?

/// A clip with everything that is needed to play it: its fades, also those that come from its neighbours.
struct Woven {
    let clip: Clip, source: (any SampleSource)?, gain: Float
    var fadeIn = 0, fadeOut = 0, isLineIn = false, isLineOut = false
    /// How much of a fade lies outside of the clip, and what an edge needs besides so that it does not click.
    var done = 0, rest = 0, edgeIn = 0, edgeOut = 0

    static func weave(_ all: [Clip], _ rate: Int, _ sources: Sources) -> [Woven] {
        let clips = all.filter { !$0.isOff }
        var out = clips.map { Woven(clip: $0, source: sources($0.sound), gain: Float(AudioCore.gain($0.gain)), fadeIn: $0.fadeIn, fadeOut: $0.fadeOut, done: $0.fadeInDone, rest: $0.fadeOutRest) }
        let short = rate / 500
        var ends: [Int: [Int]] = [:], starts: [Int: [Int]] = [:], open: [Int] = []
        for (i, c) in clips.enumerated() { ends[c.end, default: []].append(i); starts[c.start, default: []].append(i) }
        /// `b` goes on where `a` stops, as if there were no cut.
        func goesOn(_ a: Clip, _ b: Clip) -> Bool {
            a.sound == b.sound && a.gain == b.gain && a.fadesGoOn(b) && a.loop == b.loop && (a.loop == 0 || a.offset == b.offset) && a.source(a.length) == b.source(0)
        }
        for (i, c) in clips.enumerated() {
            let size = out[i].source?.length ?? .max
            if c.source(0) != 0, !(ends[c.start] ?? []).contains(where: { goesOn(clips[$0], c) }) { if out[i].done > 0 { out[i].edgeIn = min(short, c.length / 2) } else { out[i].fadeIn = max(out[i].fadeIn, min(short, c.length / 2)) } }
            if c.source(c.length - 1) + 1 != size, !(starts[c.end] ?? []).contains(where: { goesOn(c, clips[$0]) }) { if out[i].rest > 0 { out[i].edgeOut = min(short, c.length / 2) } else { out[i].fadeOut = max(out[i].fadeOut, min(short, c.length / 2)) } }
            open.removeAll { clips[$0].end <= c.start }
            for k in open where clips[k].start < c.start && clips[k].end < c.end {
                // Two clips that overlap in part cross over
                let p = clips[k], n = p.end - c.start, same = p.isSamePlace(c)
                if n >= out[i].fadeIn { out[i].fadeIn = n; out[i].done = 0; out[i].edgeIn = 0; out[i].isLineIn = same }
                if n >= out[k].fadeOut { out[k].fadeOut = n; out[k].rest = 0; out[k].edgeOut = 0; out[k].isLineOut = same }
            }
            open.append(i)
        }
        return out
    }
}

extension Clip {
    /// Both play the same place of the same sound at the same time.
    func isSamePlace(_ b: Clip) -> Bool { sound == b.sound && loop == 0 && b.loop == 0 && offset - start == b.offset - b.start && gain == b.gain }
    /// Whether the fades of this one go on in `b`, which begins where this one ends.
    func fadesGoOn(_ b: Clip) -> Bool {
        let isOut = fadeOut > fadeOutRest && fadeOutRest > 0, isIn = fadeIn - fadeInDone > length
        guard isOut || fadeOut == 0, isOut ? b.fadeOut == fadeOut && b.fadeOutRest + b.length == fadeOutRest : b.fadeOut - b.fadeOutRest <= b.length else { return false }
        return isIn ? b.fadeIn == fadeIn && b.fadeInDone == fadeInDone + length : b.fadeIn == 0
    }
}

/// Adds up the clips of one track.
struct ClipReader {
    private let woven: [Woven], seam: Int
    /// The latest end up to each clip, to find where to begin.
    private let reach: [Int]
    private(set) var isBroken = false
    init(_ clips: [Clip], _ rate: Int, _ sources: Sources) {
        woven = Woven.weave(clips, rate, sources)
        seam = rate / 500
        var far = 0
        reach = woven.map { far = max(far, $0.clip.end); return far }
    }
    mutating func read(_ t: Int, _ n: Int, _ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, _ a: UnsafeMutablePointer<Float>, _ b: UnsafeMutablePointer<Float>) {
        l.update(repeating: 0, count: n); r.update(repeating: 0, count: n)
        var lo = 0, hi = woven.count
        while lo < hi { let m = (lo + hi) / 2; if reach[m] > t { hi = m } else { lo = m + 1 } }
        while lo < woven.count, woven[lo].clip.start < t + n {
            let w = woven[lo], c = w.clip
            lo += 1
            guard let s = w.source, c.end > t else { continue }
            var i = max(0, t - c.start)
            let end = min(c.length, t + n - c.start)
            while i < end {
                // Up to the end of the piece that repeats
                let at = c.source(i), k = c.loop > 0 ? min(end - i, c.offset + c.loop - at) : end - i
                if !s.read(at, k, a, b) { isBroken = true }
                if c.loop > 0 { join(c, s, at, k, a, b) }
                let o = c.start + i - t
                if i >= max(w.fadeIn - w.done, w.edgeIn), i + k <= c.length - max(w.fadeOut - w.rest, w.edgeOut) {
                    if w.gain == 1 { for j in 0..<k { l[o + j] += a[j]; r[o + j] += b[j] } } else { for j in 0..<k { l[o + j] += a[j] * w.gain; r[o + j] += b[j] * w.gain } }
                } else {
                    for j in 0..<k {
                        var g = w.gain * Self.fade(w.done + i + j, w.fadeIn, w.isLineIn) * Self.fade(w.rest + c.length - 1 - i - j, w.fadeOut, w.isLineOut)
                        if w.edgeIn > 0 || w.edgeOut > 0 { g *= Self.fade(i + j, w.edgeIn, false) * Self.fade(c.length - 1 - i - j, w.edgeOut, false) }
                        l[o + j] += a[j] * g; r[o + j] += b[j] * g
                    }
                }
                i += k
            }
        }
    }
    @inline(__always) static func fade(_ i: Int, _ n: Int, _ isLine: Bool) -> Float {
        guard i < n else { return 1 }
        let x = (Double(i) + 0.5) / Double(n)
        return Float(isLine ? x : sin(x * .pi / 2))
    }
    /// The end of a round changes over to what comes before its start.
    private mutating func join(_ c: Clip, _ s: any SampleSource, _ at: Int, _ k: Int, _ a: UnsafeMutablePointer<Float>, _ b: UnsafeMutablePointer<Float>) {
        let m = min(seam, c.loop / 2), from = c.offset + c.loop - m, first = max(at, from)
        guard at + k > first else { return }
        let n = at + k - first, d = first - at
        withUnsafeTemporaryAllocation(of: Float.self, capacity: 2 * n) { x in
            let p = x.baseAddress!, q = p + n
            if !s.read(first - c.loop, n, p, q) { isBroken = true }
            for j in 0..<n {
                let g = Float((Double(first - from + j) + 0.5) / Double(m))
                a[d + j] = a[d + j] * (1 - g) + p[j] * g
                b[d + j] = b[d + j] * (1 - g) + q[j] * g
            }
        }
    }
}

/// Volume, line, pan, and whether it is heard. Follows a change within 10 ms.
struct Fader: Equatable {
    var volume = 0.0, line: [Point] = [], pan = 0.0, isOn = true
    init(_ t: Track, isHeard: Bool) { volume = t.volume; line = t.line; pan = t.pan; isOn = isHeard }
    init(volume: Double) { self.volume = volume }
    static let grid = 64
    var isSilent: Bool { !isOn || (line.isEmpty && volume <= -60) }
    private func gain(at t: Int) -> Double { AudioCore.gain(volume + Track.lineDB(line, t)) }
    /// The factors for both sides, for `n` samples from `t` on.
    func fill(_ t: Int, _ n: Int, _ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>) {
        guard isOn else { l.update(repeating: 0, count: n); r.update(repeating: 0, count: n); return }
        let pl = pan > 0 ? cos(pan * .pi / 2) : 1, pr = pan < 0 ? cos(-pan * .pi / 2) : 1
        if line.isEmpty {
            let g = AudioCore.gain(volume)
            l.update(repeating: Float(g * pl), count: n); r.update(repeating: Float(g * pr), count: n)
            return
        }
        var i = 0
        while i < n {
            // Fixed places in the project, so it does not matter how the sound is cut up
            let at = t + i, base = Int((Double(at) / Double(Self.grid)).rounded(.down)) * Self.grid, a = gain(at: base), b = gain(at: base + Self.grid)
            while i < n, t + i < base + Self.grid { let g = a + (b - a) * Double(t + i - base) / Double(Self.grid); l[i] = Float(g * pl); r[i] = Float(g * pr); i += 1 }
        }
    }
}
struct SmoothFader {
    private(set) var now: Fader
    private var left = 0, from: (l: Float, r: Float) = (0, 0), last: (l: Float, r: Float)?
    private let ramp: Int
    init(_ f: Fader, _ rate: Int) { now = f; ramp = rate / 100 }
    mutating func set(_ f: Fader) {
        guard f != now else { return }
        now = f
        // From where it is now, also in the middle of another change. Before the first sound there is nothing to go on from
        if let last { from = last; left = ramp }
    }
    mutating func apply(_ t: Int, _ n: Int, _ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>) {
        withUnsafeTemporaryAllocation(of: Float.self, capacity: 2 * n) { x in
            let a = x.baseAddress!, b = a + n
            now.fill(t, n, a, b)
            if left > 0 { for i in 0..<n where left > 0 { let w = Float(left) / Float(ramp); a[i] += (from.l - a[i]) * w; b[i] += (from.r - b[i]) * w; left -= 1 } }
            if n > 0 { last = (a[n - 1], b[n - 1]) }
            for i in 0..<n { l[i] *= a[i]; r[i] *= b[i] }
        }
    }
}

/// One track from its clips to its fader.
final class TrackRenderer: @unchecked Sendable {
    static let most = 1024
    let id: Int
    /// The project time of the next sample that comes out.
    private(set) var time = 0
    private var clips: ClipReader, stages: [any Stage], fader: SmoothFader
    private let latency: Int
    private let a = UnsafeMutablePointer<Float>.allocate(capacity: TrackRenderer.most), b = UnsafeMutablePointer<Float>.allocate(capacity: TrackRenderer.most)
    var isBroken: Bool { clips.isBroken }

    /// `untilNoise`: only the steps before the noise reduction, to measure the noise.
    init(_ t: Track, _ rate: Int, _ sources: Sources, isHeard: Bool, isBefore: Bool = false, untilNoise: Bool = false, at start: Int, goesOn: () -> Bool = { true }) {
        id = t.id
        clips = ClipReader(t.clips, rate, sources)
        fader = SmoothFader(untilNoise ? Fader(volume: 0) : Fader(t, isHeard: isHeard), rate)
        stages = isBefore ? [] : Self.stages(t.effects, rate, untilNoise: untilNoise)
        latency = stages.reduce(0) { $0 + $1.latency }
        // Warm up: from so far back that nothing earlier matters. Before the project there is only silence
        let memory = stages.reduce(0) { $0 + $1.memory }, from = max(start - memory, min(0, start))
        time = from - latency
        if !stages.isEmpty { skip(to: start, goesOn: goesOn) } else { time = start }
    }
    deinit { a.deallocate(); b.deallocate() }

    static func stages(_ e: Effects, _ rate: Int, untilNoise: Bool = false) -> [any Stage] {
        var s: [any Stage] = []
        if e.lowCut.isOn { s.append(FilterStage.lowCut(e.lowCut, rate)) }
        if e.hum.isOn { s.append(FilterStage.hum(e.hum, rate)) }
        if untilNoise { return s }
        if e.noise.isOn, !e.noise.profile.isEmpty { s.append(NoiseStage(e.noise, rate)) }
        if e.gate.isOn { s.append(GateStage(e.gate, rate)) }
        if e.even.isOn { s.append(EvenStage(e.even, rate)) }
        if e.equaliser.isOn, !FilterStage.bands(e.equaliser, rate).isEmpty { s.append(FilterStage.equaliser(e.equaliser, rate)) }
        if e.compressor.isOn { s.append(CompressorStage(e.compressor, rate)) }
        return s
    }
    func set(_ f: Fader) { fader.set(f) }
    func skip(to t: Int, goesOn: () -> Bool = { true }) {
        withUnsafeTemporaryAllocation(of: Float.self, capacity: 2 * Self.most) { x in
            while time < t, goesOn() { let n = min(Self.most, t - time); raw(n, x.baseAddress!, x.baseAddress! + Self.most) }
        }
    }
    private func raw(_ n: Int, _ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>) {
        var at = time + latency
        clips.read(at, n, l, r, a, b)
        for s in stages { s.process(l, r, n, at: at); at -= s.latency }
        time += n
    }
    func next(_ n: Int, _ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>) {
        var done = 0
        while done < n {
            let k = min(Self.most, n - done), t = time
            raw(k, l + done, r + done)
            fader.apply(t, k, l + done, r + done)
            done += k
        }
    }
}

/// The sum of all tracks, the volume of the master and the limiter.
final class MasterRenderer: @unchecked Sendable {
    let limiter: LimiterStage?
    private var fader: SmoothFader
    var latency: Int { limiter?.latency ?? 0 }
    var memory: Int { limiter?.memory ?? 0 }
    init(_ m: Master, _ rate: Int) { limiter = m.limits ? LimiterStage(ceiling: m.ceiling, rate) : nil; fader = SmoothFader(Fader(volume: m.volume), rate) }
    func set(volume: Double) { fader.set(Fader(volume: volume)) }
    func process(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, _ n: Int, at t: Int) {
        fader.apply(t, n, l, r)
        limiter?.process(l, r, n, at: t)
    }
}

/// Everything from the clips to what is heard. Playback and export both use this and nothing else.
public final class Mixer: @unchecked Sendable {
    public let rate: Int
    /// The project time of the next sample that comes out.
    public private(set) var time: Int
    var tracks: [TrackRenderer] = []
    let master: MasterRenderer
    /// Tracks that take the place of others at a moment of track time.
    private var coming: (time: Int, tracks: [TrackRenderer])?
    private var going: (tracks: [TrackRenderer], left: Int)?
    /// The highest sample of each track in the last call, by the number of the track.
    private(set) var peaks: [(id: Int, l: Float, r: Float)] = []
    private var work: UnsafeMutablePointer<Float>, room = 0
    /// A sound could not be read.
    public var isBroken: Bool { tracks.contains(where: \.isBroken) }
    /// The most the limiter has turned down, in dB.
    public var limited: Double { decibels(Double(master.limiter?.least ?? 1)) }

    /// `boost`: more volume for the master, in dB. `all`: also tracks that are not heard, because that can change while playing. `goesOn`: false when nobody waits for it any more; then it is of no use.
    public init(_ p: Project, _ sources: Sources, at start: Int = 0, isBefore: Bool = false, boost: Double = 0, all: Bool = false, only: Int? = nil, goesOn: @escaping @Sendable () -> Bool = { true }) {
        rate = p.rate
        var m = p.master
        m.volume += boost
        if only != nil { m.limits = false }
        master = MasterRenderer(m, p.rate)
        time = start
        work = .allocate(capacity: 1)
        let from = max(start - master.memory, min(0, start)) - master.latency
        let which = p.tracks.filter { t in only.map { $0 == t.id } ?? (all || p.isHeard(t)) }, heard = which.map { only != nil || p.isHeard($0) }, first = from + master.latency, rate = p.rate
        // Each by itself: the warm-up of many tracks takes long
        let made = Made(which.count)
        DispatchQueue.concurrentPerform(iterations: which.count) { i in made.put(i, TrackRenderer(which[i], rate, sources, isHeard: heard[i], isBefore: isBefore, at: first, goesOn: goesOn)) }
        tracks = made.all
        if master.latency > 0 {
            time = from
            let n = 4096
            withUnsafeTemporaryAllocation(of: Float.self, capacity: 2 * n) { x in while time < start, goesOn() { next(min(n, start - time), x.baseAddress!, x.baseAddress! + n) } }
        }
    }
    deinit { work.deallocate() }
    private final class Made: @unchecked Sendable {
        private let lock = NSLock()
        private var x: [TrackRenderer?]
        init(_ n: Int) { x = Array(repeating: nil, count: n) }
        func put(_ i: Int, _ t: TrackRenderer) { lock.withLock { x[i] = t } }
        var all: [TrackRenderer] { x.compactMap { $0 } }
    }
    /// Volume, pan, mute and solo as in this project, also for tracks that are about to take over.
    func setFaders(_ p: Project) {
        for t in tracks + (coming?.tracks ?? []) { if let x = p.track(t.id) { t.set(Fader(x, isHeard: p.isHeard(x))) } }
        master.set(volume: p.master.volume)
    }

    /// Track time runs ahead of `time` by what the limiter needs.
    var trackTime: Int { time + master.latency }

    public func next(_ n: Int, _ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>) {
        var done = 0
        while done < n {
            var k = min(n - done, 8192)
            if let c = coming { if c.time <= trackTime { change(c) } else { k = min(k, c.time - trackTime) } }
            if let g = going { k = min(k, g.left) }
            piece(k, l + done, r + done)
            done += k
        }
    }
    private func change(_ c: (time: Int, tracks: [TrackRenderer])) {
        coming = nil
        let old = tracks.filter { t in !c.tracks.contains { $0 === t } }
        fresh = Set(c.tracks.filter { t in !tracks.contains { $0 === t } }.map { ObjectIdentifier($0) })
        for t in c.tracks { t.skip(to: trackTime) }
        tracks = c.tracks
        if !old.isEmpty || !fresh.isEmpty { going = (old, rate / 100) }
    }
    /// The new tracks (some may be the old ones) take over when their moment has come.
    func plan(_ new: [TrackRenderer], at t: Int) { coming = (t, new) }
    var isPlanned: Bool { coming != nil || going != nil }

    private func piece(_ n: Int, _ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>) {
        let all = tracks + (going?.tracks ?? [])
        if all.count * 2 * n > room { work.deallocate(); room = all.count * 2 * n; work = .allocate(capacity: room) }
        nonisolated(unsafe) let w = work
        // Each has its own piece of memory; adding up is always in the same order
        if all.count > 1, n >= 2048 { DispatchQueue.concurrentPerform(iterations: all.count) { i in all[i].next(n, w + 2 * i * n, w + (2 * i + 1) * n) } }
        else { for i in all.indices { all[i].next(n, w + 2 * i * n, w + (2 * i + 1) * n) } }
        if let g = going {
            // The new ones come, the old ones go
            let whole = Float(rate / 100), new = tracks.indices.filter { fresh.contains(ObjectIdentifier(tracks[$0])) }
            for j in 0..<n {
                let x = Float(g.left - j) / whole
                for i in new { w[2 * i * n + j] *= 1 - x; w[(2 * i + 1) * n + j] *= 1 - x }
                for i in tracks.count..<all.count { w[2 * i * n + j] *= x; w[(2 * i + 1) * n + j] *= x }
            }
            going = g.left > n ? (g.tracks, g.left - n) : nil
            if going == nil { fresh = [] }
        }
        l.update(repeating: 0, count: n); r.update(repeating: 0, count: n)
        peaks = []
        for i in all.indices {
            let a = w + 2 * i * n, b = a + n
            var pa: Float = 0, pb: Float = 0
            for j in 0..<n { l[j] += a[j]; r[j] += b[j]; pa = max(pa, abs(a[j])); pb = max(pb, abs(b[j])) }
            if i < tracks.count { peaks.append((tracks[i].id, pa, pb)) }
        }
        master.process(l, r, n, at: trackTime)
        time += n
    }
    private var fresh = Set<ObjectIdentifier>()
}

/// Works out things from a project that need its sound.
public enum Listen {
    /// The noise in a stretch of a track, for the noise reduction. Nil when it is too short.
    public static func noise(_ p: Project, track: Int, from a: Int, to b: Int, _ sources: Sources) -> [Double]? {
        guard let t = p.track(track), b > a else { return nil }
        // Half a minute is plenty
        let n = min(b - a, 30 * p.rate), r = TrackRenderer(t, p.rate, sources, isHeard: true, untilNoise: true, at: a)
        var x = [Float](repeating: 0, count: n), y = x
        r.next(n, &x, &y)
        guard !r.isBroken, x.contains(where: { $0 != 0 }) else { return nil }
        return NoiseStage.profile(x, y, p.rate)
    }
    /// The loudness of the whole as it is exported. Nil when stopped or when a sound cannot be read.
    public static func measure(_ p: Project, _ sources: Sources, from a: Int = 0, to b: Int, boost: Double = 0, progress: (Double) -> Bool = { _ in true }) -> (meter: LoudnessMeter, limited: Double)? {
        let m = Mixer(p, sources, at: a, boost: boost), n = 8192
        var meter = LoudnessMeter(p.rate), x = [Float](repeating: 0, count: n), y = x, at = a
        while at < b {
            let k = min(n, b - at)
            m.next(k, &x, &y)
            meter.add(x, y, k)
            at += k
            guard !m.isBroken, progress(Double(at - a) / Double(b - a)) else { return nil }
        }
        return (meter, m.limited)
    }
}
