import Foundation

extension Track {
    /// The volume line at a place, in dB. 0 when there is none.
    public func lineDB(at t: Int) -> Double { Self.lineDB(line, t) }
    static func lineDB(_ line: [Point], _ t: Int) -> Double {
        guard let first = line.first, let last = line.last else { return 0 }
        if t <= first.at { return first.db }
        if t >= last.at { return last.db }
        var lo = 0, hi = line.count - 1
        while hi - lo > 1 { let m = (lo + hi) / 2; if line[m].at <= t { lo = m } else { hi = m } }
        let a = line[lo], b = line[hi]
        return a.db + (b.db - a.db) * (Double(t - a.at) / Double(b.at - a.at))
    }
    mutating func sort() { clips.sort { $0.start != $1.start ? $0.start < $1.start : $0.id < $1.id } }

    /// Cuts every chosen clip that lies over this place in two. The new right halves get the numbers from `next` on.
    @discardableResult mutating func split(at t: Int, only: Set<Int>? = nil, next: inout Int) -> [Int] {
        var new: [Clip] = [], swapped: [Int] = []
        let over = clips.indices.filter { !clips[$0].isOff && clips[$0].start < t && t < clips[$0].end }
        var chosen = only
        if over.count > 1, over.contains(where: { only?.contains(clips[$0].id) ?? true }) {
            swapped = settle(over, t)
            // All that is heard there, or the pieces would cross over with what lies beside them
            chosen?.formUnion(over.map { clips[$0].id })
        }
        for i in clips.indices where clips[i].start < t && t < clips[i].end && (chosen?.contains(clips[i].id) ?? true) {
            let k = t - clips[i].start
            var right = clips[i]
            right.id = next
            next += 1
            right.start = t
            right.length -= k
            if right.loop > 0 { right.phase = (right.phase + k) % right.loop } else { right.offset += k }
            // Each fade goes on over the cut, as if there were none
            if right.fadeIn - right.fadeInDone > k { right.fadeInDone += k } else { right.fadeIn = 0; right.fadeInDone = 0 }
            if clips[i].fadeOut - clips[i].fadeOutRest > right.length { clips[i].fadeOutRest += right.length } else { clips[i].fadeOut = 0; clips[i].fadeOutRest = 0 }
            clips[i].length = k
            new.append(right)
        }
        clips += new
        sort()
        return new.map(\.id) + swapped
    }
    /// Clips that cross over here get the fades that they have there from each other, because the pieces would not overlap in the same way any more.
    private mutating func settle(_ over: [Int], _ t: Int) -> [Int] {
        for i in over {
            for j in over where clips[i].start < clips[j].start && clips[i].end < clips[j].end {
                let a = clips[i], b = clips[j], n = a.end - b.start
                guard n >= a.fadeOut, n >= b.fadeIn else {
                    if n >= a.fadeOut { clips[i].fadeOut = n; clips[i].fadeOutRest = 0 }
                    if n >= b.fadeIn { clips[j].fadeIn = n; clips[j].fadeInDone = 0 }
                    continue
                }
                if over.count == 2, a.isSamePlace(b) {
                    // Both play the same: one ends here, and the other one begins
                    clips[i].length = t - a.start; clips[i].fadeOut = 0; clips[i].fadeOutRest = 0
                    clips[j].offset += t - b.start; clips[j].length -= t - b.start; clips[j].start = t; clips[j].fadeIn = 0; clips[j].fadeInDone = 0
                    return [b.id]
                }
                clips[i].fadeOut = n; clips[i].fadeOutRest = 0
                clips[j].fadeIn = n; clips[j].fadeInDone = 0
            }
        }
        return []
    }
    /// Takes the time from `a` to `b` out of the line; what is behind it moves up.
    mutating func closeLine(_ a: Int, _ b: Int) {
        guard !line.isEmpty else { return }
        let va = lineDB(at: a), vb = lineDB(at: b)
        var l = line.filter { $0.at < a }
        let after = line.filter { $0.at >= b }.map { Point($0.at - (b - a), $0.db) }
        // The last point must not vanish: without one the line is at 0
        if va != vb || l.last?.db != va || (after.first?.db ?? va) != va {
            l.append(Point(a, va))
            if va != vb { l.append(Point(a + 1, vb)) }
        }
        line = l + after.filter { $0.at > l.last?.at ?? -1 }
    }
}

