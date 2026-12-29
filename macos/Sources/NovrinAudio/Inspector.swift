import AudioCore
import NovrinUI
import SwiftUI

struct Inspector: View {
    let model: AudioModel, holder: CanvasHolder, actions: DocumentActions
    var body: some View {
        VStack(spacing: 10) {
            if model.quiet != nil { QuietView(model: model, holder: holder).padding(14) } else {
                Choice("Show", AudioModel.Tab.allCases.map(\.rawValue), AudioModel.Tab.allCases.firstIndex(of: model.tab), hasTitle: false) { model.tab = AudioModel.Tab.allCases[$0] }.padding([.top, .horizontal], 12)
                ScrollView {
                    Group {
                        switch model.tab {
                        case .clip: ClipTab(model: model, holder: holder)
                        case .track: TrackTab(model: model, holder: holder)
                        case .record: RecordTab(model: model)
                        case .project: ProjectTab(model: model, actions: actions)
                        }
                    }
                    // Another clip or track gets fields of its own: what is half typed belongs to the old one
                    .id(key).frame(width: 260).padding(.horizontal, 16).padding(.bottom, 16).disabled(model.isRecording || model.busy != nil)
                }
                .scrollIndicators(.never)
            }
            Spacer(minLength: 0)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(LinearGradient(colors: [.white.opacity(0.13), .white.opacity(0.05)], startPoint: .topLeading, endPoint: .bottomTrailing), in: .rect(cornerRadius: 14)).overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Tone.edge))
        .accessibilityElement(children: .contain).accessibilityLabel("Settings")
    }
    private var key: String {
        switch model.tab { case .clip: "c\(model.one?.id ?? 0)"; case .track: "t\(model.trackID ?? 0)"; default: model.tab.rawValue }
    }
}
/// A button as wide as the panel.
private struct Wide: View {
    let title: String, symbol: String
    let action: () -> Void
    init(_ title: String, _ symbol: String, action: @escaping () -> Void) { self.title = title; self.symbol = symbol; self.action = action }
    @Environment(\.isEnabled) private var enabled
    var body: some View {
        Button(action: action) { Label(title, systemImage: symbol).font(.system(size: 12.5, weight: .medium)).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).frame(height: 28).background(.white.opacity(0.13), in: .rect(cornerRadius: 8)).opacity(enabled ? 1 : 0.45).contentShape(Rectangle()) }.buttonStyle(.plain)
    }
}
private struct Line: View { var body: some View { Rectangle().fill(.white.opacity(0.13)).frame(height: 1).padding(.vertical, 3) } }

// MARK: Clip, selected time

