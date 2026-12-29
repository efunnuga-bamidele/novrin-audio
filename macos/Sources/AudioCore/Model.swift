import Foundation

/// What went wrong, in words for the user.
public struct Trouble: LocalizedError, Equatable, Sendable {
    public enum Kind: Sendable { case damaged, newer, disk, gone, changedOutside, slow, stopped, format }
    public let kind: Kind, text: String
    public init(_ kind: Kind, _ text: String) { self.kind = kind; self.text = text }
    public var errorDescription: String? { text }
}

public enum Limits {
    public static let rates = [44_100, 48_000, 88_200, 96_000]
    public static let tracks = 64, clips = 5_000, points = 5_000, markers = 2_000, sounds = 5_000, together = 16
    public static let name = 300, comment = 2_000, hours = 24
    public static let gain = -60.0...24.0, volume = -60.0...12.0
    public static func longest(_ rate: Int) -> Int { hours * 3600 * rate }
    public static func shortestLoop(_ rate: Int) -> Int { rate / 100 }
}

public struct Sound: Codable, Equatable, Sendable, Identifiable {
    public var id: Int, file: String, name: String, channels: Int, length: Int, isRecording: Bool
    public init(id: Int, file: String, name: String, channels: Int, length: Int, isRecording: Bool = false) {
        self.id = id; self.file = file; self.name = name; self.channels = channels; self.length = length; self.isRecording = isRecording
    }
}

/// A piece of a sound at a place in the project. All numbers are samples of the project.
public struct Clip: Codable, Equatable, Sendable, Identifiable {
    public var id: Int, sound: Int, name: String
    public var start: Int, offset: Int, length: Int
    /// In dB.
    public var gain = 0.0
    public var fadeIn = 0, fadeOut = 0
    /// After a cut through a fade: how much of the fade-in lies before the clip, and how much of the fade-out behind it.
    public var fadeInDone = 0, fadeOutRest = 0
    /// 0, or the length of the piece from `offset` on that repeats. `phase` is where in it the clip begins.
    public var loop = 0, phase = 0
    /// Kept and seen, not heard.
    public var isOff = false
    public init(id: Int, sound: Int, name: String, start: Int, offset: Int = 0, length: Int) {
        self.id = id; self.sound = sound; self.name = name; self.start = start; self.offset = offset; self.length = length
    }
    public var end: Int { start + length }
    /// How much of the fades lies in the clip. Setting them makes new, whole ones.
    public var inLength: Int { get { min(max(0, fadeIn - fadeInDone), length) } set { fadeIn = min(max(0, newValue), length); fadeInDone = 0 } }
    public var outLength: Int { get { min(max(0, fadeOut - fadeOutRest), length) } set { fadeOut = min(max(0, newValue), length); fadeOutRest = 0 } }
    /// Fades that nothing cut are never longer than their clip.
    mutating func shortenFades() { if fadeInDone == 0 { fadeIn = min(fadeIn, length) }; if fadeOutRest == 0 { fadeOut = min(fadeOut, length) } }
    /// The place in the sound for the i-th sample of the clip.
    public func source(_ i: Int) -> Int { loop > 0 ? offset + (phase + i) % loop : offset + i }
}

public struct Point: Codable, Equatable, Sendable {
    public var at: Int, db: Double
    public init(_ at: Int, _ db: Double) { self.at = at; self.db = db }
}

public struct Effects: Codable, Equatable, Sendable {
    public struct LowCut: Codable, Equatable, Sendable { public var isOn = false, hz = 80.0 }
    public struct Hum: Codable, Equatable, Sendable { public var isOn = false, hz = 50.0, count = 8 }
    /// `profile`: the mean power of the picked noise in each band, in dB.
    public struct Noise: Codable, Equatable, Sendable { public var isOn = false, amount = 15.0, strength = 1.0, profile: [Double] = [] }
    public struct Gate: Codable, Equatable, Sendable { public var isOn = false, threshold = -45.0, amount = 20.0 }
    public struct Even: Codable, Equatable, Sendable { public var isOn = false, target = -18.0, most = 9.0 }
    public struct Equaliser: Codable, Equatable, Sendable {
        public var isOn = false
        public var lowHz = 120.0, low = 0.0, midHz = 400.0, mid = 0.0, highMidHz = 3000.0, highMid = 0.0, highHz = 9000.0, high = 0.0
    }
    public struct Compressor: Codable, Equatable, Sendable { public var isOn = false, threshold = -22.0, ratio = 3.0, attack = 8.0, release = 150.0, makeUp = 0.0 }