/// Clips on their way: copied, with the track they came from counted from the uppermost.
public struct Copied: Equatable, Sendable {
    public var clips: [(row: Int, clip: Clip)]
    public static func == (a: Copied, b: Copied) -> Bool { a.clips.map(\.row) == b.clips.map(\.row) && a.clips.map(\.clip) == b.clips.map(\.clip) }
}

extension Project {
    public mutating func change(clip id: Int, _ f: (inout Clip) -> Void) {
        for t in tracks.indices { if let i = tracks[t].clips.firstIndex(where: { $0.id == id }) { f(&tracks[t].clips[i]); tracks[t].sort(); return } }
    }
    @discardableResult public mutating func addTrack(_ name: String? = nil, at place: Int? = nil) -> Int {
        let n = nextID, used = Set(tracks.map(\.colour))
        var t = Track(id: n, name: name ?? "Track \(tracks.count + 1)")
        t.colour = (0..<8).first { !used.contains($0) } ?? tracks.count % 8
        tracks.insert(t, at: min(place ?? tracks.count, tracks.count))
        return n
    }
    /// Puts a whole sound on a track. Gives back the clip.
    @discardableResult public mutating func place(_ sound: Sound, on track: Int, at start: Int) -> Int? {
        guard let t = trackIndex(track), sound.length > 0 else { return nil }
        let n = nextID
        tracks[t].clips.append(Clip(id: n, sound: sound.id, name: sound.name, start: max(0, start), length: sound.length))
        tracks[t].sort()
        return n
    }

    // MARK: Cutting

    @discardableResult public mutating func split(at t: Int, clips: Set<Int>? = nil, tracks which: Set<Int>? = nil) -> [Int] {
        var n = nextID, new: [Int] = []
        for i in tracks.indices where which?.contains(tracks[i].id) ?? true { new += tracks[i].split(at: t, only: clips, next: &n) }
        return new
    }
    public mutating func delete(clips: Set<Int>) { for i in tracks.indices { tracks[i].clips.removeAll { clips.contains($0.id) } } }

    /// Takes clips out and closes the time in which nothing else lies on their track.
    public mutating func deleteClosing(_ ids: Set<Int>) {
        for i in tracks.indices {
            var gone: [(Int, Int)] = []
            for c in tracks[i].clips where ids.contains(c.id) { if let l = gone.last, c.start <= l.1 { gone[gone.count - 1].1 = max(l.1, c.end) } else { gone.append((c.start, c.end)) } }
            guard !gone.isEmpty else { continue }
            tracks[i].clips.removeAll { ids.contains($0.id) }
            var free: [(Int, Int)] = []
            for (a, b) in gone {
                var at = a
                for c in tracks[i].clips where c.end > a && c.start < b { if c.start > at { free.append((at, c.start)) }; at = max(at, c.end) }
                if at < b { free.append((at, b)) }
            }
            cut(free, tracks: [tracks[i].id], closes: true)
        }
    }
    /// Takes a stretch of time out of some tracks, or of all of them. With `closes`, what is behind it moves up.
    public mutating func cut(_ a: Int, _ b: Int, tracks which: Set<Int>? = nil, closes: Bool) { cut([(a, b)], tracks: which, closes: closes) }
    /// The stretches are in order and do not touch.
    public mutating func cut(_ all: [(Int, Int)], tracks which: Set<Int>? = nil, closes: Bool) {
        var n = nextID
        for (a, b) in all.reversed() where b > a {
            for i in tracks.indices where which?.contains(tracks[i].id) ?? true {
                tracks[i].split(at: a, next: &n)
                tracks[i].split(at: b, next: &n)
                tracks[i].clips.removeAll { $0.start >= a && $0.end <= b }
                if closes {
                    for k in tracks[i].clips.indices where tracks[i].clips[k].start >= b { tracks[i].clips[k].start -= b - a }
                    tracks[i].closeLine(a, b)
                }
            }
            if closes, which == nil {
                for k in markers.indices where markers[k].at > a { markers[k].at = max(a, markers[k].at - (b - a)) }
            }
        }
        if closes, which == nil { markers.sort { $0.at < $1.at } }
    }
    /// Makes room of `n` samples on all tracks.
    public mutating func insertSilence(_ n: Int, at t: Int) {
        split(at: t)
        for i in tracks.indices {
            for k in tracks[i].clips.indices where tracks[i].clips[k].start >= t { tracks[i].clips[k].start += n }
            let line = tracks[i].line, v = tracks[i].lineDB(at: t)
            for k in line.indices where line[k].at >= t { tracks[i].line[k].at += n }
            // The slope stops for the silence, and goes on behind it from the same height
            if let first = line.first, let last = line.last, first.at < t, last.at >= t, n > 0 {
                tracks[i].line.append(Point(t, v))
                if !line.contains(where: { $0.at == t }) { tracks[i].line.append(Point(t + n, v)) }
                tracks[i].line.sort { $0.at < $1.at }
            }
        }
        for k in markers.indices where markers[k].at >= t { markers[k].at += n }
    }