private struct ClipTab: View {
    let model: AudioModel, holder: CanvasHolder
    private func run(_ f: () -> Void) { f(); holder.focus() }
    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            if let c = model.one { one(c) } else if let s = model.stretch { time(s) } else if model.picked.count > 1 {
                Heading("\(model.picked.count) clips")
                Wide("Duplicate", "plus.square.on.square") { run(model.duplicate) }
                Wide("Louder by 1 dB", "speaker.plus") { run { model.louder(1) } }
                Wide("Quieter by 1 dB", "speaker.minus") { run { model.louder(-1) } }
                Wide("Delete", "trash") { run { model.delete() } }
                Wide("Delete and Close the Gap", "arrow.right.and.line.vertical.and.arrow.left") { run { model.delete(closes: true) } }
            } else {
                Heading("Nothing selected")
                Hint("Click the bar of a clip to choose it. Drag over its picture to select a piece of time, or over the ruler for all tracks.")
                Hint("Tab goes from clip to clip, the arrows move the play position, ⇧ and an arrow select time.")
                if model.project.length > 0 { Line(); Wide("Remove Long Silences…", "waveform.path.badge.minus") { run(model.openQuiet) } }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    @ViewBuilder private func one(_ c: Clip) -> some View {
        let r = model.rate, s = model.project.sound(c.sound)
        TextEntry(title: "Name of the clip", text: c.name) { n in model.change(c.id, "Rename Clip") { $0.name = n } }
        if c.isOff {
            Hint("This is another take: it is kept, but not heard.")
            Wide("Use This Take", "checkmark.circle") { run(model.useTake) }
        }
        HStack(spacing: 10) {
            ValueEntry("Start", time: c.start, rate: r) { t in model.attempt("Move", key: "start \(c.id)", typed: true) { $0.move([c.id], by: t - c.start0($0), rows: 0) } }
            ValueEntry("Length", time: c.length, rate: r) { n in
                guard n > 0 else { return "A clip needs a length." }
                return model.attempt("Trim", key: "length \(c.id)", typed: true) { $0.trim(c.id, start: false, to: ($0.clip(c.id)?.start ?? 0) + n) }
            }
        }
        Dial("Volume", c.gain, Limits.gain, "dB", end: model.endStep) { v in model.change(c.id, "Volume of Clip") { $0.gain = v } }
        HStack(spacing: 10) {
            ValueEntry("Fade in", time: c.fadeIn, rate: r) { n in model.change(c.id, "Fade In") { $0.fadeIn = min(n, $0.length) } }
            ValueEntry("Fade out", time: c.fadeOut, rate: r) { n in model.change(c.id, "Fade Out") { $0.fadeOut = min(n, $0.length) } }
        }
        Switch("Repeat, drag the end to make it longer", c.loop > 0) { on in model.attempt(on ? "Repeat Clip" : "Stop Repeating") { $0.setLoop(c.id, on) } }
        Line()
        Wide("Split at the Play Position", "scissors") { run(model.split) }
        Wide("Duplicate", "plus.square.on.square") { run(model.duplicate) }
        Wide("Delete", "trash") { run { model.delete() } }
        if let s {
            Line()
            Hint("Sound: “\(s.name)”, \(TimeText.spoken(s.length, r)), \(s.channels == 1 ? "mono" : "stereo"). Cutting and trimming never change it.")
            if let why = model.missing[s.id] { Text(why).font(.system(size: 12)).foregroundStyle(Tone.warning).fixedSize(horizontal: false, vertical: true) }
        }
    }
    @ViewBuilder private func time(_ s: AudioModel.Stretch) -> some View {
        let r = model.rate
        Heading(s.track == nil ? "Selected time, all tracks" : "Selected time")
        HStack(spacing: 10) {
            ValueEntry("From", time: s.from, rate: r) { t in guard t < s.to else { return "Has to be before the end." }; model.select(t, s.to, track: s.track); return nil }
            ValueEntry("To", time: s.to, rate: r) { t in guard t > s.from else { return "Has to be after the start." }; model.select(s.from, t, track: s.track); return nil }
        }
        Hint("Length \(TimeText.spoken(s.length, r)). Space plays only this.")
        Wide("Delete", "trash") { run { model.delete() } }
        Wide("Delete and Close the Gap", "arrow.right.and.line.vertical.and.arrow.left") { run { model.delete(closes: true) } }
        Wide("Split at Both Ends", "scissors") { run(model.split) }
        Wide("Louder by 1 dB", "speaker.plus") { run { model.louder(1) } }
        Wide("Quieter by 1 dB", "speaker.minus") { run { model.louder(-1) } }
        Wide("Insert Silence of This Length", "pause") { run(model.insertSilence) }
        if model.track != nil {
            Line()
            Wide("Learn Noise from Here", "ear") { Task { await model.learnNoise(); model.tab = .track } }
            Hint("Choose a piece where nobody speaks and only the noise is heard. It is then turned down on the whole track.")
        }
    }
}
extension Clip { fileprivate func start0(_ p: Project) -> Int { p.clip(id)?.start ?? start } }

// MARK: Track and its cleaning

private struct TrackTab: View {
    let model: AudioModel, holder: CanvasHolder
    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            if let t = model.track { track(t) } else { Hint("There is no track yet. Add one, or bring in a sound file.") }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    private func set(_ id: Int, _ title: String, _ f: @escaping (inout Effects) -> Void) { model.change(track: id, title) { f(&$0.effects) } }
    @ViewBuilder private func track(_ t: Track) -> some View {
        let id = t.id, e = t.effects
        TextEntry(title: "Name of the track", text: t.name) { n in model.change(track: id, "Rename Track") { $0.name = n } }
        HStack(spacing: 5) {
            ForEach(0..<12, id: \.self) { i in
                Button { model.change(track: id, "Colour") { $0.colour = i }; model.endStep() } label: { Circle().fill(TrackColours.ui(i)).frame(width: 15, height: 15).overlay(Circle().strokeBorder(.white, lineWidth: t.colour == i ? 2 : 0)).frame(width: 17, height: 20).contentShape(Rectangle()) }
                    .buttonStyle(.plain).accessibilityLabel("Colour \(i + 1)").accessibilityAddTraits(t.colour == i ? .isSelected : [])
            }
        }
        Dial("Volume", t.volume, Limits.volume, "dB", end: model.endStep) { v in model.change(track: id, "Volume") { $0.volume = v } }
        Dial("Left or right", t.pan * 100, -100...100, "", step: 5, end: model.endStep) { v in model.change(track: id, "Left or Right") { $0.pan = v / 100 } }
        if !t.line.isEmpty { Wide("Remove Volume Line (\(t.line.count) points)", "line.diagonal") { model.change(track: id, "Remove Volume Line") { $0.line = [] }; model.endStep() } }
        Line()
        HStack { Heading("Cleaning"); Spacer(); Button("For a Voice") { set(id, "Usual Cleaning for a Voice") { $0.setUpForVoice() }; model.endStep() }.buttonStyle(.chip).controlSize(.small).help("Usual settings for speech") }
        Hint("Only what you hear changes, never the recording. Before and After above lets you compare.")
        effect("Low cut", e.lowCut.isOn, "Takes away rumble and steps.", { on in set(id, "Low Cut") { $0.lowCut.isOn = on } }) {
            Dial("Below", e.lowCut.hz, 20...400, "Hz", step: 5, isLog: true, end: model.endStep) { v in set(id, "Low Cut") { $0.lowCut.hz = v } }
        }
        effect("Hum", e.hum.isOn, "Takes away the hum of the mains.", { on in set(id, "Hum") { $0.hum.isOn = on } }) {
            Choice("Mains", ["50 Hz", "60 Hz"], e.hum.hz == 50 ? 0 : e.hum.hz == 60 ? 1 : nil) { i in set(id, "Hum") { $0.hum.hz = i == 0 ? 50 : 60 }; model.endStep() }
            Dial("Overtones", Double(e.hum.count), 1...16, "", step: 1, end: model.endStep) { v in set(id, "Hum") { $0.hum.count = Int(v) } }
        }
        effect("Noise", e.noise.isOn, "Turns down steady noise like a fan.", { on in set(id, "Noise") { $0.noise.isOn = on } }) {
            if e.noise.profile.isEmpty { Text("First select a piece with only the noise in it on this track, then press Learn.").font(.system(size: 12)).foregroundStyle(Tone.warning).fixedSize(horizontal: false, vertical: true) }
            Wide(e.noise.profile.isEmpty ? "Learn from Selected Time" : "Learn Again from Selected Time", "ear") { Task { await model.learnNoise() } }.disabled(model.stretch == nil)
            Dial("Quieter by", e.noise.amount, 0...40, "dB", step: 1, end: model.endStep) { v in set(id, "Noise") { $0.noise.amount = v } }
            Dial("Strength", e.noise.strength, 0.5...3, "×", step: 0.1, end: model.endStep) { v in set(id, "Noise") { $0.noise.strength = v } }
        }
        effect("Gate", e.gate.isOn, "Quiet when nobody speaks.", { on in set(id, "Gate") { $0.gate.isOn = on } }) {
            Dial("Opens at", e.gate.threshold, -80...0, "dB", step: 1, end: model.endStep) { v in set(id, "Gate") { $0.gate.threshold = v } }
            Dial("Quieter by", e.gate.amount, 0...60, "dB", step: 1, end: model.endStep) { v in set(id, "Gate") { $0.gate.amount = v } }
        }
        effect("Even loudness", e.even.isOn, "Quiet parts louder, loud parts quieter.", { on in set(id, "Even Loudness") { $0.even.isOn = on } }) {
            Dial("Aims at", e.even.target, -40...(-10), "LUFS", step: 1, end: model.endStep) { v in set(id, "Even Loudness") { $0.even.target = v } }
            Dial("At most", e.even.most, 0...20, "dB", step: 1, end: model.endStep) { v in set(id, "Even Loudness") { $0.even.most = v } }
        }
        effect("Equaliser", e.equaliser.isOn, "Darker, brighter, clearer.", { on in set(id, "Equaliser") { $0.equaliser.isOn = on } }) {
            Curve(effects: e, rate: model.rate, colour: TrackColours.ui(t.colour)).frame(height: 74)
            let q = e.equaliser
            band("Low", q.low, q.lowHz, 30...500) { v in set(id, "Equaliser") { $0.equaliser.low = v } } hz: { v in set(id, "Equaliser") { $0.equaliser.lowHz = v } }
            band("Middle", q.mid, q.midHz, 100...2000) { v in set(id, "Equaliser") { $0.equaliser.mid = v } } hz: { v in set(id, "Equaliser") { $0.equaliser.midHz = v } }
            band("Clear", q.highMid, q.highMidHz, 1000...8000) { v in set(id, "Equaliser") { $0.equaliser.highMid = v } } hz: { v in set(id, "Equaliser") { $0.equaliser.highMidHz = v } }
            band("High", q.high, q.highHz, 3000...16000) { v in set(id, "Equaliser") { $0.equaliser.high = v } } hz: { v in set(id, "Equaliser") { $0.equaliser.highHz = v } }
        }
        effect("Compressor", e.compressor.isOn, "Makes loud and quiet more alike.", { on in set(id, "Compressor") { $0.compressor.isOn = on } }) {
            let c = e.compressor
            Dial("Works above", c.threshold, -60...0, "dB", step: 1, end: model.endStep) { v in set(id, "Compressor") { $0.compressor.threshold = v } }
            Dial("Ratio", c.ratio, 1...20, ": 1", step: 0.5, end: model.endStep) { v in set(id, "Compressor") { $0.compressor.ratio = v } }
            Dial("Attack", c.attack, 0.5...100, "ms", step: 0.5, isLog: true, end: model.endStep) { v in set(id, "Compressor") { $0.compressor.attack = v } }
            Dial("Release", c.release, 20...1000, "ms", step: 5, isLog: true, end: model.endStep) { v in set(id, "Compressor") { $0.compressor.release = v } }
            Dial("Louder after", c.makeUp, 0...24, "dB", end: model.endStep) { v in set(id, "Compressor") { $0.compressor.makeUp = v } }
        }
        Line()
        Wide("Delete Track", "trash") { model.deleteTrack(id); holder.focus() }
    }
    @ViewBuilder private func band(_ name: String, _ db: Double, _ hz: Double, _ range: ClosedRange<Double>, set: @escaping (Double) -> Void, hz setHz: @escaping (Double) -> Void) -> some View {
        Dial(name, db, -18...18, "dB", end: model.endStep, set: set)
        HStack { Text("at").font(.system(size: 11.5)).foregroundStyle(Tone.secondary).accessibilityHidden(true); Spacer(); ValueEntry("\(name) at", hz, in: range, bare: true) { setHz($0); return nil }.frame(width: 58); Text("Hz").font(.system(size: 11)).foregroundStyle(Tone.secondary).frame(width: 25, alignment: .leading).accessibilityHidden(true) }
    }
    private func effect(_ title: String, _ on: Bool, _ note: String, _ set: @escaping (Bool) -> Void, @ViewBuilder _ more: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Switch(title, on) { set($0); model.endStep() }.help(note)
            if on { more() } else { Text(note).font(.system(size: 11.5)).foregroundStyle(Tone.secondary).accessibilityHidden(true) }
        }
        .padding(10).background(.white.opacity(on ? 0.1 : 0.05), in: .rect(cornerRadius: 10))
    }
}
/// What the equaliser does to low and high tones.
private struct Curve: View {
    let effects: Effects, rate: Int, colour: Color
    var body: some View {
        let q = effects.equaliser, rate = rate, colour = colour
        SwiftUI.Canvas { g, s in
            for hz in [100.0, 1000, 10_000] { let x = s.width * log(hz / 20) / log(1000); g.fill(Path(CGRect(x: x, y: 0, width: 1, height: s.height)), with: .color(.white.opacity(0.15))); g.draw(Text(hz < 1000 ? "100" : "\(Int(hz / 1000))k").font(.system(size: 9)).foregroundStyle(.white.opacity(0.6)), at: CGPoint(x: x + 9, y: s.height - 6)) }
            g.fill(Path(CGRect(x: 0, y: s.height / 2, width: s.width, height: 1)), with: .color(.white.opacity(0.25)))
            var p = Path()
            for i in 0...Int(s.width / 2) { let x = Double(i) * 2, hz = 20 * pow(1000, x / s.width), db = decibels(q.response(hz, rate: rate)), y = s.height / 2 * (1 - min(max(db / 20, -1), 1)); i == 0 ? p.move(to: CGPoint(x: x, y: y)) : p.addLine(to: CGPoint(x: x, y: y)) }
            g.stroke(p, with: .color(colour), lineWidth: 2)
        }
        .background(.black.opacity(0.2), in: .rect(cornerRadius: 7)).accessibilityHidden(true)
    }
}

