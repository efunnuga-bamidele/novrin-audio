import AudioCore
import NovrinUI
import SwiftUI

/// What the document window can do. Set by the window.
@MainActor final class DocumentActions {
    var save: () -> Void = {}, saveAs: () -> Void = {}, replace: () -> Void = {}, readAgain: () -> Void = {}, bring: () -> Void = {}, cleanUp: () -> Void = {}
    var find: (Int) -> Void = { _ in }
    var export: (DocumentWindow.Wish) -> Void = { _ in }
}

struct RootView: View {
    @Bindable var model: AudioModel
    let keeper: Keeper
    let holder: CanvasHolder
    let actions: DocumentActions

    var body: some View {
        ZStack(alignment: .top) {
            Backdrop(.sea)
            VStack(spacing: 9) {
                if let p = keeper.problem { ProblemView(problem: p, actions: actions) }
                if !model.found.isEmpty { FoundView(model: model) }
                if model.showsStart { StartView(model: model, actions: actions, holder: holder) } else {
                    Bar(model: model, holder: holder)
                    HStack(spacing: 12) {
                        HStack(spacing: 0) {
                            Heads(model: model, holder: holder).frame(width: 196)
                            CanvasView(model: model, holder: holder)
                        }
                        .clipShape(.rect(cornerRadius: 12)).overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Tone.edge))
                        Inspector(model: model, holder: holder, actions: actions).frame(width: 292)
                    }
                }
                StatusLine(model: model)
            }
            .padding(EdgeInsets(top: 42, leading: 14, bottom: 10, trailing: 14))
            HStack(spacing: 6) {
                Text(keeper.name).font(.system(size: 13, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                Text(state).font(.system(size: 12)).foregroundStyle(keeper.problem == nil ? Tone.secondary : Tone.warning)
            }
            .frame(maxWidth: 460).frame(height: 40).accessibilityElement(children: .combine)
        }
        .ignoresSafeArea()
        .sheet(isPresented: $model.showsExport) { ExportView(model: model, actions: actions).foregroundStyle(.white).tint(Palette.sea.bright).environment(\.palette, .sea).environment(\.colorScheme, .dark) }
        .foregroundStyle(.white)
        .tint(Palette.sea.bright)
        .environment(\.palette, .sea)
        .environment(\.colorScheme, .dark)
    }
    private var state: String {
        if keeper.problem != nil { return "not saved" }
        if keeper.isHome { return model.showsStart ? "" : "no place yet, kept safe by the app" }
        return keeper.hasUnsaved ? "saving…" : "saved"
    }
}

private struct Notice<Buttons: View>: View {
    let text: String, symbol: String
    @ViewBuilder let buttons: Buttons
    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: symbol).foregroundStyle(Tone.warning).accessibilityHidden(true)
            Text(text).font(.system(size: 13, weight: .medium)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            buttons
        }
        .padding(11).background(Palette.sea.dark.opacity(0.75), in: .rect(cornerRadius: 12))
    }
}
private struct ProblemView: View {
    let problem: Keeper.Problem
    let actions: DocumentActions
    var body: some View {
        Notice(text: problem.text, symbol: "exclamationmark.triangle.fill") {
            Button("Save as New…", action: actions.saveAs).buttonStyle(.chip)
            switch problem.kind {
            case .changedOutside:
                Button("Open the Other Version", action: actions.readAgain).buttonStyle(.chip)
                Button("Replace It", action: actions.replace).buttonStyle(.chip)
            default: Button("Try Again", action: actions.save).buttonStyle(.chip)
            }
        }
    }
}
/// Recordings that are in the project's folder, but not in the project: the app stopped while they ran.
private struct FoundView: View {
    let model: AudioModel
    var body: some View {
        if let f = model.found.first {
            Notice(text: "A recording of \(TimeText.spoken(f.length, model.rate))\(f.place.map { " for the track “\($0.track)”" } ?? "") was not finished when the app stopped. It is still there." + (model.found.count > 1 ? " \(model.found.count - 1) more." : ""), symbol: "waveform.badge.exclamationmark") {
                Button("Bring It Back") { Task { await model.take(f) } }.buttonStyle(.chip)
                Button("Later") { model.forget(f) }.buttonStyle(.chip).help("It stays in the project’s folder and is offered again the next time")
            }
        }
    }
}