    // MARK: Moving

    /// Moves clips in time and to other tracks. All keep their distance, so all stop when the first one reaches an end.
    public mutating func move(_ ids: Set<Int>, by dt: Int, rows: Int = 0) {
        var first = Int.max, last = 0, top = Int.max, bottom = 0
        for (r, t) in tracks.enumerated() { for c in t.clips where ids.contains(c.id) { first = min(first, c.start); last = max(last, c.end); top = min(top, r); bottom = max(bottom, r) } }
        guard first < .max else { return }
        let d = min(max(dt, -first), Limits.longest(rate) - last), rows = min(max(rows, -top), tracks.count - 1 - bottom)
        var moving: [(Int, Clip)] = []
        for r in tracks.indices {
            for var c in tracks[r].clips where ids.contains(c.id) { c.start += d; moving.append((r + rows, c)) }
            tracks[r].clips.removeAll { ids.contains($0.id) }
        }
        for (r, c) in moving { tracks[r].clips.append(c) }
        for r in tracks.indices { tracks[r].sort() }
    }
    /// How far an edge can go.
    public func trimRange(_ c: Clip, start: Bool) -> ClosedRange<Int> {
        let size = sound(c.sound)?.length ?? c.offset + c.length
        if start { return (c.loop > 0 ? 0 : max(0, c.start - c.offset))...(c.end - 1) }
        return (c.start + 1)...(c.loop > 0 ? Limits.longest(rate) : min(Limits.longest(rate), c.start + size - c.offset))
    }
    public mutating func trim(_ id: Int, start: Bool, to place: Int) {
        guard let c = clip(id) else { return }
        let r = trimRange(c, start: start), t = min(max(place, r.lowerBound), r.upperBound)
        change(clip: id) { c in
            if start {
                let k = t - c.start
                if c.loop > 0 { c.phase = ((c.phase + k) % c.loop + c.loop) % c.loop } else { c.offset += k }
                c.start = t
                c.length -= k
            } else { c.length = t - c.start }
            c.shortenFades()
        }
    }
    /// The clip repeats: twice at first, then as far as its end is pulled.
    public mutating func setLoop(_ id: Int, _ on: Bool) {
        let shortest = Limits.shortestLoop(rate), longest = Limits.longest(rate)
        change(clip: id) { c in
            if on, c.loop == 0, c.length >= shortest { c.loop = c.length; c.length = min(c.length * 2, longest - c.start) }
            else if !on, c.loop > 0 {
                c.offset += c.phase
                c.length = min(c.length, c.loop - c.phase)
                c.loop = 0
                c.phase = 0
                c.shortenFades()
            }
        }
    }

    // MARK: Copying