// MARK: Recording

private struct RecordTab: View {
    let model: AudioModel
    @State private var devices: [InputDevice] = []
    var body: some View {
        let c = model.choice, d = devices.first { $0.id == c.device }, n = d?.channels ?? devices.first?.channels ?? 1
        VStack(alignment: .leading, spacing: 11) {
            Heading("Recording")
            Hint("Goes onto the track in use" + (model.track.map { ", “\($0.name)”" } ?? "") + ". What was there becomes another take and stays in the project.")
            Pick("Microphone", c.device, [("As set in macOS", String?.none)] + devices.map { ($0.name, Optional($0.id)) } + (c.device != nil && d == nil ? [("Not connected", c.device)] : [])) { model.choice.device = $0; model.choice.first = 0 }
            Choice("Channels", ["Mono", "Stereo"], c.isStereo ? 1 : 0) { model.choice.isStereo = $0 == 1; model.choice.first = 0 }
            if d != nil, n > (c.isStereo ? 2 : 1) {
                Pick("Input", c.first, stride(from: 0, to: n - (c.isStereo ? 1 : 0), by: c.isStereo ? 2 : 1).map { (c.isStereo ? "\($0 + 1) and \($0 + 2)" : "\($0 + 1)", $0) }) { model.choice.first = $0 }
            }
            Choice("Count-in", ["None", "1 bar", "2 bars"], model.countIn) { model.countIn = $0 }
            Hint("\(model.project.beat.beats) beats at \(Texts.number(model.project.beat.tempo)) a minute. You set the tempo under Project.")
            ValueEntry("Move recordings earlier by", model.shift, in: -500...500, unit: "ms") { model.shift = $0; return nil }
            Hint("Only when a recording comes a little too late against the other tracks.")
            Line()
            Hint("Use headphones: otherwise the microphone hears the other tracks. The microphone is on only while you record. macOS asks you the first time.")
        }
        // Looking at the list opens no microphone
        .onAppear { devices = model.recorder.input.devices() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in devices = model.recorder.input.devices() }
    }
}

