import AppKit
import AudioCore
import NovrinUI
import Observation
import SwiftUI

struct CanvasView: NSViewRepresentable {
    let model: AudioModel
    let holder: CanvasHolder
    func makeNSView(context: Context) -> TrackCanvas { let c = TrackCanvas(model, holder); c.onCommand = holder.onCommand; holder.canvas = c; return c }
    func updateNSView(_ view: TrackCanvas, context: Context) { holder.canvas = view }
}
/// Lets buttons and menus reach the canvas, and keeps the heads of the tracks beside their tracks.
@MainActor @Observable final class CanvasHolder {
    @ObservationIgnored weak var canvas: TrackCanvas?
    @ObservationIgnored var onCommand: (Command) -> Void = { _ in }
    /// How far the tracks are scrolled down.
    var top = 0.0
    var row = 108.0
    func focus() { if let canvas { canvas.window?.makeFirstResponder(canvas) } }
}

/// Colours of the tracks, in light and dark.
enum TrackColours {
    static let all: [UInt32] = [0x2AA79B, 0xE08A3C, 0x5B8DEF, 0xC85FA8, 0x7FA83A, 0x9A74E8, 0xD9635B, 0x4FA3C7, 0xB99A35, 0x6F8F86, 0xA8745A, 0x7787A0]
    static func ns(_ i: Int) -> NSColor { NSColor(Color(hex: all[i % all.count])) }
    static func ui(_ i: Int) -> Color { Color(hex: all[i % all.count]) }
}

/// The tracks over time: ruler, clips with their sound, volume lines, markers.
/// The sound is drawn from pictures that were made before; nothing is read from the disk while drawing.
final class TrackCanvas: NSView, NSMenuItemValidation {
    let model: AudioModel, holder: CanvasHolder
    /// Samples for each point, and the first sample that is seen.
    private(set) var scale = 200.0
    private(set) var left = 0.0
    private var isFitted = true, isDirty = false
    static let ruler = 40.0, bar = 17.0, scroller = 14.0, takes = 20.0

    enum Part: Equatable { case ruler, marker(Int), bar(Int), edge(Int, start: Bool), fade(Int, start: Bool), wave(Int, track: Int), lane(Int), point(Int, at: Int), line(Int), scroller, nothing }
    private enum Grab { case part(Part), scroll(from: Double, x: Double) }
    private var pressed: (grab: Grab, at: Int, view: CGPoint, only: Int?)?
    private var hasMoved = false
    private var caught: Int?
    private let head = Head()
    /// Set by the window.
    var onCommand: (Command) -> Void = { _ in }

    init(_ model: AudioModel, _ holder: CanvasHolder) {
        self.model = model; self.holder = holder
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        head.canvas = self
        addSubview(head)
        registerForDraggedTypes([.fileURL])
        model.onTick = { [weak self] in self?.tick() }
        model.reveal = { [weak self] in self?.reveal($0) }
        watch()
    }
    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { bounds.fill() }

