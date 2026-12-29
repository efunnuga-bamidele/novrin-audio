import Accelerate
import AVFoundation
import Foundation
import Testing
@testable import AudioCore

@Suite struct ResampleTests {
    private func turn(_ x: [Float], _ a: Int, _ b: Int, pieces: [Int] = [4096]) -> [Float] {
        let r = Resampler(from: a, to: b, channels: 1)
        var out: [Float] = [], at = 0, k = 0
        func put(_ p: UnsafePointer<Float>, _ n: Int) { out += UnsafeBufferPointer(start: p, count: n) }
        while at < x.count { let n = min(pieces[k % pieces.count], x.count - at); Array(x[at..<(at + n)]).withUnsafeBufferPointer { r.feed($0.baseAddress!, frames: n, put) }; at += n; k += 1 }
        r.finish(put)
        return out
    }
    @Test(arguments: [(44_100, 48_000), (48_000, 44_100), (8000, 48_000), (96_000, 44_100), (22_050, 96_000), (192_000, 48_000), (47_999, 48_000)]) func tonesStayTones(_ a: Int, _ b: Int) {
        for hz in [50.0, 997, Double(min(a, b)) * 0.4] {
            let y = turn(Made.sine(hz, -6, 1, a), a, b), want = Made.sine(hz, -6, 1, b)
            #expect(y.count == Resampler.length(a, from: a, to: b) && y.count == b)
            // In the middle: exactly the same tone at exactly the same time
            let worst = (b / 10..<b * 9 / 10).map { abs(y[$0] - want[$0]) }.max()!
            #expect(decibels(Double(worst)) < -84, "\(hz) from \(a) to \(b): \(decibels(Double(worst)))")
        }
    }
    @Test func whatDoesNotFitIsTakenOut() {
        // 23 kHz cannot be in 44,100 samples a second and must not come back as another tone
        let y = turn(Made.sine(23_000, -6, 1, 96_000), 96_000, 44_100)
        #expect(rms(y[5000..<39_000]) < -90)
    }
    @Test func piecesDoNotMatter() {
        let x = Made.noise(-12, 30_000)
        #expect(turn(x, 44_100, 48_000) == turn(x, 44_100, 48_000, pieces: [1, 7, 3000, 129]))
    }
    /// Three hours: the last click is where it belongs, to the sample. Nothing adds up.
    @Test func noDriftOverHours() {
        let r = Resampler(from: 44_100, to: 48_000, channels: 1), hours = 3, all = hours * 3600 * 44_100, n = 441_000
        var piece = [Float](repeating: 0, count: n), at = 0, clicks: [Int] = [], count = 0
        // A click at each full ten seconds
        piece[0] = 1
        func look(_ p: UnsafePointer<Float>, _ k: Int) { var top: Float = 0; vDSP_maxv(p, 1, &top, vDSP_Length(k)); if top > 0.5 { for i in 0..<k where p[i] > 0.5 { clicks.append(count + i) } }; count += k }
        while at < all { piece.withUnsafeBufferPointer { r.feed($0.baseAddress!, frames: n, look) }; at += n }
        r.finish(look)
        #expect(count == hours * 3600 * 48_000)
        #expect(clicks == (0..<(hours * 360)).map { $0 * 480_000 })
    }
    @Test func twoClocks() {
        // 100,000 samples that should have been 100,037
        let y = turn(Made.sine(300, -6, 100_000.0 / 48_000), 100_000, 100_037), want = Made.sine(300 * 100_000 / 100_037, -6, 100_037.0 / 48_000)
        #expect(y.count == 100_037)
        #expect((5000..<95_000).allSatisfy { abs(y[$0] - want[$0]) < 1e-4 })
    }
}