// MARK: Project

private struct ProjectTab: View {
    let model: AudioModel, actions: DocumentActions
    var body: some View {
        let p = model.project
        VStack(alignment: .leading, spacing: 11) {
            ForEach(p.sounds.filter { model.missing[$0.id] != nil }.prefix(100)) { s in
                VStack(alignment: .leading, spacing: 5) {
                    Text("“\(s.name)” is missing").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Tone.warning)
                    Hint((model.missing[s.id] ?? "") + " Its clips keep their places and are silent.")
                    Wide("Choose Its File…", "folder") { actions.find(s.id) }
                }
                .padding(9).background(.white.opacity(0.08), in: .rect(cornerRadius: 9))
            }
            Heading("All together")
            Dial("Volume", p.master.volume, Limits.volume, "dB", end: model.endStep) { v in model.change("Volume of Everything") { $0.master.volume = v } }
            Switch("Never too loud (limiter)", p.master.limits) { on in model.change("Limiter") { $0.master.limits = on }; model.endStep() }
            if p.master.limits { Dial("Highest peak", p.master.ceiling, -12...0, "dB", step: 0.1, end: model.endStep) { v in model.change("Limiter") { $0.master.ceiling = v } } }
            Wide("Measure the Loudness", "gauge.with.needle") { Task { await model.measure() } }.disabled(p.heardLength == 0)
            if let m = model.measured {
                Text((m.loudness.map { "\($0.formatted(.number.precision(.fractionLength(1)))) LUFS" } ?? "Too quiet to measure") + ", highest peak \(m.truePeak.isFinite ? m.truePeak.formatted(.number.precision(.fractionLength(1))) : "–") dB" + (m.revision == model.revision ? "" : " (before the last changes)")).font(.system(size: 12.5, weight: .medium)).fixedSize(horizontal: false, vertical: true)
                Hint("Podcasts are usually at −16 LUFS, music services at −14. The export can bring it there by itself.")
            }
            Line()
            Heading("Beat")
            HStack(alignment: .top, spacing: 10) {
                ValueEntry("Beats a minute", p.beat.tempo, in: 30...300) { v in model.change("Tempo") { $0.beat.tempo = v } }
                Pick("Beats in a bar", p.beat.beats, [2, 3, 4, 5, 6, 7, 8].map { ("\($0)", $0) }) { v in model.change("Beats") { $0.beat.beats = v }; model.endStep() }
            }
            Switch("Show beats instead of seconds", model.showsBeats) { model.showsBeats = $0 }
            Line()
            Heading("Markers")
            if p.markers.isEmpty { Hint("M adds one at the play position.") }
            ForEach(p.markers.prefix(200)) { m in
                HStack(spacing: 6) {
                    Button(TimeText.short(m.at, p.rate)) { model.go(to: m.at); model.reveal(m.at) }.buttonStyle(.plain).font(.system(size: 12).monospacedDigit()).foregroundStyle(Palette.sea.bright).frame(width: 52, alignment: .leading).accessibilityLabel("Go to \(m.name)")
                    TextEntry(title: "Name of the marker at \(TimeText.short(m.at, p.rate))", text: m.name, inTable: true) { n in model.attempt("Rename Marker", key: "marker \(m.id)", typed: true) { p in if let i = p.markers.firstIndex(where: { $0.id == m.id }) { p.markers[i].name = n } } }
                    Button { model.attempt("Delete Marker") { $0.markers.removeAll { $0.id == m.id } } } label: { Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).frame(width: 20, height: 22).contentShape(Rectangle()) }.buttonStyle(.plain).accessibilityLabel("Delete marker \(m.name)")
                }
            }
            Line()
            Heading("Sounds")
            if p.sounds.isEmpty { Hint("None yet.") }
            let there = p.sounds.filter { model.missing[$0.id] == nil }, used = Set(p.tracks.flatMap { $0.clips.map(\.sound) })
            ForEach(there.prefix(60)) { s in
                HStack(spacing: 5) {
                    Image(systemName: s.isRecording ? "mic" : "waveform").font(.system(size: 10)).foregroundStyle(Tone.secondary).accessibilityHidden(true)
                    Text(s.name).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 2)
                    if used.contains(s.id) { Text(TimeText.short(s.length, p.rate)).font(.system(size: 11).monospacedDigit()).foregroundStyle(Tone.secondary) } else { Button("Use") { model.use(s) }.buttonStyle(.plain).font(.system(size: 12, weight: .semibold)).foregroundStyle(Palette.sea.bright).help("Put it at the play position").accessibilityLabel("Use \(s.name)") }
                }
            }
            if there.count > 60 { Hint("and \(there.count - 60) more") }
            Wide("Bring In Sound Files…", "square.and.arrow.down", action: actions.bring)
            if !model.unused.isEmpty { Wide("Clean Up \(model.unused.count) Unused…", "trash", action: actions.cleanUp) }
            Line()
            Heading("Information")
            info("Title", \.title); info("By", \.artist); info("Album or series", \.album); info("Year", \.year)
            TextEntry(title: "Comment", text: p.info.comment, lines: 2...5) { v in model.change("Information") { $0.info.comment = v } }
            Hint("Goes into an exported file only when you say so there.")
            Line()
            if p.sounds.isEmpty, p.markers.isEmpty, p.tracks.allSatisfy({ $0.clips.isEmpty && $0.line.isEmpty }) {
                Pick("Sample rate", p.rate, Limits.rates.map { ("\(Texts.number(Double($0) / 1000)) kHz", $0) }) { r in model.attempt("Sample Rate") { $0.rate = r } }
            } else { Hint("The project works with \(Texts.number(Double(p.rate) / 1000)) kHz. Sounds with another sample rate are converted when they come in.") }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    private func info(_ title: String, _ path: WritableKeyPath<Info, String> & Sendable) -> some View {
        TextEntry(title: title, text: model.project.info[keyPath: path]) { v in model.attempt("Information", key: "info \(title)", typed: true) { $0.info[keyPath: path] = v } }
    }
}

