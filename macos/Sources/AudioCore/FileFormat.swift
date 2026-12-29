import Foundation

/// `project.json`. Reading is strict: see docs/design.md.
public enum FileFormat {
    public static let name = "novrin-audio", version = 1, ending = "naudio", largest = 64 << 20

    public static func write(_ p: Project) throws(Trouble) -> Data {
        if let why = p.problem { throw Trouble(.damaged, "The project was not saved, because something in it is wrong: \(why)") }
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        do { return try e.encode(p) } catch { throw Trouble(.damaged, "The project could not be written down.") }
    }

    public static func read(_ data: Data) throws(Trouble) -> Project {
        guard data.count <= largest else { throw Trouble(.damaged, "The file is too big for a project.") }
        guard let any = try? JSONSerialization.jsonObject(with: data), let top = any as? [String: Any], top["format"] as? String == name else {
            throw Trouble(.damaged, "This is not a project of Novrin Audio, or it is damaged.")
        }
        guard let v = top["version"] as? Int else { throw Trouble(.damaged, "The project is damaged: it has no version.") }
        guard v <= version else { throw Trouble(.newer, "This project was made with a newer version of Novrin Audio. Nothing in it was changed.") }
        let p: Project
        do { p = try JSONDecoder().decode(Project.self, from: data) } catch { throw Trouble(.damaged, "The project is damaged: \(reason(error))") }
        if let why = p.problem { throw Trouble(.damaged, "The project is damaged: \(why)") }
        // Whatever this version would lose when saving
        guard let again = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(p)) else { throw Trouble(.damaged, "The project could not be read.") }
        if let key = unknown(any, again) { throw Trouble(.newer, "The project has something in it that this version does not know (“\(key.prefix(60))”). Nothing in it was changed.") }
        return p
    }
    private static func unknown(_ a: Any, _ b: Any) -> String? {
        if let a = a as? [String: Any] {
            guard let b = b as? [String: Any] else { return "?" }
            for (k, v) in a { guard let w = b[k] else { return k }; if let u = unknown(v, w) { return u } }
        } else if let a = a as? [Any], let b = b as? [Any] {
            for (x, y) in zip(a, b) { if x is NSNumber { break }; if let u = unknown(x, y) { return u } }
        }
        return nil
    }
    private static func reason(_ e: any Error) -> String {
        guard let e = e as? DecodingError else { return e.localizedDescription }
        func path(_ c: DecodingError.Context) -> String { c.codingPath.map { $0.intValue.map { "\($0 + 1)" } ?? $0.stringValue }.joined(separator: ", ") }
        return switch e {
        case .keyNotFound(let k, let c): "“\(k.stringValue)” is missing (\(path(c)))."
        case .typeMismatch(_, let c), .valueNotFound(_, let c), .dataCorrupted(let c): "a wrong value (\(path(c)))."
        @unknown default: "a wrong value."
        }
    }
}