    public var lowCut = LowCut(), hum = Hum(), noise = Noise(), gate = Gate(), even = Even(), equaliser = Equaliser(), compressor = Compressor()
    public init() {}
    public var isAnyOn: Bool { lowCut.isOn || hum.isOn || (noise.isOn && !noise.profile.isEmpty) || gate.isOn || even.isOn || equaliser.isOn || compressor.isOn }

    /// Usual settings for a voice. The picked noise stays.
    public mutating func setUpForVoice() {
        let old = noise
        self = Effects()
        noise = old
        lowCut.isOn = true
        even.isOn = true
        equaliser = Equaliser(isOn: true, low: 0, midHz: 300, mid: -2, highMidHz: 3500, highMid: 2.5)
        compressor.isOn = true
    }
}

public struct Track: Codable, Equatable, Sendable, Identifiable {
    public var id: Int, name: String, colour: Int
    public var volume = 0.0, pan = 0.0, isMuted = false, isSolo = false
    public var line: [Point] = []
    public var effects = Effects()
    /// In order of their start.
    public var clips: [Clip] = []
    public init(id: Int, name: String, colour: Int = 0) { self.id = id; self.name = name; self.colour = colour }
}

public struct Marker: Codable, Equatable, Sendable, Identifiable {
    public var id: Int, at: Int, name: String
    public init(id: Int, at: Int, name: String) { self.id = id; self.at = at; self.name = name }
}
public struct Master: Codable, Equatable, Sendable { public var volume = 0.0, limits = true, ceiling = -1.0; public init() {} }
public struct Beat: Codable, Equatable, Sendable { public var tempo = 100.0, beats = 4; public init() {} }
public struct Info: Codable, Equatable, Sendable {
    public var title = "", artist = "", album = "", year = "", comment = ""
    public init() {}
    public var isEmpty: Bool { self == Info() }
}

public struct Project: Codable, Equatable, Sendable {
    public var format = FileFormat.name, version = FileFormat.version
    public var rate = 48_000
    public var sounds: [Sound] = []
    public var tracks: [Track] = []
    public var markers: [Marker] = []
    public var master = Master(), beat = Beat(), info = Info()
    public init(rate: Int = 48_000) { self.rate = rate }

    /// The end of the last clip that is there, heard or not.
    public var length: Int { tracks.reduce(0) { max($0, $1.clips.reduce(0) { max($0, $1.end) }) } }
    /// The end of the last clip that can be heard.
    public var heardLength: Int { tracks.filter(isHeard).reduce(0) { max($0, $1.clips.reduce(0) { $1.isOff ? $0 : max($0, $1.end) }) } }
    public func isHeard(_ t: Track) -> Bool { !t.isMuted && (t.isSolo || !tracks.contains(where: \.isSolo)) }
    public func sound(_ id: Int) -> Sound? { sounds.first { $0.id == id } }
    public func track(_ id: Int?) -> Track? { tracks.first { $0.id == id } }
    public func trackIndex(_ id: Int?) -> Int? { tracks.firstIndex { $0.id == id } }
    public func clip(_ id: Int?) -> Clip? { for t in tracks { if let c = t.clips.first(where: { $0.id == id }) { return c } }; return nil }
    public func track(ofClip id: Int?) -> Track? { tracks.first { $0.clips.contains { $0.id == id } } }
    public var nextID: Int {
        var n = 0
        for s in sounds { n = max(n, s.id) }
        for m in markers { n = max(n, m.id) }
        for t in tracks { n = max(n, t.id); for c in t.clips { n = max(n, c.id) } }
        return n + 1
    }
}

public func gain(_ db: Double) -> Double { db == 0 ? 1 : db <= -60 ? 0 : pow(10, db / 20) }
public func decibels(_ x: Double) -> Double { x > 0 ? 20 * log10(x) : -.infinity }