// MARK: Long silences

private struct QuietView: View {
    let model: AudioModel, holder: CanvasHolder
    var body: some View {
        if let q = model.quiet {
            VStack(alignment: .leading, spacing: 12) {
                Heading("Remove long silences")
                Hint("What is red goes, on all tracks at once, so that they stay together.")
                Dial("Quieter than", q.settings.threshold, -80...(-15), "dB", step: 1) { var s = q.settings; s.threshold = $0; model.setQuiet(s) }
                Dial("Longer than", q.settings.shortest, 0.2...10, "s", step: 0.1) { var s = q.settings; s.shortest = $0; model.setQuiet(s) }
                Dial("Keep at each side", q.settings.keeps, 0...2, "s", step: 0.05) { var s = q.settings; s.keeps = $0; model.setQuiet(s) }
                Text(!q.isReady ? "Looking…" : q.found.isEmpty ? "There is no silence like this." : "\(q.found.count) silences, together \(TimeText.spoken(q.saved, model.rate)).").font(.system(size: 13, weight: .medium)).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button("Remove") { model.removeQuiet(); holder.focus() }.buttonStyle(.chip).disabled(!q.isReady || q.found.isEmpty)
                    Button("Cancel") { model.closeQuiet(); holder.focus() }.buttonStyle(.chip)
                }
                Hint("You can undo it. The sounds themselves stay whole.")
            }
        }
    }
}