    public func copy(_ ids: Set<Int>) -> Copied? {
        var all: [(row: Int, clip: Clip)] = []
        for (r, t) in tracks.enumerated() { for c in t.clips where ids.contains(c.id) { all.append((r, c)) } }
        guard let top = all.map(\.row).min(), let first = all.map(\.clip.start).min() else { return nil }
        return Copied(clips: all.map { x in var c = x.clip; c.start -= first; return (x.row - top, c) })
    }
    /// Gives back the new clips. Tracks that are missing are added.
    @discardableResult public mutating func paste(_ c: Copied, at t: Int, track: Int) -> Set<Int> {
        guard let top = trackIndex(track) else { return [] }
        var n = nextID, new = Set<Int>()
        for (row, var clip) in c.clips where sound(clip.sound) != nil {
            while top + row >= tracks.count, tracks.count < Limits.tracks { addTrack(); n = max(n, nextID) }
            guard top + row < tracks.count else { continue }
            clip.id = n
            clip.start += t
            new.insert(n)
            n += 1
            tracks[top + row].clips.append(clip)
        }
        for r in tracks.indices { tracks[r].sort() }
        return new
    }
    /// Right behind the originals.
    @discardableResult public mutating func duplicate(_ ids: Set<Int>) -> Set<Int> {
        guard let c = copy(ids), let row = tracks.firstIndex(where: { $0.clips.contains { ids.contains($0.id) } }) else { return [] }
        let all = tracks.flatMap(\.clips).filter { ids.contains($0.id) }
        return paste(c, at: all.map(\.end).max()!, track: tracks[row].id)
    }

    // MARK: Takes

    /// Makes room for a new take: what is heard there is split and switched off.
    public mutating func makeRoom(_ a: Int, _ b: Int, on track: Int, except: Int? = nil) {
        guard let i = trackIndex(track), b > a else { return }
        var n = nextID
        let heard = Set(tracks[i].clips.filter { !$0.isOff && $0.id != except }.map(\.id))
        let more = Set(tracks[i].split(at: a, only: heard, next: &n)), all = heard.union(more)
        let last = Set(tracks[i].split(at: b, only: all, next: &n))
        for k in tracks[i].clips.indices where all.union(last).contains(tracks[i].clips[k].id) && tracks[i].clips[k].start >= a && tracks[i].clips[k].end <= b { tracks[i].clips[k].isOff = true }
    }
    /// This take is heard, and what was heard in its place is not.
    public mutating func use(take id: Int) {
        guard let c = clip(id), let t = track(ofClip: id) else { return }
        makeRoom(c.start, c.end, on: t.id, except: id)
        change(clip: id) { $0.isOff = false }
    }

    // MARK: Volume line

    /// Adds a point, or moves the one that is there.
    public mutating func setPoint(_ track: Int, at t: Int, db: Double) {
        guard let i = trackIndex(track) else { return }
        let p = Point(min(max(0, t), Limits.longest(rate)), db.clamped(Limits.volume.lowerBound, Limits.volume.upperBound))
        tracks[i].line.removeAll { $0.at == p.at }
        tracks[i].line.append(p)
        tracks[i].line.sort { $0.at < $1.at }
    }
    /// A stretch gets louder or quieter by an amount, with short slopes at both ends.
    public mutating func changeVolume(_ track: Int, _ a: Int, _ b: Int, by db: Double) {
        guard let i = trackIndex(track), b > a else { return }
        let t = tracks[i], slope = min(rate / 20, (b - a) / 4), inner = t.line.filter { $0.at > a + slope && $0.at < b - slope }
        let points = [Point(a, t.lineDB(at: a)), Point(a + slope, t.lineDB(at: a + slope) + db)] + inner.map { Point($0.at, $0.db + db) } + [Point(b - slope, t.lineDB(at: b - slope) + db), Point(b, t.lineDB(at: b))]
        tracks[i].line.removeAll { $0.at >= a && $0.at <= b }
        for p in points { setPoint(track, at: p.at, db: p.db) }
    }
}