    /// Draws again when something changes that it shows.
    private func watch() {
        withObservationTracking {
            _ = (model.shown.format, model.revision, model.picked, model.trackID, model.stretch, model.isLight, model.pictures, model.showsBeats, model.showsLines, model.missing.count)
            _ = (model.quiet?.found.count, model.quiet?.isReady, model.point?.at, model.cursor, model.recorder.phase, model.recorder.frames, holder.top, holder.row)
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if !self.model.isPlaying, self.isFitted { self.fit() }
                self.keepInside()
                self.needsDisplay = true
                self.tick()
                self.watch()
            }
        }
    }

    // MARK: Places

    private var rate: Double { Double(model.rate) }
    func x(_ t: Int) -> Double { (Double(t) - left) / scale }
    func time(_ x: Double) -> Int { Int((left + x * scale).rounded()) }
    private func y(row i: Int) -> Double { Self.ruler + Double(i) * holder.row - holder.top }
    private func row(_ y: Double) -> Int? { let i = Int(floor((y - Self.ruler + holder.top) / holder.row)); return y >= Self.ruler && model.shown.tracks.indices.contains(i) ? i : nil }
    /// Where a clip lies. Other takes are a narrow strip below.
    func rect(_ c: Clip, row i: Int) -> CGRect {
        let t = model.shown.tracks[i], strip = t.clips.contains(where: \.isOff) ? Self.takes : 0, top = y(row: i) + 3, h = holder.row - 7
        let a = x(c.start), w = max(1, Double(c.length) / scale)
        return c.isOff ? CGRect(x: a, y: top + h - strip + 2, width: w, height: strip - 2) : CGRect(x: a, y: top, width: w, height: h - strip)
    }
    private func wave(_ r: CGRect) -> CGRect { CGRect(x: r.minX, y: r.minY + Self.bar, width: r.width, height: max(1, r.height - Self.bar)) }
    /// The volume line lies between +12 dB at the top and silence at the bottom, with 0 dB at three quarters.
    private func lineY(_ db: Double, row i: Int) -> Double { let top = y(row: i) + 6, h = holder.row - 14; return top + h * (db >= 0 ? 0.25 * (1 - db / 12) : 0.25 + 0.75 * min(1, -db / 60).squareRoot()) }
    private func lineDB(_ y: Double, row i: Int) -> Double {
        let top = self.y(row: i) + 6, h = holder.row - 14, p = min(max(0, (y - top) / h), 1)
        let db = p <= 0.25 ? 12 * (1 - p / 0.25) : -60 * pow((p - 0.25) / 0.75, 2)
        return (db * 10).rounded() / 10
    }
    private var length: Int { max(model.shown.length, model.recorder.phase == .on ? (model.recorder.start ?? 0) + model.recorder.frames : 0) }
    private var most: Double { max(Double(length) * 1.15 + rate * 10, Double(bounds.width) * scale) }

    // MARK: Zoom, scrolling

    func fit() {
        guard bounds.width > 100 else { return }
        scale = max(1, Double(max(length, model.rate * 30)) * 1.04 / bounds.width)
        left = 0
        isFitted = true
        needsDisplay = true
        tick()
    }
    func zoom(by f: Double, around at: Double? = nil) {
        // Around the play position when it is seen, else around the middle
        let here = x(model.now), p = at ?? (here >= 0 && here <= bounds.width ? here : bounds.width / 2), t = left + p * scale
        scale = min(max(scale / f, 0.1), max(200, Double(max(length, model.rate * 30)) * 2 / max(100, bounds.width)))
        left = t - p * scale
        isFitted = false
        keepInside()
        needsDisplay = true
        tick()
    }
    private func keepInside() {
        left = min(max(0, left), max(0, most - bounds.width * scale))
        let all = Double(model.shown.tracks.count) * holder.row + 30, top = min(max(0, holder.top), max(0, all - (bounds.height - Self.ruler - Self.scroller)))
        if top != holder.top { holder.top = top }
    }
    func reveal(_ t: Int) {
        let p = x(t)
        if p < 20 || p > bounds.width - 20 { left = Double(t) - bounds.width * 0.3 * scale; isFitted = false; keepInside(); needsDisplay = true }
        if let i = model.project.trackIndex(model.trackID) {
            let a = y(row: i), b = a + holder.row
            if a < Self.ruler { holder.top -= Self.ruler - a } else if b > bounds.height - Self.scroller { holder.top += b - bounds.height + Self.scroller }
        }
        tick()
    }
    override func setFrameSize(_ s: NSSize) { super.setFrameSize(s); if isFitted { fit() }; keepInside(); needsDisplay = true; tick() }
    override func scrollWheel(with e: NSEvent) {
        if e.modifierFlags.contains(.command) || e.modifierFlags.contains(.option) { zoom(by: pow(1.01, e.scrollingDeltaY * (e.hasPreciseScrollingDeltas ? 1 : 10)), around: convert(e.locationInWindow, from: nil).x); return }
        let k = e.hasPreciseScrollingDeltas ? 1.0 : 12
        let sideways = e.modifierFlags.contains(.shift) && e.scrollingDeltaX == 0
        let dx = sideways ? e.scrollingDeltaY : e.scrollingDeltaX, dy = sideways ? 0 : e.scrollingDeltaY
        if dx != 0 { left -= dx * k * scale; isFitted = false }
        if dy != 0 { holder.top -= dy * k }
        keepInside()
        needsDisplay = true
        tick()
    }
    override func magnify(with e: NSEvent) { zoom(by: 1 + e.magnification, around: convert(e.locationInWindow, from: nil).x) }

    /// The line at the heard place. A view of its own, so that nothing else has to be drawn again.
    private final class Head: NSView {
        weak var canvas: TrackCanvas?
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func draw(_ r: NSRect) {
            guard let c = canvas else { return }
            let on = c.model.isRecording ? NSColor.systemRed : c.model.isLight ? NSColor(white: 0.08, alpha: 1) : .white
            on.setFill()
            NSRect(x: bounds.midX - 0.75, y: 14, width: 1.5, height: bounds.height).fill()
            let p = NSBezierPath()
            p.move(to: NSPoint(x: bounds.midX - 5.5, y: 6)); p.line(to: NSPoint(x: bounds.midX + 5.5, y: 6)); p.line(to: NSPoint(x: bounds.midX, y: 15)); p.close(); p.fill()
        }
    }
    private func tick() {
        let t = model.now, p = x(t)
        if model.isPlaying, pressed == nil, !isFitted || p > bounds.width, p > bounds.width * 0.92 || p < 0 {
            left = Double(t) - bounds.width * 0.1 * scale
            isFitted = false
            keepInside()
            needsDisplay = true
        }
        head.frame = NSRect(x: x(t) - 7, y: 0, width: 14, height: max(0, bounds.height - Self.scroller))
        head.isHidden = x(t) < -7 || x(t) > bounds.width + 7
        head.needsDisplay = true
    }

    // MARK: Drawing

    /// Small pieces of sounds, for when one looks so closely that the pictures are too coarse. Read on another thread.
    private var close: [Int: (from: Int, l: [Float])] = [:]
    private var reading: Set<Int> = []
    private func closeUp(_ sound: Int, _ a: Int, _ b: Int) -> (from: Int, l: [Float])? {
        if let c = close[sound], c.from <= a, c.from + c.l.count >= b { return c }
        guard !reading.contains(sound), let s = model.box.sources(sound) else { return close[sound] }
        reading.insert(sound)
        let from = max(0, a - (b - a)), n = min(s.length, b + (b - a)) - from
        guard n > 0 else { reading.remove(sound); return nil }
        Task {
            let l = await Recorder.apart { () -> [Float]? in
                var l = [Float](repeating: 0, count: n), r = l
                guard s.read(from, n, &l, &r) else { return nil }
                for i in 0..<n where abs(r[i]) > abs(l[i]) { l[i] = r[i] }
                return l
            }
            reading.remove(sound)
            if let l { close[sound] = (from, l); needsDisplay = true }
            if close.count > 40 { close = close.filter { $0.key == sound } }
        }
        return close[sound]
    }
    /// Lowest and highest of a clip between two of its samples.
    private func range(_ c: Clip, _ p: Peaks, _ a: Int, _ b: Int) -> (Float, Float)? {
        let a = max(0, a), b = min(c.length, max(a + 1, b))
        guard b > a else { return nil }
        if c.loop > 0 {
            if b - a >= c.loop { return p.range(c.offset, c.offset + c.loop) }
            let s = c.source(a), over = s + b - a - (c.offset + c.loop)
            if over > 0 { let x = p.range(s, c.offset + c.loop), y = p.range(c.offset, c.offset + over); return x.map { x in y.map { (min(x.0, $0.0), max(x.1, $0.1)) } ?? x } ?? y }
            return p.range(s, s + b - a)
        }
        return p.range(c.offset + a, c.offset + b)
    }
    private func fade(_ c: Clip, _ i: Int) -> CGFloat {
        var g = 1.0
        let a = c.fadeInDone + max(0, i), b = c.fadeOutRest + max(0, c.length - i)
        if a < c.fadeIn { g *= sin(Double(a) / Double(c.fadeIn) * .pi / 2) }
        if b < c.fadeOut { g *= sin(Double(b) / Double(c.fadeOut) * .pi / 2) }
        return g
    }

    override func draw(_ dirty: NSRect) {
        guard let g = NSGraphicsContext.current?.cgContext else { return }
        let light = model.isLight, p = model.shown
        let ground = light ? NSColor(white: 0.985, alpha: 1) : NSColor(srgbRed: 0.045, green: 0.09, blue: 0.125, alpha: 1), ink = light ? NSColor(white: 0.12, alpha: 1) : NSColor(white: 0.95, alpha: 1)
        ground.setFill(); bounds.fill()
        g.saveGState()
        g.clip(to: CGRect(x: 0, y: Self.ruler, width: bounds.width, height: bounds.height - Self.ruler - Self.scroller))
        for (i, t) in p.tracks.enumerated() {
            let r = CGRect(x: 0, y: y(row: i), width: bounds.width, height: holder.row)
            guard r.maxY > Self.ruler, r.minY < bounds.height else { continue }
            if t.id == model.trackID { ink.withAlphaComponent(light ? 0.045 : 0.07).setFill(); r.fill() }
            ink.withAlphaComponent(0.13).setFill()
            CGRect(x: 0, y: r.maxY - 1, width: r.width, height: 1).fill()
        }
        lines(ink, light, only: true)
        for (i, t) in p.tracks.enumerated() where y(row: i) + holder.row > Self.ruler && y(row: i) < bounds.height {
            let heard = p.isHeard(t), colour = TrackColours.ns(t.colour)
            for c in t.clips where x(c.end) >= -2 && x(c.start) <= bounds.width + 2 { draw(c, row: i, colour, heard: heard, light, ink, g) }
            if model.recorder.phase == .on || model.recorder.phase == .stopping, model.recorder.track == t.id { drawRecording(i, light, g) }
            if model.showsLines { drawLine(t, row: i, ink, light) }
        }
        if let s = model.stretch {
            let rows = s.track.flatMap { id in p.trackIndex(id) }.map { $0...$0 }
            let a = x(s.from), b = x(s.to), top = rows.map { y(row: $0.lowerBound) } ?? Self.ruler, h = rows == nil ? bounds.height : holder.row
            NSColor(Palette.sea.main).withAlphaComponent(light ? 0.24 : 0.42).setFill()
            NSRect(x: a, y: top, width: max(1, b - a), height: h).fill(using: .sourceOver)
            NSColor(Palette.sea.main).setFill()
            for e in [a, b] { NSRect(x: e - 0.5, y: top, width: 1, height: h).fill() }
        }
        if let q = model.quiet {
            // What would go
            NSColor.systemRed.withAlphaComponent(0.28).setFill()
            for (a, b) in q.found where x(b) >= 0 && x(a) <= bounds.width { NSRect(x: x(a), y: Self.ruler, width: max(1, x(b) - x(a)), height: bounds.height).fill(using: .sourceOver) }
        }
        if p.tracks.isEmpty { words("Record, or drop sound files here.", at: CGPoint(x: bounds.midX - 110, y: bounds.midY), 14, ink.withAlphaComponent(0.7)) }
        if let t = caught { NSColor.systemOrange.setFill(); NSRect(x: x(t) - 0.5, y: Self.ruler, width: 1, height: bounds.height).fill() }
        g.restoreGState()
        drawRuler(ink, light)
        drawScroller(ink)
        if model.isLight == light, window?.firstResponder === self { NSColor(Palette.sea.bright).withAlphaComponent(light ? 0 : 0.35).setStroke(); let f = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.75, dy: 0.75), xRadius: 11, yRadius: 11); f.lineWidth = 1.5; f.stroke() }
    }
    private func words(_ s: String, at p: CGPoint, _ size: Double, _ c: NSColor, weight: NSFont.Weight = .regular, within: Double? = nil) {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let a = NSAttributedString(string: s, attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight), .foregroundColor: c, .paragraphStyle: style])
        if let within { a.draw(in: NSRect(x: p.x, y: p.y, width: within, height: size * 1.6)) } else { a.draw(at: p) }
    }
    private func draw(_ c: Clip, row i: Int, _ colour: NSColor, heard: Bool, _ light: Bool, _ ink: NSColor, _ g: CGContext) {
        let r = rect(c, row: i), on = model.picked.contains(c.id), gone = model.missing[c.sound] != nil
        let base = heard && !c.isOff ? colour : NSColor(white: 0.55, alpha: 1), seen = r.intersection(CGRect(x: -10, y: -10, width: bounds.width + 20, height: bounds.height + 20))
        guard !seen.isEmpty else { return }
        g.saveGState()
        let shape = NSBezierPath(roundedRect: r, xRadius: min(5, r.width / 2), yRadius: 5)
        shape.addClip()
        base.withAlphaComponent(light ? 0.17 : 0.25).setFill(); seen.fill(using: .sourceOver)
        let w = c.isOff ? r : wave(r), db = c.gain
        // The sound
        if gone {
            NSColor.systemRed.withAlphaComponent(0.8).setStroke()
            let h = NSBezierPath(); for x in stride(from: seen.minX - w.height, to: seen.maxX, by: 12) { h.move(to: CGPoint(x: x, y: w.maxY)); h.line(to: CGPoint(x: x + w.height, y: w.minY)) }; h.stroke()
        } else if let peaks = model.peaks[c.sound], w.height > 6 {
            let half = w.height / 2 - 1, mid = w.midY, up = CGFloat(gain(db)), a = max(0, Int(seen.minX.rounded(.down))), b = min(Int(bounds.width) + 1, Int(seen.maxX.rounded(.up)))
            func clamp(_ v: CGFloat) -> CGFloat { min(max(v, -1), 1) * half }
            base.withAlphaComponent(c.isOff ? 0.75 : 1).setFill()
            if scale < Double(Peaks.step), c.loop == 0, b > a {
                // Closer than the pictures: from the samples
                let from = c.offset + max(0, time(Double(a)) - c.start - 2), to = min(c.offset + c.length, c.offset + time(Double(b)) - c.start + 2)
                if to > from, let u = closeUp(c.sound, from, to) {
                    let path = NSBezierPath()
                    if scale < 2 {
                        var isFirst = true
                        for k in from..<to where k >= u.from && k < u.from + u.l.count { let i = k - c.offset, q = CGPoint(x: x(c.start + i), y: mid - clamp(CGFloat(u.l[k - u.from]) * up * fade(c, i))); if isFirst { path.move(to: q); isFirst = false } else { path.line(to: q) } }
                        base.setStroke(); path.lineWidth = 1.4; path.lineJoinStyle = .round; path.stroke()
                    } else {
                        for px in a..<b {
                            let i0 = time(Double(px)) - c.start, i1 = max(i0 + 1, time(Double(px + 1)) - c.start), k0 = max(from, c.offset + i0) - u.from, k1 = min(to, c.offset + i1) - u.from
                            guard k0 >= 0, k1 <= u.l.count, k1 > k0 else { continue }
                            var lo = Float.infinity, hi = -Float.infinity
                            for k in k0..<k1 { lo = min(lo, u.l[k]); hi = max(hi, u.l[k]) }
                            let f = up * fade(c, i0), y0 = mid - clamp(CGFloat(hi) * f), y1 = mid - clamp(CGFloat(lo) * f)
                            CGRect(x: Double(px), y: y0, width: 1, height: max(1, y1 - y0)).fill()
                        }
                    }
                }
            } else {
                let path = CGMutablePath()
                var low: [CGPoint] = []
                for px in a..<max(a, b) {
                    let i0 = time(Double(px)) - c.start, i1 = time(Double(px + 1)) - c.start
                    guard let (lo, hi) = range(c, peaks, i0, i1) else { continue }
                    let f = up * fade(c, i0), top = CGPoint(x: Double(px), y: mid - clamp(CGFloat(hi) * f) - 0.4)
                    if path.isEmpty { path.move(to: top) } else { path.addLine(to: top) }
                    low.append(CGPoint(x: Double(px), y: mid - clamp(CGFloat(lo) * f) + 0.4))
                }
                for q in low.reversed() { path.addLine(to: q) }
                g.addPath(path)
                g.setFillColor(base.withAlphaComponent(c.isOff ? 0.75 : 1).cgColor)
                g.fillPath()
            }
        }
        // Fades
        if !c.isOff {
            ink.withAlphaComponent(0.75).setStroke()
            for start in [true, false] {
                let n = start ? c.fadeIn : c.fadeOut, past = Double(start ? c.fadeInDone : c.fadeOutRest) / Double(max(1, n))
                guard n > 0, past < 1 else { continue }
                let path = NSBezierPath(), width = Double(n) / scale
                for k in 0...16 { let q = past + (1 - past) * Double(k) / 16, px = start ? w.minX + width * (q - past) : w.maxX - width * (q - past); let pt = CGPoint(x: px, y: w.maxY - w.height * sin(q * .pi / 2)); k == 0 ? path.move(to: pt) : path.line(to: pt) }
                path.lineWidth = 1.2; path.stroke()
            }
            if c.loop > 0 {
                // Each seam of the repeats
                ink.withAlphaComponent(0.5).setFill()
                let every = Double(c.loop) / scale
                if every > 4 { var px = r.minX + Double(c.loop - c.phase) / scale; if px < seen.minX { px += ((seen.minX - px) / every).rounded(.down) * every }; while px < seen.maxX { CGRect(x: px, y: w.minY, width: 1, height: w.height).fill(using: .sourceOver); px += every } }
            }
            let bar = CGRect(x: seen.minX, y: r.minY, width: seen.width, height: Self.bar)
            base.withAlphaComponent(on ? 1 : light ? 0.5 : 0.62).setFill(); bar.fill(using: .sourceOver)
            let from = max(r.minX, 0) + 6
            if r.maxX - from > 26 { words((c.loop > 0 ? "↻ " : "") + c.name + (gone ? " (missing)" : "") + (db == 0 ? "" : "  \(db > 0 ? "+" : "")\(Texts.number(db)) dB"), at: CGPoint(x: from, y: r.minY + 1.5), 11, on ? (light ? .white : .black) : ink, weight: .medium, within: r.maxX - from - 4) }
        }
        g.restoreGState()
        (on ? ink : base.withAlphaComponent(0.8)).setStroke()
        shape.lineWidth = on ? 2 : 1
        NSBezierPath(roundedRect: r.insetBy(dx: on ? 1 : 0.5, dy: on ? 1 : 0.5), xRadius: min(5, r.width / 2), yRadius: 5).then { $0.lineWidth = on ? 2 : 1; $0.stroke() }
        if on, !c.isOff, r.width > 40 {
            // Handles of the fades
            for start in [true, false] { let h = handle(c, r, start: start); (light ? NSColor.white : .black).setFill(); ink.setStroke(); let o = NSBezierPath(ovalIn: h.insetBy(dx: 2, dy: 2)); o.fill(); o.lineWidth = 1.5; o.stroke() }
        }
    }
    private func handle(_ c: Clip, _ r: CGRect, start: Bool) -> CGRect {
        let px = start ? r.minX + Double(c.inLength) / scale : r.maxX - Double(c.outLength) / scale
        return CGRect(x: min(max(px, r.minX + 6), r.maxX - 6) - 6, y: r.minY + Self.bar - 1, width: 12, height: 12)
    }
    private func drawRecording(_ i: Int, _ light: Bool, _ g: CGContext) {
        guard let start = model.recorder.start else { return }
        let from = max(start, model.cursor), n = start + model.recorder.frames - from, p = model.recorder.picture
        guard n > 0 else { return }
        let r = CGRect(x: x(from), y: y(row: i) + 3, width: Double(n) / scale, height: holder.row - 7), mid = r.midY, half = r.height / 2 - 2
        (light ? NSColor(srgbRed: 1, green: 0.9, blue: 0.9, alpha: 0.94) : NSColor(srgbRed: 0.3, green: 0.07, blue: 0.09, alpha: 0.94)).setFill()
        NSBezierPath(roundedRect: r, xRadius: 5, yRadius: 5).fill()
        NSColor.systemRed.setFill()
        for px in max(0, Int(r.minX))..<max(0, max(Int(r.minX), min(Int(bounds.width), Int(r.maxX)))) {
            if let (lo, hi) = p.range(time(Double(px)) - start, time(Double(px + 1)) - start) { let a = CGFloat(min(1, max(-1, hi))) * half, b = CGFloat(min(1, max(-1, lo))) * half; CGRect(x: Double(px), y: mid - a, width: 1, height: max(1, a - b)).fill() }
        }
    }
    private func drawLine(_ t: Track, row i: Int, _ ink: NSColor, _ light: Bool) {
        let path = NSBezierPath(), colour = light ? NSColor(srgbRed: 0.72, green: 0.3, blue: 0, alpha: 1) : NSColor(srgbRed: 1, green: 0.83, blue: 0.4, alpha: 1)
        path.move(to: CGPoint(x: 0, y: lineY(t.lineDB(at: time(0)), row: i)))
        // Not straight on the screen, because the scale is not
        for px in stride(from: 0, through: bounds.width, by: 3) { path.line(to: CGPoint(x: px, y: lineY(t.lineDB(at: time(px)), row: i))) }
        colour.setStroke(); path.lineWidth = 1.6; path.stroke()
        for p in t.line where x(p.at) > -6 && x(p.at) < bounds.width + 6 {
            let on = model.point.map { $0.track == t.id && $0.at == p.at } ?? false, o = NSBezierPath(ovalIn: CGRect(x: x(p.at) - (on ? 6 : 4), y: lineY(p.db, row: i) - (on ? 6 : 4), width: on ? 12 : 8, height: on ? 12 : 8))
            (on ? colour : light ? .white : .black).setFill(); o.fill(); o.lineWidth = 1.8; o.stroke()
            if on { words("\(Texts.number(p.db)) dB", at: CGPoint(x: x(p.at) + 9, y: lineY(p.db, row: i) - 7), 11, ink, weight: .semibold) }
        }
    }
    /// Lines of the ruler: every so many seconds or beats, so that they are not too close.
    private func lines(_ ink: NSColor, _ light: Bool, only grid: Bool) {
        let unit = model.showsBeats ? model.beat : rate, bar = Double(model.project.beat.beats)
        let steps: [Double] = model.showsBeats ? [0.25, 0.5, 1, bar, bar * 2, bar * 4, bar * 8, bar * 16, bar * 64, bar * 256, bar * 1024] : [0.001, 0.005, 0.01, 0.05, 0.1, 0.5, 1, 5, 10, 30, 60, 300, 600, 1800, 3600, 7200]
        let least: Double = 74 * scale / unit
        let step: Double = (steps.first { $0 >= least } ?? steps[steps.count - 1]) * unit
        var k = (left / step).rounded(.down)
        while true {
            let t = k * step, px = (t - left) / scale
            guard px < bounds.width else { return }
            if px >= -80 {
                if grid { ink.withAlphaComponent(0.07).setFill(); CGRect(x: px, y: Self.ruler, width: 1, height: bounds.height).fill(using: .sourceOver) } else {
                    ink.withAlphaComponent(0.4).setFill(); CGRect(x: px, y: 13, width: 1, height: 7).fill(using: .sourceOver)
                    let s: String
                    if model.showsBeats { let b = Int((t / unit).rounded(.down)); s = "\(b / Int(bar) + 1)" + (step < bar * unit ? ".\(b % Int(bar) + 1)" : "") } else { let full = TimeText.full(Int(t.rounded()), model.rate); s = step >= rate ? String(full.dropLast(4)) : step >= rate / 10 ? String(full.dropLast(2)) : full }
                    words(s, at: CGPoint(x: px + 4, y: 3), 10.5, ink.withAlphaComponent(0.8))
                }
            }
            k += 1
        }
    }
    private func drawRuler(_ ink: NSColor, _ light: Bool) {
        (light ? NSColor(white: 0.93, alpha: 1) : NSColor(srgbRed: 0.075, green: 0.14, blue: 0.185, alpha: 1)).setFill()
        CGRect(x: 0, y: 0, width: bounds.width, height: Self.ruler).fill()
        if let s = model.stretch, s.track == nil { NSColor(Palette.sea.main).withAlphaComponent(0.5).setFill(); CGRect(x: x(s.from), y: 0, width: x(s.to) - x(s.from), height: Self.ruler).fill(using: .sourceOver) }
        lines(ink, light, only: false)
        for (i, m) in model.shown.markers.enumerated() where x(m.at) > -200 && x(m.at) < bounds.width {
            let next = model.shown.markers.indices.contains(i + 1) ? x(model.shown.markers[i + 1].at) : .infinity, room = min(150, next - x(m.at) - 3)
            NSColor.systemOrange.setFill()
            CGRect(x: x(m.at) - 0.5, y: 22, width: 1, height: bounds.height - 22 - Self.scroller).fill()
            if room > 8 { let b = NSBezierPath(roundedRect: CGRect(x: x(m.at), y: 22, width: min(room, Double(m.name.count) * 6.4 + 10), height: 15), xRadius: 3, yRadius: 3); b.fill(); words(m.name, at: CGPoint(x: x(m.at) + 4, y: 22.5), 10.5, .black, weight: .semibold, within: max(1, room - 6)) }
        }
        ink.withAlphaComponent(0.2).setFill()
        CGRect(x: 0, y: Self.ruler - 1, width: bounds.width, height: 1).fill(using: .sourceOver)
    }
    private var thumb: CGRect {
        let seen: Double = bounds.width * scale, room: Double = most - seen
        let w: Double = max(30, bounds.width * min(1, seen / most)), a: Double = room > 0 ? (bounds.width - w) * left / room : 0
        return CGRect(x: a, y: bounds.height - Self.scroller + 3, width: w, height: 8)
    }
    private func drawScroller(_ ink: NSColor) {
        ink.withAlphaComponent(0.08).setFill(); CGRect(x: 0, y: bounds.height - Self.scroller, width: bounds.width, height: Self.scroller).fill(using: .sourceOver)
        ink.withAlphaComponent(0.35).setFill(); NSBezierPath(roundedRect: thumb.insetBy(dx: 2, dy: 0), xRadius: 4, yRadius: 4).fill()
    }

    // MARK: Mouse

    func part(_ p: CGPoint) -> Part {
        if p.y >= bounds.height - Self.scroller { return .scroller }
        if p.y < Self.ruler {
            if p.y >= 21, let m = model.shown.markers.last(where: { p.x >= x($0.at) - 3 && p.x <= x($0.at) + min(150, Double($0.name.count) * 6.4 + 10) }) { return .marker(m.id) }
            return .ruler
        }
        guard let i = row(p.y) else { return .nothing }
        let t = model.shown.tracks[i]
        if model.showsLines {
            if let q = t.line.min(by: { abs(x($0.at) - p.x) < abs(x($1.at) - p.x) }), hypot(x(q.at) - p.x, lineY(q.db, row: i) - p.y) < 9 { return .point(t.id, at: q.at) }
            if abs(lineY(t.lineDB(at: time(p.x)), row: i) - p.y) < 5 { return .line(t.id) }
        }
        let all = t.clips.filter { rect($0, row: i).insetBy(dx: -4, dy: 0).contains(p) }
        // The chosen one first, then the uppermost
        guard let c = all.first(where: { model.picked.contains($0.id) }) ?? all.last else { return .lane(t.id) }
        let r = rect(c, row: i), near = min(6, r.width / 4)
        if !c.isOff, model.picked.contains(c.id), r.width > 40 { for s in [true, false] where handle(c, r, start: s).contains(p) { return .fade(c.id, start: s) } }
        if !c.isOff { if abs(p.x - r.minX) < near { return .edge(c.id, start: true) }; if abs(p.x - r.maxX) < near { return .edge(c.id, start: false) } }
        guard r.contains(p) else { return .lane(t.id) }
        return c.isOff || p.y < r.minY + Self.bar ? .bar(c.id) : .wave(c.id, track: t.id)
    }
    private var canEdit: Bool { !model.isRecording && model.busy == nil }
    private var near: Int { Int(8 * scale) }
    private func caught(_ t: Int, except: Set<Int> = [], cursor: Bool = true) -> Int { caught = model.catching(t, within: near, except: except, cursor: cursor); return caught ?? t }

    override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(self)
        let v = convert(e.locationInWindow, from: nil), p = part(v), t = max(0, time(v.x)), adds = e.modifierFlags.contains(.shift) || e.modifierFlags.contains(.command)
        guard canEdit || p == .scroller else { return }
        hasMoved = false
        var only: Int?
        switch p {
        case .scroller:
            if !thumb.insetBy(dx: 0, dy: -4).contains(v) { left = (v.x / bounds.width) * most - bounds.width * scale / 2; isFitted = false; keepInside(); needsDisplay = true; tick() }
            pressed = (.scroll(from: left, x: v.x), 0, v, nil)
            return
        case .bar(let id), .fade(let id, _), .edge(let id, _):
            if adds, case .bar = p { model.pick([id], adds: true); return }
            // One of several may still become the only one, when the mouse is let go without moving
            if model.picked.contains(id) { only = id } else { model.pick([id]) }
        case .wave(let id, let track):
            if adds { extend(t, track: track); pressed = (.part(p), model.stretch?.from ?? t, v, nil); hasMoved = true; return }
            only = id
        case .lane(let id): if adds { extend(t, track: id); pressed = (.part(p), model.stretch?.from ?? t, v, nil); hasMoved = true; return }; model.pick(track: id)
        case .ruler: if adds { extend(t, track: nil); pressed = (.part(p), model.stretch?.from ?? t, v, nil); hasMoved = true; return }
        case .point(let track, let at): model.pick(point: at, on: track)
        case .line(let track):
            if let i = model.project.trackIndex(track) { model.attempt("Volume Line") { $0.setPoint(track, at: t, db: self.lineDB(v.y, row: i)) }; model.pick(point: t, on: track); pressed = (.part(.point(track, at: t)), t, v, nil); return }
        case .marker(let id): if e.clickCount == 2 { model.tab = .project; return }; if let m = model.project.markers.first(where: { $0.id == id }) { model.go(to: m.at) }
        case .nothing: model.unselect()
        }
        pressed = (.part(p), t, v, only)
    }
    /// ⇧ and a click: the selected time goes up to here.
    private func extend(_ t: Int, track: Int?) {
        let s = model.stretch, from = s.map { abs($0.from - t) > abs($0.to - t) ? $0.from : $0.to } ?? model.cursor
        model.select(from, caught(t), track: s != nil ? s!.track : track)
    }
    override func mouseDragged(with e: NSEvent) {
        guard let d = pressed else { return }
        let v = convert(e.locationInWindow, from: nil)
        if case .scroll(let from, let x0) = d.grab {
            let room = bounds.width - thumb.width
            if room > 0 { left = from + (v.x - x0) / room * (most - bounds.width * scale); isFitted = false; keepInside(); needsDisplay = true; tick() }
            return
        }
        guard hasMoved || hypot(v.x - d.view.x, v.y - d.view.y) > 3 else { return }
        hasMoved = true
        // Beyond the edge the tracks move along
        if v.x < 0 || v.x > bounds.width { left += (v.x < 0 ? v.x : v.x - bounds.width) * scale * 0.4; isFitted = false; keepInside() }
        let t = time(v.x), free = e.modifierFlags.contains(.control)
        func at(_ t: Int, except: Set<Int> = []) -> Int { if free { caught = nil; return t }; return caught(t, except: except) }
        guard case .part(let p) = d.grab else { return }
        switch p {
        case .bar(let id):
            guard let c = model.project.clip(id), let from = model.project.track(ofClip: id).flatMap({ model.project.trackIndex($0.id) }) else { return }
            let ids = model.picked, by = t - d.at
            // The beginning catches first, then the end
            var dt = by
            caught = nil
            if !free { if let x = model.catching(c.start + by, within: near, except: ids) { dt = x - c.start; caught = x } else if let x = model.catching(c.end + by, within: near, except: ids) { dt = x - c.end; caught = x } }
            let rows = (row(min(max(v.y, Self.ruler), bounds.height - Self.scroller - 1)) ?? model.project.tracks.count - 1) - from
            model.preview { $0.move(ids, by: dt, rows: rows) }
        case .edge(let id, let start): let x = at(t, except: [id]); model.preview { $0.trim(id, start: start, to: x) }
        case .fade(let id, let start):
            guard let c = model.project.clip(id) else { return }
            let x = at(t, except: [id])
            model.preview { $0.change(clip: id) { if start { $0.inLength = x - c.start } else { $0.outLength = c.end - x } } }
        case .wave(_, let track), .lane(let track): model.select(d.at == model.stretch?.from || hasSelected ? anchor(d.at) : caught(d.at), at(t), track: track); hasSelected = true
        case .ruler: model.select(hasSelected ? anchor(d.at) : caught(d.at), at(t), track: nil); hasSelected = true
        case .point(let track, let old):
            guard let i = model.project.trackIndex(track) else { return }
            let db = lineDB(v.y, row: i), x = max(0, t)
            model.preview { p in p.tracks[i].line.removeAll { $0.at == old }; p.setPoint(track, at: x, db: db) }
        case .marker(let id): let x = at(max(0, t)); model.preview { p in if let i = p.markers.firstIndex(where: { $0.id == id }) { p.markers[i].at = min(x, Limits.longest(p.rate)); p.markers.sort { $0.at < $1.at } } }
        default: break
        }
        needsDisplay = true
    }
    private var hasSelected = false
    private func anchor(_ t: Int) -> Int { model.catching(t, within: near) ?? t }
    override func mouseUp(with e: NSEvent) {
        guard let d = pressed else { return }
        defer { pressed = nil; caught = nil; hasSelected = false; needsDisplay = true }
        guard case .part(let p) = d.grab else { return }
        if hasMoved {
            guard let new = model.draft else { return }
            let title = switch p { case .bar: "Move"; case .edge: "Trim"; case .fade: "Fade"; case .point: "Volume Line"; default: "Move Marker" }
            let old: Set<Int> = if case .point(let track, _) = p { Set(model.project.track(track)?.line.map(\.at) ?? []) } else { [] }
            model.endStep()
            model.attempt(title) { $0 = new }
            model.drop()
            if case .point(let track, let was) = p { let now = Set(model.project.track(track)?.line.map(\.at) ?? []); model.pick(point: now.subtracting(old).first ?? was, on: track) }
            return
        }
        switch p {
        case .wave(let id, _): model.pick([id]); model.go(to: caught(d.at, cursor: false))
        case .bar(let id): if d.only != nil { model.pick([id]) }; model.go(to: caught(d.at, cursor: false))
        case .lane(let id): model.unselect(); model.pick(track: id); model.go(to: caught(d.at, cursor: false))
        case .ruler: model.go(to: caught(d.at, cursor: false)); if model.stretch != nil { model.unselect() }
        default: break
        }
    }
    override func menu(for e: NSEvent) -> NSMenu? {
        guard canEdit else { return nil }
        let v = convert(e.locationInWindow, from: nil)
        switch part(v) {
        case .bar(let id), .wave(let id, _), .edge(let id, _), .fade(let id, _): if model.stretch == nil, !model.picked.contains(id) { model.pick([id]) }
        default: break
        }
        return Command.short()
    }
    func validateMenuItem(_ i: NSMenuItem) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }
    override func updateTrackingAreas() { super.updateTrackingAreas(); trackingAreas.forEach(removeTrackingArea); addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self)) }
    override func mouseMoved(with e: NSEvent) {
        switch part(convert(e.locationInWindow, from: nil)) {
        case .edge: NSCursor.resizeLeftRight.set()
        case .bar, .marker, .point: NSCursor.openHand.set()
        case .wave, .lane, .ruler: NSCursor.iBeam.set()
        case .fade, .line: NSCursor.crosshair.set()
        default: NSCursor.arrow.set()
        }
    }

    // MARK: Files from the Finder

    private func files(_ i: any NSDraggingInfo) -> [URL] { (i.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? [] }
    override func draggingEntered(_ i: any NSDraggingInfo) -> NSDragOperation { canEdit && !files(i).isEmpty ? .copy : [] }
    override func draggingUpdated(_ i: any NSDraggingInfo) -> NSDragOperation { draggingEntered(i) }
    override func performDragOperation(_ i: any NSDraggingInfo) -> Bool {
        let v = convert(i.draggingLocation, from: nil), t = model.catching(max(0, time(v.x)), within: near) ?? max(0, time(v.x)), all = files(i), track = row(v.y).map { model.project.tracks[$0].id }
        Task { await model.bring(all, at: t, on: track) }
        return !all.isEmpty
    }

    // MARK: Keys

    override func becomeFirstResponder() -> Bool { needsDisplay = true; return true }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return true }
    override func keyDown(with e: NSEvent) {
        let f = e.modifierFlags.intersection([.command, .option, .control, .shift])
        // One hundredth of what is seen is a good step at every zoom
        let step = model.showsBeats && model.snaps ? Int(model.beat) : max(1, Int(f.contains(.control) ? scale : bounds.width * scale / 100))
        switch (Int(e.keyCode), f.subtracting(.control)) {
        case (123, []), (124, []): let d = e.keyCode == 123 ? -step : step; model.go(to: model.now + d); reveal(model.now)
        case (123, .shift), (124, .shift):
            guard canEdit else { return }
            let d = e.keyCode == 123 ? -step : step, s = model.stretch, end = s.map { $0.from == model.cursor ? $0.to : $0.from } ?? model.cursor, new = max(0, end + d)
            model.select(model.cursor, new, track: s != nil ? s!.track : model.trackID)
            reveal(new)
            if let s = model.stretch { model.say("Selected: \(TimeText.spoken(s.length, model.rate))") }
        case (123, .option), (124, .option): model.move(by: (e.keyCode == 123 ? -1 : 1) * (f.contains(.control) ? 1 : model.rate / 100))
        case (125, []): model.pickTrack(1); reveal(model.now)
        case (126, []): model.pickTrack(-1); reveal(model.now)
        case (48, []): if model.track?.clips.isEmpty != false { super.keyDown(with: e) } else { model.pickNext(1) }
        case (48, .shift): if model.track?.clips.isEmpty != false { window?.selectPreviousKeyView(nil) } else { model.pickNext(-1) }
        case (115, _): model.go(to: 0); reveal(0)
        case (119, _): model.go(to: model.project.length); reveal(model.project.length)
        case (116, _): model.go(to: model.now - Int(bounds.width * scale)); reveal(model.now)
        case (121, _): model.go(to: model.now + Int(bounds.width * scale)); reveal(model.now)
        default:
            if let c = Command.of(e) { onCommand(c); return }
            if NSApp.mainMenu?.performKeyEquivalent(with: e) != true { super.keyDown(with: e) }
        }
    }

    // MARK: VoiceOver

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? {
        let p = model.project
        return "Tracks. \(p.tracks.count) tracks, \(TimeText.spoken(p.length, p.rate)) long. Play position \(TimeText.spoken(max(0, model.now), p.rate)). Arrows move it, up and down choose a track, Tab goes from clip to clip."
    }
    override func accessibilityChildren() -> [Any]? {
        guard let window else { return nil }
        var all: [NSAccessibilityElement] = []
        func add(_ words: String, _ r: CGRect, _ press: @escaping () -> Void) {
            let e = Element()
            e.setAccessibilityParent(self); e.setAccessibilityRole(.button); e.setAccessibilityLabel(words)
            e.setAccessibilityFrame(window.convertToScreen(convert(r, to: nil)))
            e.press = press
            all.append(e)
        }
        for (i, t) in model.shown.tracks.enumerated() { for c in t.clips.prefix(500) where all.count < 2000 { add("\(t.name): \(model.words(c))" + (model.picked.contains(c.id) ? ", selected" : ""), rect(c, row: i)) { [weak self] in self?.model.pick([c.id]); self?.model.go(to: c.start); self?.reveal(c.start) } } }
        for m in model.shown.markers.prefix(500) { add("Marker \(m.name) at \(TimeText.spoken(m.at, model.rate))", CGRect(x: x(m.at), y: 22, width: 60, height: 15)) { [weak self] in self?.model.go(to: m.at); self?.reveal(m.at) } }
        return all
    }
    private final class Element: NSAccessibilityElement {
        var press: () -> Void = {}
        override func accessibilityPerformPress() -> Bool { press(); return true }
    }
}
extension NSBezierPath { fileprivate func then(_ f: (NSBezierPath) -> Void) { f(self) } }