@Suite struct ImportTests {
    @Test func everyKindThatMacOSReads() throws {
        let t = Temp(), l = Made.sine(440, -10, 1, 44_100), r = Made.sine(660, -14, 1, 44_100)
        let kinds: [(String, [String: Any], Double)] = [
            ("a.wav", [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false], 1e-4), ("b.aiff", [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 24, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: true], 1e-4),
            ("c.caf", [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false], 1e-4), ("d.flac", [AVFormatIDKey: kAudioFormatFLAC], 1e-4), ("e.m4a", [AVFormatIDKey: kAudioFormatMPEG4AAC, AVEncoderBitRateKey: 192_000], 0.02),
        ]
        for (name, s, most) in kinds {
            let u = try t.file(name, [l, r], rate: 44_100, settings: s.merging([AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 2]) { $1 }), before = try Data(contentsOf: u)
            let x = try Importer.run(u, rate: 48_000, into: t.url) { _ in true }
            #expect(x.sound.channels == 2 && abs(x.sound.length - 48_000) < 2200 && x.sound.name == String(name.prefix(1)))
            let f = try SoundReader(t.url.appendingPathComponent(x.sound.file))
            var a = [Float](repeating: 0, count: 48_000), b = a
            #expect(f.read(0, 48_000, &a, &b))
            let wl = Made.sine(440, -10, 1), wr = Made.sine(660, -14, 1)
            #expect((5000..<40_000).allSatisfy { Double(abs(a[$0] - wl[$0])) < most && Double(abs(b[$0] - wr[$0])) < most }, "\(name)")
            // The source is the same as before
            #expect(try Data(contentsOf: u) == before)
        }
    }
    @Test func sameRateIsBitForBit() throws {
        let t = Temp(), x = Made.noise(-10, 70_001), u = try t.file("x.caf", [x], rate: 48_000), i = try Importer.run(u, rate: 48_000, into: t.url) { _ in true }
        let f = try SoundReader(t.url.appendingPathComponent(i.sound.file))
        var a = [Float](repeating: 0, count: 70_010), b = a
        #expect(f.read(0, 70_010, &a, &b))
        #expect(Array(a[..<70_001]) == x && a == b && a[70_001...].allSatisfy { $0 == 0 })
        // Its picture shows the same tops
        let (lo, hi) = i.peaks.range(0, 70_001)!
        #expect(abs(hi - x.max()!) < 1e-3 && abs(lo - x.min()!) < 1e-3)
        #expect(try Peaks.of(t.url.appendingPathComponent(i.sound.file)) == i.peaks)
    }
    @Test func strangeFilesAreRefused() throws {
        let t = Temp()
        func refuses(_ name: String, _ d: Data) { let u = t.url.appendingPathComponent(name); try! d.write(to: u); #expect(throws: Trouble.self) { try Importer.run(u, rate: 48_000, into: t.url) { _ in true } } }
        refuses("empty.wav", Data()); refuses("text.mp3", Data("hello".utf8)); refuses("junk.flac", Data((0..<5000).map { UInt8(truncatingIfNeeded: $0 &* 73) }))
        refuses("list.m3u", Data("#EXTM3U\nhttp://127.0.0.1:9/x.mp3".utf8))
        #expect(throws: Trouble.self) { try Importer.run(t.url, rate: 48_000, into: t.url) { _ in true } }
        let six = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, interleaved: true, channelLayout: AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_MPEG_5_1_A)!)
        do { let f = try AVAudioFile(forWriting: t.url.appendingPathComponent("six.wav"), settings: six.settings), b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: 100)!; b.frameLength = 100; try f.write(from: b) }
        #expect(throws: Trouble.self) { try Importer.run(t.url.appendingPathComponent("six.wav"), rate: 48_000, into: t.url) { _ in true } }
        // Stopped: nothing is left behind
        let u = try t.file("x.caf", [Made.noise(-10, 100_000)], rate: 48_000)
        #expect(throws: Trouble(.stopped, "Stopped.")) { try Importer.run(u, rate: 48_000, into: t.url) { _ in false } }
        #expect(try FileManager.default.contentsOfDirectory(atPath: t.url.path).allSatisfy { !Project.isSoundName($0) })
    }
    @Test func impossibleNumbersBecomeSilence() throws {
        let t = Temp(), u = try t.file("x.caf", [[0.5, .nan, .infinity, -0.5, 1e30]], rate: 48_000), i = try Importer.run(u, rate: 48_000, into: t.url) { _ in true }
        var a = [Float](repeating: 9, count: 5), b = a
        #expect(try SoundReader(t.url.appendingPathComponent(i.sound.file)).read(0, 5, &a, &b))
        #expect(a == [0.5, 0, 0, -0.5, 0])
    }
    @Test func pictureOfManyHoursIsFast() {
        var p = Peaks()
        // 10 hours
        p.add((0..<6_750_000).map { .init(low: Int16(-($0 % 100)), high: Int16($0 % 100), level: -3000) }, length: 6_750_000 * 256)
        let start = Date()
        for k in 0..<20 { for x in 0..<1500 { let w = (6_750_000 * 256 / 1500) >> k; _ = p.range(x * w, (x + 1) * w) } }
        #expect(Date().timeIntervalSince(start) < 2)
        #expect(p.range(0, 6_750_000 * 256)!.1 == 99 / Peaks.scale && p.range(256 * 50, 256 * 52)!.1 == 51 / Peaks.scale)
        #expect(p.range(-500, 0) == nil && p.range(6_750_000 * 256, 6_750_001 * 256) == nil)
    }
}