private struct StatusLine: View {
    let model: AudioModel
    var body: some View {
        HStack(spacing: 10) {
            if let b = model.busy {
                Text(b.title).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                ProgressView(value: min(1, max(0, b.part))).frame(maxWidth: 260).accessibilityLabel(b.title)
                Button("Stop") { b.flag.stop() }.buttonStyle(.chip)
            } else if model.recorder.isRefused {
                Text(model.said).font(.system(size: 12.5)).lineLimit(2)
                Button("Open System Settings") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!) }.buttonStyle(.chip)
            } else {
                Text(model.said.isEmpty ? usual : model.said).font(.system(size: 12.5)).foregroundStyle(model.said.isEmpty ? Tone.secondary : .white).lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: 30)
    }
    private var usual: String {
        if model.showsStart { return "Nothing leaves this Mac. The microphone is used only while you record." }
        if model.showsLines { return "Click a volume line to add a point, then drag the point. Delete takes it away." }
        return "Space plays, R records, S splits. Drag the bar of a clip to move it, its edges to trim it, its picture to select time."
    }
}

// MARK: Start

private struct StartView: View {
    let model: AudioModel, actions: DocumentActions, holder: CanvasHolder
    var body: some View {
        VStack(spacing: 24) {
            EmblemView(.tracks).frame(width: 130)
            VStack(spacing: 6) {
                Text("Novrin Audio").font(.system(size: 34, weight: .light)).accessibilityAddTraits(.isHeader)
                Text("Record, clean and edit sound on several tracks. Begin with:").font(.system(size: 15)).foregroundStyle(Tone.secondary)
            }
            HStack(alignment: .top, spacing: 14) {
                tile("mic.fill", "One voice", "A track with the usual cleaning for speech") { model.begin(["Voice"], voice: true) }
                tile("person.2.fill", "A conversation", "Two voices and a track for music") { model.begin(["Voice 1", "Voice 2"], voice: true); model.attempt("Add Track") { _ = $0.addTrack("Music") }; model.pick(track: model.project.tracks.first?.id) }
                tile("music.note", "Music", "Four empty tracks, beats and a count-in") { model.begin(["Track 1", "Track 2", "Track 3", "Track 4"]); model.showsBeats = true; model.countIn = 1 }
                tile("square.and.arrow.down", "Sound files", "Each file on a track of its own") { actions.bring() }
            }
            .frame(maxWidth: 940)
            Hint("Your sound files are copied and stay as they are. To open a project of yours, choose File, Open.").multilineTextAlignment(.center).frame(maxWidth: 460)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    private func tile(_ symbol: String, _ title: String, _ note: String, _ action: @escaping () -> Void) -> some View {
        Button { action(); Task { holder.focus() } } label: {
            VStack(alignment: .leading, spacing: 9) {
                Image(systemName: symbol).font(.system(size: 25, weight: .light)).frame(height: 34).accessibilityHidden(true)
                Text(title).font(.system(size: 15, weight: .semibold))
                Text(note).font(.system(size: 12)).foregroundStyle(Tone.secondary).lineLimit(2, reservesSpace: true).multilineTextAlignment(.leading)
            }
            .padding(15).frame(maxWidth: .infinity, alignment: .leading)
            .background(.white.opacity(0.1), in: .rect(cornerRadius: 16)).overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Tone.edge)).contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityLabel("\(title). \(note)")
    }
}

// MARK: Bar

private struct Bar: View {
    let model: AudioModel, holder: CanvasHolder
    var body: some View {
        HStack(spacing: 6) {
            IconButton(symbol: "backward.end.fill", help: "Go to the start") { model.go(to: 0); model.reveal(0); holder.focus() }.disabled(model.isRecording)
            PlayButton(model: model, holder: holder)
            Button { model.record(); holder.focus() } label: {
                ZStack {
                    RoundedRectangle(cornerRadius: 9).fill(model.isRecording ? Color(hex: 0xD9342B) : .white.opacity(0.12)).overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(.white.opacity(0.14)))
                    if model.isRecording { RoundedRectangle(cornerRadius: 2).fill(.white).frame(width: 11, height: 11) } else { Circle().fill(Color(hex: 0xFF5A4E)).frame(width: 13, height: 13) }
                }
                .frame(width: 44, height: 30).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help(model.isRecording ? "Stop recording (space)" : "Record onto the track in use (R)").accessibilityLabel(model.isRecording ? "Stop recording" : "Record")
            .disabled(model.busy != nil || model.isTaking)
            IconButton(symbol: "repeat", help: "Repeat while playing", isOn: model.repeats) { model.repeats.toggle(); holder.focus() }
            Clock(model: model).padding(.horizontal, 4)
            Meters(model: model)
            Choice("Cleaning", ["Before", "After"], model.isBefore ? 0 : 1, hasTitle: false) { model.isBefore = $0 == 0; holder.focus() }.frame(width: 122).help("Listen without and with the cleaning")
            Spacer(minLength: 2)
            IconButton(symbol: "arrow.uturn.backward", help: "Undo" + (model.undoTitle.map { " \($0)" } ?? "")) { model.undo(); holder.focus() }.disabled(model.undoTitle == nil || model.isRecording)
            IconButton(symbol: "arrow.uturn.forward", help: "Redo" + (model.redoTitle.map { " \($0)" } ?? "")) { model.redo(); holder.focus() }.disabled(model.redoTitle == nil || model.isRecording)
            IconButton(symbol: "scissors", help: "Split at the play position (S)") { model.split(); holder.focus() }.disabled(model.isRecording)
            IconButton(symbol: "point.topleft.down.to.point.bottomright.curvepath", help: "Volume lines (V)", isOn: model.showsLines) { model.showsLines.toggle(); holder.focus() }
            IconButton(symbol: "dot.squareshape.split.2x2", help: "Catch on edges, markers and beats", isOn: model.snaps) { model.snaps.toggle(); holder.focus() }
            IconButton(symbol: "minus.magnifyingglass", help: "Zoom out") { holder.canvas?.zoom(by: 0.5); holder.focus() }
            IconButton(symbol: "plus.magnifyingglass", help: "Zoom in") { holder.canvas?.zoom(by: 2); holder.focus() }
            IconButton(symbol: "arrow.left.and.right.square", help: "Whole project") { holder.canvas?.fit(); holder.focus() }
            Button("Export…") { model.showsExport = true }.buttonStyle(.chip).disabled(model.isRecording || model.busy != nil || model.project.heardLength == 0)
        }
    }
}
private struct PlayButton: View {
    let model: AudioModel, holder: CanvasHolder
    var body: some View {
        IconButton(symbol: model.live.isPlaying ? "stop.fill" : "play.fill", help: model.live.isPlaying ? "Stop" : "Play", width: 44) { model.playOrStop(); holder.focus() }
    }
}
private struct Clock: View {
    let model: AudioModel
    var body: some View {
        let t = model.isPlaying ? model.live.time : model.cursor
        VStack(alignment: .leading, spacing: 0) {
            Text(TimeText.full(t, model.rate)).font(.system(size: 18, weight: .medium).monospacedDigit()).lineLimit(1)
            Text(below).font(.system(size: 10.5).monospacedDigit()).foregroundStyle(model.isRecording ? Color(hex: 0xFFB4A8) : Tone.secondary).lineLimit(1)
        }
        .frame(width: 118, alignment: .leading).accessibilityElement(children: .ignore).accessibilityLabel("Play position").accessibilityValue(TimeText.spoken(max(0, t), model.rate))
    }
    private var below: String {
        switch model.recorder.phase {
        case .asking: "Waiting for your yes"
        case .opening: "Opening microphone"
        case .on: model.live.time < model.cursor ? "Count-in" : "Recording"
        case .stopping: "Finishing"
        case .off: model.stretch.map { "Selected \(TimeText.full($0.length, model.rate))" } ?? "of \(TimeText.full(model.project.length, model.rate))"
        }
    }
}
/// How loud it is now, left and right, and how loud it has been.
private struct Meters: View {
    let model: AudioModel
    var body: some View {
        let l = model.live, on = model.isRecording
        HStack(spacing: 8) {
            VStack(spacing: 3) {
                if on { LevelBar(level: model.recorder.level).frame(height: 13) } else { LevelBar(level: l.left).frame(height: 5); LevelBar(level: l.right).frame(height: 5) }
            }
            .frame(width: 86)
            VStack(alignment: .leading, spacing: 0) {
                Text(on ? "Input" : l.shortTerm.map { "\(Self.one($0)) LUFS" } ?? "– LUFS").font(.system(size: 11.5, weight: .medium).monospacedDigit())
                Text(on ? Self.peak(Double(model.recorder.level)) : l.integrated.map { "all \(Self.one($0))" } ?? "loudness").font(.system(size: 10.5).monospacedDigit()).foregroundStyle(Tone.secondary)
            }
            .lineLimit(1).frame(width: 72, alignment: .leading)
        }
        .help(on ? "What comes from the microphone. Let the loudest parts reach about −12 dB." : "Loudness of the last 3 seconds, and since the start of playing")
        .accessibilityElement(children: .ignore).accessibilityLabel(on ? "Input level" : "Loudness").accessibilityValue(on ? Self.peak(Double(model.recorder.level)) : l.shortTerm.map { "\(Self.one($0)) LUFS" } ?? "nothing is playing")
    }
    static func one(_ x: Double) -> String { x > -100 && x.isFinite ? x.formatted(.number.precision(.fractionLength(1))) : "–" }
    static func peak(_ x: Double) -> String { x <= 0.00001 ? "silent" : "\(one(decibels(x))) dB" }
}
struct LevelBar: View {
    let level: Float
    var body: some View {
        GeometryReader { g in
            // From −60 dB to 0
            let db = level > 0 ? 20 * log10(Double(level)) : -120, p = min(1, max(0, (db + 60) / 60))
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.14))
                Capsule().fill(LinearGradient(stops: [.init(color: Color(hex: 0x54D9A8), location: 0), .init(color: Color(hex: 0x9CF2A0), location: 0.72), .init(color: Color(hex: 0xFFD067), location: 0.86), .init(color: Color(hex: 0xFF5A4E), location: 1)], startPoint: .leading, endPoint: .init(x: 1, y: 0.5)))
                    .mask(alignment: .leading) { Rectangle().frame(width: g.size.width * p) }
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: Heads of the tracks

private struct Heads: View {
    let model: AudioModel, holder: CanvasHolder
    var body: some View {
        VStack(spacing: 0) {
            Button { model.addTrack(); holder.focus() } label: { Label("Add Track", systemImage: "plus").font(.system(size: 12.5, weight: .semibold)).frame(maxWidth: .infinity).frame(height: 28).background(.white.opacity(0.12), in: .rect(cornerRadius: 8)).contentShape(Rectangle()) }
                .buttonStyle(.plain).padding(.horizontal, 8).frame(height: TrackCanvas.ruler).disabled(model.isRecording || model.project.tracks.count >= Limits.tracks)
            GeometryReader { g in
                let all = model.shown.tracks
                ZStack(alignment: .topLeading) {
                    ForEach(Array(all.enumerated()), id: \.element.id) { i, t in
                        let y = Double(i) * holder.row - holder.top
                        if y > -holder.row, y < g.size.height { Head(model: model, holder: holder, track: t).frame(width: g.size.width, height: holder.row).offset(y: y) }
                    }
                }
            }
            .clipped()
        }
        .background(Palette.sea.dark.opacity(0.55))
    }
}
private struct Head: View {
    let model: AudioModel, holder: CanvasHolder, track: Track
    var body: some View {
        let on = track.id == model.trackID, t = track
        HStack(spacing: 7) {
            RoundedRectangle(cornerRadius: 2).fill(TrackColours.ui(t.colour)).frame(width: 4).padding(.vertical, 8).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Button { model.pick(track: t.id); model.tab = .track; holder.focus() } label: {
                    HStack(spacing: 4) {
                        Text(t.name.isEmpty ? "Track" : t.name).font(.system(size: 13, weight: on ? .semibold : .medium)).lineLimit(1).truncationMode(.tail)
                        Spacer(minLength: 0)
                        if t.effects.isAnyOn { Image(systemName: "wand.and.stars").font(.system(size: 10)).foregroundStyle(Tone.secondary).help("This track is cleaned") }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityLabel("Track \(t.name)\(t.effects.isAnyOn ? ", is cleaned" : "")").accessibilityAddTraits(on ? .isSelected : [])
                HStack(spacing: 5) {
                    small("M", "Mute \(t.name)", t.isMuted, Color(hex: 0xFFB44A)) { model.change(track: t.id, "Mute") { $0.isMuted.toggle() } }
                    small("S", "Solo \(t.name)", t.isSolo, Color(hex: 0x7BE08E)) { model.change(track: t.id, "Solo") { $0.isSolo.toggle() } }
                    Spacer(minLength: 0)
                    Text(t.volume <= Limits.volume.lowerBound ? "off" : "\(t.volume > 0 ? "+" : "")\(Texts.number(t.volume)) dB").font(.system(size: 11).monospacedDigit()).foregroundStyle(Tone.secondary).accessibilityHidden(true)
                }
                Slider(value: Binding { FaderScale.place(t.volume) } set: { let v = FaderScale.db($0); if v != t.volume { model.change(track: t.id, "Volume") { $0.volume = v } } }, in: 0...1) { if !$0 { model.endStep(); holder.focus() } }
                    .controlSize(.mini).accessibilityLabel("Volume of \(t.name)").accessibilityValue("\(Texts.number(t.volume)) dB")
                HeadMeter(model: model, id: t.id)
            }
        }
        .padding(.leading, 6).padding(.trailing, 9).padding(.vertical, 6)
        .background(.white.opacity(on ? 0.13 : 0))
        .overlay(alignment: .bottom) { Rectangle().fill(.white.opacity(0.12)).frame(height: 1) }
        .contentShape(Rectangle()).onTapGesture { model.pick(track: t.id); holder.focus() }
    }
    private func small(_ s: String, _ help: String, _ on: Bool, _ colour: Color, _ action: @escaping () -> Void) -> some View {
        Button { action(); model.endStep(); holder.focus() } label: { Text(s).font(.system(size: 11, weight: .bold)).foregroundStyle(on ? .black : .white).frame(width: 25, height: 20).background(on ? colour : .white.opacity(0.13), in: .rect(cornerRadius: 5)).contentShape(Rectangle()) }
            .buttonStyle(.plain).help(help).accessibilityLabel(help).accessibilityAddTraits(on ? .isSelected : [])
    }
}
/// More room near 0 dB, as on a mixing desk.
enum FaderScale {
    static func place(_ db: Double) -> Double { db >= 0 ? 0.75 + db / 12 * 0.25 : 0.75 * (1 - (min(60, -db) / 60).squareRoot()) }
    static func db(_ p: Double) -> Double { let x = p >= 0.75 ? (p - 0.75) / 0.25 * 12 : -60 * pow(1 - p / 0.75, 2); return abs(x) < 0.3 ? 0 : (x * 10).rounded() / 10 }
}
private struct HeadMeter: View {
    let model: AudioModel, id: Int
    var body: some View {
        let recorded = model.isRecording && model.recorder.track == id, l = recorded ? model.recorder.level : max(model.live.tracks[id]?.l ?? 0, model.live.tracks[id]?.r ?? 0)
        LevelBar(level: l).frame(height: 4)
    }
}