// MARK: Export

struct ExportView: View {
    let model: AudioModel, actions: DocumentActions
    @State private var s: ExportSettings
    @State private var what: DocumentWindow.Wish.What
    init(model: AudioModel, actions: DocumentActions) { self.model = model; self.actions = actions; _s = State(initialValue: model.export); _what = State(initialValue: model.stretch != nil ? .selected : .whole) }
    private var kinds: [ExportSettings.Kind] { ExportSettings.Kind.allCases }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Export").font(.system(size: 22, weight: .light)).accessibilityAddTraits(.isHeader)
            Choice("What", ["Whole project"] + (model.stretch != nil ? ["Selected time"] : []) + ["Each track"], what == .whole ? 0 : what == .selected ? 1 : model.stretch != nil ? 2 : 1) { what = $0 == 0 ? .whole : $0 == 1 && model.stretch != nil ? .selected : .tracks }
            Choice("Kind of file", kinds.map(\.title), kinds.firstIndex(of: s.kind)) { s.kind = kinds[$0]; if !s.kind.bits.isEmpty, !s.kind.bits.contains(s.bits) { s.bits = 24 } }
            Hint(Self.about(s.kind) + (ExportSettings.canWriteMP3 ? "" : " macOS cannot write MP3; M4A plays on nearly everything that plays MP3."))
            HStack(alignment: .top, spacing: 12) {
                if s.kind == .m4a { Pick("Quality", s.kbps, [96, 128, 160, 192, 256, 320].map { ("\($0) kbit/s", $0) }) { s.kbps = $0 } } else { Pick("Bit depth", s.bits, s.kind.bits.map { ($0 == 32 ? "32 bit (float)" : "\($0) bit", $0) }) { s.bits = $0 } }
                Pick("Sample rate", s.rate, [("As the project", Int?.none)] + Limits.rates.filter { s.kind != .m4a || $0 <= 48_000 }.map { ("\(Texts.number(Double($0) / 1000)) kHz", Optional($0)) }) { s.rate = $0 }
            }
            Pick("Loudness", s.target, [("As you hear it", Double?.none), ("−16 LUFS, podcasts", -16), ("−14 LUFS, music services", -14), ("−23 LUFS, radio and television", -23), ("−19 LUFS, podcasts in mono", -19)]) { s.target = $0 }.disabled(what == .tracks)
            if what == .tracks { Hint("Each track is written as it is heard in the mix, without the volume and limiter of everything. So they can be put together again elsewhere.") }
            Switch("Write title and other information into the file", s.writesInfo) { s.writesInfo = $0 }.disabled(model.project.info.isEmpty)
            Hint(model.project.info.isEmpty ? "There is none. You can write it under Project." : s.writesInfo ? "Title, by, album, year and comment go in. Look at them before you give the file away." : "The file says nothing about you or the project.")
            if model.isBefore { Text("You hear the tracks without cleaning at the moment. The export has the cleaning.").font(.system(size: 12.5, weight: .medium)).foregroundStyle(Tone.warning) }
            HStack { Spacer(); Button("Cancel") { model.showsExport = false }.buttonStyle(.chip).keyboardShortcut(.cancelAction); Button(what == .tracks ? "Choose Folder…" : "Export…") { model.export = s; actions.export(.init(settings: s, what: what)) }.buttonStyle(.chip).keyboardShortcut(.defaultAction) }
        }
        .padding(24).frame(width: 470).background(Backdrop(.sea))
    }
    private static func about(_ k: ExportSettings.Kind) -> String {
        switch k { case .wav: "Keeps everything. Every sound program reads it."; case .aiff: "Keeps everything, as WAV does."; case .m4a: "Small, for listening and for podcasts."; case .flac: "Keeps everything and is about half as large as WAV." }
    }
}