extension Project {
    /// Why this project cannot be, or nil. Everything that is loaded, saved or played has passed this.
    public var problem: String? {
        guard format == FileFormat.name, version == FileFormat.version else { return "its version." }
        guard Limits.rates.contains(rate) else { return "a rate of \(rate) a second is not possible." }
        guard tracks.count <= Limits.tracks, markers.count <= Limits.markers, sounds.count <= Limits.sounds else { return "it has too many tracks, markers or sounds." }
        let longest = Limits.longest(rate)
        func text(_ s: String, _ n: Int = Limits.name) -> Bool { s.count <= n }
        func num(_ x: Double, _ r: ClosedRange<Double>) -> Bool { x.isFinite && r.contains(x) }
        var ids = Set<Int>(), lengths: [Int: Int] = [:], files = Set<String>()
        func new(_ id: Int) -> Bool { id > 0 && id < 1 << 50 && ids.insert(id).inserted }
        for s in sounds {
            guard new(s.id) else { return "a number is used twice." }
            guard Self.isSoundName(s.file), files.insert(s.file).inserted else { return "a sound has a wrong file name." }
            guard text(s.name), (1...2).contains(s.channels), (0...longest).contains(s.length) else { return "a sound has a wrong length or number of channels." }
            lengths[s.id] = s.length
        }
        for m in markers { guard new(m.id), text(m.name), (0...longest).contains(m.at) else { return "a marker is wrong." } }
        guard num(master.volume, Limits.volume), num(master.ceiling, -20...0) else { return "the master is wrong." }
        guard num(beat.tempo, 20...400), (1...16).contains(beat.beats) else { return "the tempo is wrong." }
        guard text(info.title), text(info.artist), text(info.album), text(info.year, 20), text(info.comment, Limits.comment) else { return "a text is too long." }
        for t in tracks {
            guard new(t.id), text(t.name), (0...11).contains(t.colour) else { return "a track is wrong." }
            guard num(t.volume, Limits.volume), num(t.pan, -1...1) else { return "the volume of a track is wrong." }
            guard t.clips.count <= Limits.clips, t.line.count <= Limits.points else { return "a track has too many clips or points." }
            for (i, p) in t.line.enumerated() { guard (0...longest).contains(p.at), num(p.db, Limits.volume), i == 0 || t.line[i - 1].at < p.at else { return "a volume line is wrong." } }
            if let why = t.effects.problem(rate) { return why }
            var before = 0
            for c in t.clips {
                guard new(c.id), text(c.name), let size = lengths[c.sound] else { return "a clip has no sound." }
                guard c.start >= before else { return "clips are not in order." }
                before = c.start
                guard c.length > 0, c.length <= longest, c.start <= longest, c.end <= longest, c.offset >= 0, c.offset <= size, num(c.gain, Limits.gain) else { return "a clip lies outside of the project or its sound." }
                guard (0...longest).contains(c.fadeIn), (0...longest).contains(c.fadeOut), (0...c.fadeIn).contains(c.fadeInDone), (0...c.fadeOut).contains(c.fadeOutRest) else { return "a fade is wrong." }
                if c.loop != 0 {
                    guard c.loop >= Limits.shortestLoop(rate), c.loop <= size - c.offset, (0..<c.loop).contains(c.phase) else { return "a repeated piece is wrong." }
                } else { guard c.phase == 0, c.length <= size - c.offset else { return "a clip is longer than its sound." } }
            }
            if Self.together(t.clips) > Limits.together { return "too many clips lie on each other on the track “\(t.name.prefix(40))”." }
        }
        return nil
    }
    /// How many clips are heard at the same moment, at most.
    static func together(_ clips: [Clip]) -> Int {
        var edges: [(Int, Int)] = []
        for c in clips where !c.isOff { edges.append((c.start, 1)); edges.append((c.end, -1)) }
        edges.sort { $0.0 != $1.0 ? $0.0 < $1.0 : $0.1 < $1.1 }
        var n = 0, most = 0
        for e in edges { n += e.1; most = max(most, n) }
        return most
    }
    static func isSoundName(_ s: String) -> Bool {
        let u = Array(s.utf8), n = s.hasPrefix("rec-") ? 4 : 0
        return u.count == n + 20 && s.hasSuffix(".caf") && u[n..<(n + 16)].allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    public static func newSoundName(isRecording: Bool = false) -> String {
        (isRecording ? "rec-" : "") + String(format: "%016llx", UInt64.random(in: 0...UInt64.max)) + ".caf"
    }
}
extension Effects {
    func problem(_ rate: Int) -> String? {
        func num(_ x: Double, _ r: ClosedRange<Double>) -> Bool { x.isFinite && r.contains(x) }
        let top = 20_000.0
        guard num(lowCut.hz, 20...1000), hum.hz == 50 || hum.hz == 60, (1...20).contains(hum.count) else { return "low cut or hum is wrong." }
        guard num(noise.amount, 0...40), num(noise.strength, 0.25...4), noise.profile.isEmpty || noise.profile.count == NoiseStage.size(rate) / 2 + 1, noise.profile.allSatisfy({ num($0, -300...60) }) else { return "the noise reduction is wrong." }
        guard num(gate.threshold, -90...0), num(gate.amount, 0...80) else { return "the gate is wrong." }
        guard num(even.target, -40...(-6)), num(even.most, 0...20) else { return "the even loudness is wrong." }
        let e = equaliser
        guard [e.lowHz, e.midHz, e.highMidHz, e.highHz].allSatisfy({ num($0, 20...top) }), [e.low, e.mid, e.highMid, e.high].allSatisfy({ num($0, -18...18) }) else { return "the equaliser is wrong." }
        let c = compressor
        guard num(c.threshold, -60...0), num(c.ratio, 1...20), num(c.attack, 0.1...200), num(c.release, 10...500), num(c.makeUp, 0...24) else { return "the compressor is wrong." }
        return nil
    }
}