@Suite struct ExportTests {
    private func studio() -> Studio {
        var s = Studio([Made.sine(440, -12, 2), Made.noise(-30, 96_000)], tracks: 2)
        s.p.place(s.p.sounds[0], on: s.p.tracks[0].id, at: 0); s.p.place(s.p.sounds[1], on: s.p.tracks[1].id, at: 4000)
        s.p.tracks[0].pan = -0.4; s.p.tracks[1].volume = -3; s.p.master.limits = true
        s.p.info.title = "Grüße aus dem Test"; s.p.info.artist = "Nobody"; s.p.info.album = "A"; s.p.info.year = "2026"; s.p.info.comment = "Invented"
        return s
    }
    private func text(_ u: URL) -> Data { try! Data(contentsOf: u) }

    @Test func sameAsHeard() throws {
        let t = Temp(), s = studio(), want = s.render(0, 100_000)
        for kind in ExportSettings.Kind.allCases {
            for bits in kind.bits + (kind.bits.isEmpty ? [0] : []) {
                var e = ExportSettings(); e.kind = kind; e.bits = bits; e.kbps = 256; e.writesInfo = true
                let u = t.url.appendingPathComponent("\(kind.rawValue)\(bits).\(kind.rawValue)")
                let o = try Exporter.run(s.p, s.sources, 0..<100_000, to: u, replaces: false, e)
                let (l, r, rate) = try load(u)
                #expect(rate == 48_000 && (kind == .m4a ? abs(l.count - 100_000) <= 4096 : l.count == 100_000) && o.frames == 100_000, "\(kind) \(l.count)")
                let most: Float = kind == .m4a ? 0.05 : bits == 32 ? 0 : bits == 24 ? 1.3e-7 : 4.8e-5
                #expect((5000..<95_000).allSatisfy { abs(l[$0] - want.0[$0]) <= most && abs(r[$0] - want.1[$0]) <= most }, "\(kind) \(bits)")
                #expect(text(u).range(of: Data("Grüße aus dem Test".utf8)) != nil, "\(kind)")
                e.writesInfo = false
                let v = t.url.appendingPathComponent("no.\(kind.rawValue)")
                _ = try Exporter.run(s.p, s.sources, 0..<100_000, to: v, replaces: true, e)
                #expect(text(v).range(of: Data("Grüße".utf8)) == nil && text(v).range(of: Data(NSUserName().utf8)) == nil)
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: t.url.path).allSatisfy { !$0.hasPrefix(".") })
        #expect(!ExportSettings.canWriteMP3)
    }
    @Test func titleIsReadByMacOS() async throws {
        let t = Temp(), s = studio()
        for kind in [ExportSettings.Kind.m4a, .flac, .wav, .aiff] {
            var e = ExportSettings(); e.kind = kind; e.bits = 16; e.writesInfo = true
            let u = t.url.appendingPathComponent("x.\(kind.rawValue)")
            _ = try Exporter.run(s.p, s.sources, 0..<50_000, to: u, replaces: false, e)
            var f: AudioFileID?, size: UInt32 = 8, d: Unmanaged<CFDictionary>?
            #expect(AudioFileOpenURL(u as CFURL, .readPermission, 0, &f) == noErr)
            AudioFileGetProperty(f!, kAudioFilePropertyInfoDictionary, &size, &d)
            AudioFileClose(f!)
            let title = (d?.takeRetainedValue() as? [String: Any])?["title"] as? String
            #expect(title == "Grüße aus dem Test", "\(kind): \(title ?? "none")")
        }
    }
    @Test func sixteenBitSoundsComeBackExactly() throws {
        let t = Temp(), x = Made.noise(-20, 9000).map { ($0 * 32768).rounded() / 32768 }
        var s = Studio([x]); s.p.place(s.p.sounds[0], on: s.p.tracks[0].id, at: 0)
        var e = ExportSettings(); e.bits = 16
        _ = try Exporter.run(s.p, s.sources, 0..<9000, to: t.url.appendingPathComponent("a.wav"), replaces: false, e)
        #expect(try load(t.url.appendingPathComponent("a.wav")).l == x)
    }
    @Test func otherRateAndSelection() throws {
        let t = Temp(), s = studio()
        var e = ExportSettings(); e.rate = 44_100; e.bits = 32
        let u = t.url.appendingPathComponent("a.wav"), want = Made.sine(440, -12, 2, 44_100)
        _ = try Exporter.run(s.p, s.sources, 0..<96_000, track: s.p.tracks[0].id, to: u, replaces: false, e)
        let l = try load(u)
        #expect(l.rate == 44_100 && l.l.count == 88_200 && (2000..<86_000).allSatisfy { abs(l.l[$0] - want[$0]) < 1e-4 })
        e.rate = nil
        _ = try Exporter.run(s.p, s.sources, 30_000..<40_000, to: u, replaces: true, e)
        #expect(try load(u).l == Array(s.render(0, 50_000).0[30_000..<40_000]))
    }
    @Test func tracksAloneGiveTheMix() throws {
        let t = Temp(); var s = studio(), e = ExportSettings()
        e.bits = 32; s.p.master.volume = -2; s.p.master.limits = false
        var sum = [Float](repeating: 0, count: 90_000)
        for (track, name) in Exporter.names(s.p, base: "Song", .wav) {
            let u = t.url.appendingPathComponent(name)
            _ = try Exporter.run(s.p, s.sources, 0..<90_000, track: track, to: u, replaces: false, e)
            for (i, x) in try load(u).l.enumerated() { sum[i] += x }
        }
        let mix = s.render(0, 90_000).0
        #expect(sum.indices.allSatisfy { abs(sum[$0] - mix[$0]) < 1e-6 })
    }
    @Test func loudnessTarget() throws {
        let t = Temp(), s = MixTests.full(12)
        for target in [-23.0, -16, -14] {
            var e = ExportSettings(); e.target = target; e.bits = 24
            let u = t.url.appendingPathComponent("a.wav"), o = try Exporter.run(s.p, s.sources, 0..<(12 * 48_000), to: u, replaces: true, e), (l, r, _) = try load(u)
            var m = LoudnessMeter(48_000); m.add(l, r, l.count)
            #expect(abs(m.integrated! - o.loudness!) < 0.05)
            #expect(abs(m.integrated! - target) <= 0.12 || o.note != nil, "\(target): \(m.integrated!)")
            #expect(m.truePeakDB <= -1)
        }
        var e = ExportSettings(); e.target = -14
        let z = Studio([Made.silence(96_000)])
        #expect(throws: Trouble.self) { try Exporter.run(z.p, z.sources, 0..<96_000, to: t.url.appendingPathComponent("z.wav"), replaces: false, e) }
    }
    @Test func nothingIsReplacedUnasked() throws {
        let t = Temp(), s = studio(), u = t.url.appendingPathComponent("a.wav"), old = Data("mine".utf8)
        try old.write(to: u)
        #expect(throws: Trouble.self) { try Exporter.run(s.p, s.sources, 0..<1000, to: u, replaces: false, ExportSettings()) }
        #expect(throws: Trouble.self) { try Exporter.run(s.p, s.sources, 0..<90_000, to: u, replaces: true, ExportSettings(), progress: { _ in false }) }
        #expect(try Data(contentsOf: u) == old && FileManager.default.contentsOfDirectory(atPath: t.url.path) == ["a.wav"])
        try FileManager.default.createSymbolicLink(at: t.url.appendingPathComponent("b.wav"), withDestinationURL: u)
        #expect(Exporter.refusal(u, sources: [u]) != nil && Exporter.refusal(t.url.appendingPathComponent("b.wav"), sources: [u]) != nil && Exporter.refusal(u, sources: []) == nil)
        #expect(Exporter.refusal(URL(fileURLWithPath: "/x/My.naudio/Sounds/a.wav"), sources: []) != nil)
    }
    @Test func brokenSoundStopsTheExport() throws {
        final class Broken: SampleSource { let length = 96_000; func read(_ at: Int, _ n: Int, _ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>) -> Bool { for i in 0..<n { l[i] = 0; r[i] = 0 }; return at < 50_000 } }
        let t = Temp(), s = studio(), b = Broken()
        #expect(throws: Trouble.self) { try Exporter.run(s.p, { $0 == 1 ? b : nil }, 0..<96_000, to: t.url.appendingPathComponent("a.wav"), replaces: false, ExportSettings()) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: t.url.path).isEmpty)
    }
    @Test func wavAboveFourGigabytes() throws {
        // Only the head is looked at, in a file with a hole
        let t = Temp(), u = t.url.appendingPathComponent("a.wav")
        var s = try PlainSink(u, isWAV: true, bits: 32, rate: 48_000, info: nil)
        let x = Made.noise(-20, 100)
        try s.add(x, x, 100)
        s.pretend(bytes: 5_000_000_000)
        try s.finish()
        let d = try FileHandle(forReadingFrom: u).read(upToCount: 48)!
        #expect(d.prefix(4) == Data("RF64".utf8) && d[12..<16] == Data("ds64".utf8) && d[28..<36].reversed().reduce(0) { $0 << 8 | Int($1) } == 5_000_000_000)
    }
}
