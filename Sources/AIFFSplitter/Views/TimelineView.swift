import SwiftUI
import AppKit
import LoudnessKit
import SplitterCore

/// Visible time window of the timeline.
@MainActor
final class Viewport: ObservableObject {
    @Published var start: Double = 0
    @Published var length: Double = 1
    var duration: Double = 1
    /// Set by the timeline while the mouse is over it (scroll-wheel routing).
    var hovering = false
    var hoverTime: Double?

    var end: Double { start + length }
    var minLength: Double { min(duration, 0.05) }

    func reset(duration d: Double) {
        duration = max(d, 0.01)
        start = 0
        length = duration
    }

    func clamp() {
        length = min(max(length, minLength), duration)
        start = min(max(0, start), max(0, duration - length))
    }

    func zoom(_ factor: Double, around anchor: Double? = nil) {
        let a = anchor ?? (start + length / 2)
        let rel = length > 0 ? (a - start) / length : 0.5
        length = length / factor
        length = min(max(length, minLength), duration)
        start = a - rel * length
        clamp()
    }

    func pan(seconds: Double) {
        start += seconds
        clamp()
    }

    func show(_ from: Double, _ to: Double, margin: Double = 0.04) {
        let len = max(to - from, minLength)
        length = len * (1 + 2 * margin)
        start = from - len * margin
        clamp()
    }

    func center(on t: Double) {
        start = t - length / 2
        clamp()
    }
}

struct TimelineLayout {
    static let ruler: CGFloat = 18
    static let strip: CGFloat = 24
    static let wave: CGFloat = 130
    static let loud: CGFloat = 150

    var showWave: Bool
    var showLoud: Bool

    var stripRect: (CGFloat, CGFloat) { (Self.ruler, Self.strip) }
    var waveY: CGFloat { Self.ruler + Self.strip }
    var loudY: CGFloat { waveY + (showWave ? Self.wave : 0) }
    var height: CGFloat { loudY + (showLoud ? Self.loud : 0) }
}

struct TimelineView: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var vp = Viewport()
    @StateObject private var hover = HoverState()

    var body: some View {
        if let a = model.analysis {
            let layout = TimelineLayout(showWave: model.showWaveform, showLoud: model.showLoudness)
            VStack(alignment: .leading, spacing: 6) {
                controls(a)
                GeometryReader { geo in
                    ZStack(alignment: .topLeading) {
                        TimelineCanvas(analysis: a, start: vp.start, length: vp.length, layout: layout,
                                       checked: model.checked, focused: model.focused,
                                       showMomentary: model.showMomentary, profile: model.profile,
                                       unlocked: model.regionsUnlocked)
                        PlayheadOverlay(vp: vp, height: layout.height, width: geo.size.width)
                        HoverOverlay(hover: hover, analysis: a, vp: vp, width: geo.size.width, height: layout.height)
                    }
                    .contentShape(Rectangle())
                    .gesture(SpatialTapGesture().onEnded { e in click(at: e.location, width: geo.size.width, layout: layout, a) })
                    .simultaneousGesture(DragGesture(minimumDistance: 2).onChanged { g in
                        drag(g, width: geo.size.width, a, ended: false)
                    }.onEnded { g in
                        drag(g, width: geo.size.width, a, ended: true)
                    })
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let p):
                            if model.regionsUnlocked {
                                if handle(near: p.x, width: geo.size.width, a) != nil { NSCursor.resizeLeftRight.set() }
                                else { NSCursor.arrow.set() }
                            }
                            vp.hovering = true
                            let t = vp.start + Double(p.x / max(geo.size.width, 1)) * vp.length
                            vp.hoverTime = t
                            hover.x = p.x
                        case .ended:
                            if model.regionsUnlocked { NSCursor.arrow.set() }
                            vp.hovering = false
                            vp.hoverTime = nil
                            hover.x = nil
                        }
                    }
                }
                .frame(height: layout.height)
                OverviewBar(analysis: a, vp: vp, checked: model.checked)
                    .frame(height: 30)
            }
            .onAppear {
                vp.reset(duration: a.duration)
                installMonitor()
            }
            .onDisappear { removeMonitor() }
            .onChange(of: a.url) { vp.reset(duration: a.duration) }
            .onChange(of: model.zoomToken) {
                if let i = model.zoomPart, a.parts.indices.contains(i) {
                    vp.show(a.parts[i].start(a.sampleRate), a.parts[i].end(a.sampleRate))
                }
            }
        }
    }

    // MARK: controls

    @ViewBuilder
    private func controls(_ a: SourceAnalysis) -> some View {
        HStack(spacing: 14) {
            Toggle("Waveform", isOn: $model.showWaveform)
            Toggle("Loudness", isOn: $model.showLoudness)
            Toggle("Momentary", isOn: $model.showMomentary).disabled(!model.showLoudness)
            Divider().frame(height: 16)
            Button {
                model.regionsUnlocked.toggle()
            } label: {
                Image(systemName: model.regionsUnlocked ? "lock.open.fill" : "lock.fill")
                    .foregroundStyle(model.regionsUnlocked ? Color.orange : Color.secondary)
            }
            .buttonStyle(.borderless)
            .help(model.regionsUnlocked ? "Regions unlocked – drag part edges on the timeline (snaps to markers; hold ⌥ to move freely), double-click a part name to rename it. Click to lock."
                                        : "Regions locked – click to edit part start / end by dragging")
            if model.regionsUnlocked {
                Text("Drag edges · double-click name to rename").font(.caption).foregroundStyle(.orange)
            }
            if model.hasEditedRegions {
                Button("Reset regions") { model.resetRegions() }
                    .buttonStyle(.link).font(.caption)
                    .help("Restore the regions and names defined by the markers")
            }
            Spacer()
            Text("\(Fmt.time(vp.start)) – \(Fmt.time(vp.end))")
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            ControlGroup {
                Button { vp.zoom(1 / 1.6, around: model.player.position) } label: { Image(systemName: "minus.magnifyingglass") }
                    .help("Zoom out (⌘ + scroll / pinch)")
                Button { vp.zoom(1.6, around: model.player.position) } label: { Image(systemName: "plus.magnifyingglass") }
                    .help("Zoom in")
                Button("Fit") { vp.show(0, a.duration, margin: 0) }
                    .help("Show the whole file")
                Button("Part") {
                    if let f = model.focused, a.parts.indices.contains(f) {
                        vp.show(a.parts[f].start(a.sampleRate), a.parts[f].end(a.sampleRate))
                    }
                }
                .help("Zoom to the focused part (or double-click a part)")
                .disabled(model.focused == nil)
            }
            .frame(width: 220)
        }
        .toggleStyle(.checkbox)
        .font(.callout)
    }

    // MARK: region editing

    /// Part boundary within 6 px of x: (part index, is start).
    private func handle(near x: CGFloat, width: CGFloat, _ a: SourceAnalysis) -> (Int, Bool)? {
        var best: (Int, Bool, CGFloat)? = nil
        for (i, p) in a.parts.enumerated() {
            for (isStart, t) in [(true, p.start(a.sampleRate)), (false, p.end(a.sampleRate))] {
                let px = CGFloat((t - vp.start) / vp.length) * width
                let d = abs(px - x)
                if d <= 6, d < (best?.2 ?? .infinity) { best = (i, isStart, d) }
            }
        }
        return best.map { ($0.0, $0.1) }
    }

    private func drag(_ g: DragGesture.Value, width: CGFloat, _ a: SourceAnalysis, ended: Bool) {
        guard model.regionsUnlocked else { return }
        if hover.dragging == nil {
            guard let h = handle(near: g.startLocation.x, width: width, a) else { return }
            hover.dragging = h
        }
        guard let (i, isStart) = hover.dragging else { return }
        var t = vp.start + Double(g.location.x / max(width, 1)) * vp.length
        // snap to markers within 6 px unless ⌥ is held
        if !NSEvent.modifierFlags.contains(.option) {
            let tol = 6 / Double(max(width, 1)) * vp.length
            if let m = a.markers.map({ Double($0.frame) / a.sampleRate }).min(by: { abs($0 - t) < abs($1 - t) }), abs(m - t) <= tol {
                t = m
            }
        }
        model.moveBoundary(of: i, start: isStart, toFrame: Int((t * a.sampleRate).rounded()), commit: ended)
        if ended { hover.dragging = nil }
    }

    private func click(at p: CGPoint, width: CGFloat, layout: TimelineLayout, _ a: SourceAnalysis) {
        let t = vp.start + Double(p.x / max(width, 1)) * vp.length
        let doubleClick = (NSApp.currentEvent?.clickCount ?? 1) >= 2
        let inStrip = p.y >= TimelineLayout.ruler && p.y < TimelineLayout.ruler + TimelineLayout.strip
        if let i = model.partIndex(at: t) {
            if inStrip || doubleClick { model.focused = i }
            if doubleClick && inStrip && model.regionsUnlocked {
                model.promptRename(i)
                return
            }
            if doubleClick {
                vp.show(a.parts[i].start(a.sampleRate), a.parts[i].end(a.sampleRate))
                return
            }
            if inStrip {
                if NSEvent.modifierFlags.contains(.command) {
                    if model.checked.contains(i) { model.checked.remove(i) } else { model.checked.insert(i) }
                }
                return
            }
        }
        model.seek(to: t)
    }

    // MARK: scroll wheel / pinch

    private func installMonitor() {
        guard hover.monitor == nil else { return }
        let vp = self.vp
        hover.monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify]) { event in
            var handled = false
            MainActor.assumeIsolated {
                guard vp.hovering else { return }
                if event.type == .magnify {
                    vp.zoom(1 + Double(event.magnification), around: vp.hoverTime)
                    handled = true
                } else if event.modifierFlags.contains(.command) || event.modifierFlags.contains(.option) {
                    let dy = Double(event.scrollingDeltaY) * (event.hasPreciseScrollingDeltas ? 0.01 : 0.1)
                    vp.zoom(exp(dy), around: vp.hoverTime)
                    handled = true
                } else {
                    var dx = Double(event.scrollingDeltaX)
                    if abs(dx) < abs(Double(event.scrollingDeltaY)) { dx = Double(event.scrollingDeltaY) }
                    if dx != 0 {
                        let px = event.hasPreciseScrollingDeltas ? dx : dx * 12
                        vp.pan(seconds: -px / 800 * vp.length)
                        handled = true
                    }
                }
            }
            return handled ? nil : event
        }
    }

    private func removeMonitor() {
        if let m = hover.monitor { NSEvent.removeMonitor(m) }
        hover.monitor = nil
    }
}

@MainActor
final class HoverState: ObservableObject {
    @Published var x: CGFloat?
    var monitor: Any?
    var dragging: (Int, Bool)?
}

// MARK: - Static drawing

struct TimelineCanvas: View {
    let analysis: SourceAnalysis
    let start: Double
    let length: Double
    let layout: TimelineLayout
    let checked: Set<Int>
    let focused: Int?
    let showMomentary: Bool
    let profile: TargetProfile
    var unlocked = false

    var body: some View {
        Canvas(rendersAsynchronously: false) { ctx, size in
            draw(&ctx, size)
        }
    }

    private func x(_ t: Double, _ w: CGFloat) -> CGFloat { CGFloat((t - start) / length) * w }

    private func draw(_ ctx: inout GraphicsContext, _ size: CGSize) {
        let w = size.width
        let a = analysis
        let sr = a.sampleRate
        let bg = Color(nsColor: .textBackgroundColor)
        ctx.fill(Path(CGRect(x: 0, y: layout.waveY, width: w, height: layout.height - layout.waveY)), with: .color(bg.opacity(0.6)))

        // part regions
        for (i, p) in a.parts.enumerated() {
            let x0 = x(p.start(sr), w), x1 = x(p.end(sr), w)
            guard x1 >= 0, x0 <= w else { continue }
            let c = Palette.track(i)
            let r = CGRect(x: x0, y: layout.waveY, width: x1 - x0, height: layout.height - layout.waveY)
            ctx.fill(Path(r), with: .color(c.opacity(checked.contains(i) ? 0.10 : 0.03)))
        }

        drawRuler(&ctx, w)
        drawStrip(&ctx, w)
        if layout.showWave { drawWave(&ctx, w) }
        if layout.showLoud { drawLoudness(&ctx, w) }
        drawMarkers(&ctx, w, size.height)

        // lane separators
        var sep = Path()
        for y in [layout.waveY, layout.loudY] where y < layout.height {
            sep.move(to: CGPoint(x: 0, y: y)); sep.addLine(to: CGPoint(x: w, y: y))
        }
        ctx.stroke(sep, with: .color(.secondary.opacity(0.25)), lineWidth: 0.5)
    }

    private func drawRuler(_ ctx: inout GraphicsContext, _ w: CGFloat) {
        let pxPerSec = Double(w) / length
        let steps: [Double] = [0.05, 0.1, 0.2, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 1800]
        let step = steps.first { $0 * pxPerSec >= 70 } ?? 3600
        var t = (start / step).rounded(.down) * step
        var ticks = Path()
        while t <= start + length {
            let px = x(t, w)
            ticks.move(to: CGPoint(x: px, y: TimelineLayout.ruler - 5))
            ticks.addLine(to: CGPoint(x: px, y: TimelineLayout.ruler))
            let label: String
            if step < 1 {
                label = String(format: "%d:%04.1f", Int(t) / 60, t.truncatingRemainder(dividingBy: 60))
            } else {
                label = Fmt.time(t).components(separatedBy: ".").first ?? ""
            }
            ctx.draw(Text(label).font(.system(size: 9).monospacedDigit()).foregroundStyle(.secondary),
                     at: CGPoint(x: px + 2, y: 1), anchor: .topLeading)
            t += step
        }
        ctx.stroke(ticks, with: .color(.secondary.opacity(0.6)), lineWidth: 1)
    }

    private func drawStrip(_ ctx: inout GraphicsContext, _ w: CGFloat) {
        let sr = analysis.sampleRate
        let y = TimelineLayout.ruler + 2, h = TimelineLayout.strip - 4
        for (i, p) in analysis.parts.enumerated() {
            let x0 = x(p.start(sr), w), x1 = x(p.end(sr), w)
            guard x1 >= 0, x0 <= w else { continue }
            let rect = CGRect(x: x0, y: y, width: max(1, x1 - x0), height: h)
            let c = Palette.track(i)
            let path = Path(roundedRect: rect, cornerRadius: 4)
            ctx.fill(path, with: .color(c.opacity(checked.contains(i) ? 0.85 : 0.28)))
            if focused == i {
                ctx.stroke(path, with: .color(.primary), lineWidth: 2)
            }
            if unlocked {
                // drag handles at both edges, through all lanes
                for hx in [x0, x1] {
                    var edge = Path()
                    edge.move(to: CGPoint(x: hx, y: y)); edge.addLine(to: CGPoint(x: hx, y: layout.height))
                    ctx.stroke(edge, with: .color(.orange.opacity(0.9)), lineWidth: 2)
                    ctx.fill(Path(roundedRect: CGRect(x: hx - 4, y: y + 2, width: 8, height: h - 4), cornerRadius: 2),
                             with: .color(.orange))
                }
            }
            var inner = ctx
            inner.clip(to: Path(rect.insetBy(dx: 4, dy: 0)))
            let visibleX = max(rect.minX, 0) + 5
            inner.draw(Text("\(i + 1). \(p.name)").font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(checked.contains(i) ? Color.white : Color.primary),
                       at: CGPoint(x: visibleX, y: rect.midY), anchor: .leading)
        }
    }

    private func drawWave(_ ctx: inout GraphicsContext, _ w: CGFloat) {
        let env = analysis.waveform
        guard env.count > 0 else { return }
        let sr = analysis.sampleRate
        let top = layout.waveY + 4
        let h = TimelineLayout.wave - 8
        let mid = top + h / 2
        let half = h / 2
        let bucketDur = env.bucketDuration
        let partBounds = analysis.parts.map { ($0.start(sr), $0.end(sr)) }

        var paths: [Int: (Path, Path)] = [:]   // part index (−1 outside) → (peak, rms)
        let cols = Int(w.rounded(.up))
        for col in 0..<cols {
            let t0 = start + Double(col) / Double(w) * length
            let t1 = start + Double(col + 1) / Double(w) * length
            let b0 = Int(t0 / bucketDur)
            let b1 = max(b0 + 1, Int(t1 / bucketDur))
            guard b0 < env.count, b1 > 0 else { continue }
            let (mn, mx, rms) = env.reduce(b0, b1)
            let tc = (t0 + t1) / 2
            let k = partBounds.firstIndex { tc >= $0.0 && tc < $0.1 } ?? -1
            var entry = paths[k] ?? (Path(), Path())
            let yTop = mid - CGFloat(min(1, mx)) * half
            let yBot = mid - CGFloat(max(-1, mn)) * half
            entry.0.addRect(CGRect(x: CGFloat(col), y: yTop, width: 1, height: max(0.5, yBot - yTop)))
            let r = CGFloat(min(1, rms)) * half
            entry.1.addRect(CGRect(x: CGFloat(col), y: mid - r, width: 1, height: max(0.5, 2 * r)))
            paths[k] = entry
        }
        for (k, p) in paths {
            let c = k >= 0 ? Palette.track(k) : Color.gray
            let dim = k >= 0 && !checked.contains(k)
            ctx.fill(p.0, with: .color(c.opacity(dim ? 0.35 : 0.75)))
            ctx.fill(p.1, with: .color(c.opacity(dim ? 0.5 : 1.0)))
        }
        // 0 line and −6 dBFS guides
        var guide = Path()
        guide.move(to: CGPoint(x: 0, y: mid)); guide.addLine(to: CGPoint(x: w, y: mid))
        ctx.stroke(guide, with: .color(.secondary.opacity(0.3)), lineWidth: 0.5)
        ctx.draw(Text("Waveform").font(.system(size: 9)).foregroundStyle(.secondary),
                 at: CGPoint(x: 4, y: layout.waveY + 3), anchor: .topLeading)
    }

    private func loudRange() -> ClosedRange<Double> {
        let r = analysis.whole
        let target = profile.integrated
        let top = min(3, max((r.maxMomentary ?? -10) + 2, target + 4))
        let lows = analysis.partResults.compactMap(\.integrated)
        let bottom = max(-60, min(target - 14, (lows.min() ?? target) - 12))
        return floor(bottom)...ceil(top)
    }

    private func drawLoudness(_ ctx: inout GraphicsContext, _ w: CGFloat) {
        let r = analysis.whole
        let sr = analysis.sampleRate
        let range = loudRange()
        let top = layout.loudY + 6
        let h = TimelineLayout.loud - 12
        func y(_ v: Double) -> CGFloat {
            let c = min(max(v, range.lowerBound), range.upperBound)
            return top + CGFloat((range.upperBound - c) / (range.upperBound - range.lowerBound)) * h
        }
        // grid
        var grid = Path()
        let gstep: Double = (range.upperBound - range.lowerBound) > 36 ? 10 : 6
        var g = (range.upperBound / gstep).rounded(.down) * gstep
        while g >= range.lowerBound {
            grid.move(to: CGPoint(x: 0, y: y(g))); grid.addLine(to: CGPoint(x: w, y: y(g)))
            ctx.draw(Text(Fmt.num(g, 0)).font(.system(size: 9).monospacedDigit()).foregroundStyle(.secondary),
                     at: CGPoint(x: 3, y: y(g) - 1), anchor: .bottomLeading)
            g -= gstep
        }
        ctx.stroke(grid, with: .color(.secondary.opacity(0.15)), lineWidth: 0.5)

        // target band + line
        let band = CGRect(x: 0, y: y(profile.integrated + profile.tolerance), width: w,
                          height: y(profile.integrated - profile.tolerance) - y(profile.integrated + profile.tolerance))
        ctx.fill(Path(band), with: .color(profile.color.opacity(0.10)))
        var tl = Path()
        tl.move(to: CGPoint(x: 0, y: y(profile.integrated))); tl.addLine(to: CGPoint(x: w, y: y(profile.integrated)))
        ctx.stroke(tl, with: .color(profile.color.opacity(0.9)), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
        ctx.draw(Text("\(profile.name)  \(Fmt.num(profile.integrated))").font(.system(size: 9)).foregroundStyle(profile.color),
                 at: CGPoint(x: w - 4, y: y(profile.integrated) - 1), anchor: .bottomTrailing)

        // curves
        func curve(_ values: [Float], color: Color, width lw: CGFloat) {
            let hop = r.hopDuration
            guard !values.isEmpty else { return }
            let k0 = max(0, Int(start / hop) - 2)
            let k1 = min(values.count - 1, Int((start + length) / hop) + 2)
            guard k1 > k0 else { return }
            let stride = max(1, (k1 - k0) / max(1, Int(w)))
            var path = Path()
            var penDown = false
            var k = k0
            while k <= k1 {
                // within a stride keep the max (so peaks survive decimation)
                var v: Float = -.infinity
                for j in k..<min(k + stride, k1 + 1) where values[j].isFinite { v = max(v, values[j]) }
                if v.isFinite && Double(v) > range.lowerBound - 20 {
                    let p = CGPoint(x: x(Double(k + 1) * hop, w), y: y(Double(v)))
                    if penDown { path.addLine(to: p) } else { path.move(to: p); penDown = true }
                } else {
                    penDown = false
                }
                k += stride
            }
            ctx.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: lw, lineJoin: .round))
        }
        if showMomentary { curve(r.momentary, color: .gray.opacity(0.6), width: 0.8) }
        curve(r.shortTerm, color: .accentColor, width: 1.6)

        // per-part integrated loudness
        for (i, p) in analysis.parts.enumerated() {
            guard let iv = analysis.partResults[i].integrated else { continue }
            let x0 = max(0, x(p.start(sr), w)), x1 = min(w, x(p.end(sr), w))
            guard x1 > x0 else { continue }
            var seg = Path()
            seg.move(to: CGPoint(x: x0, y: y(iv))); seg.addLine(to: CGPoint(x: x1, y: y(iv)))
            ctx.stroke(seg, with: .color(.orange), style: StrokeStyle(lineWidth: 2, dash: [6, 3]))
            if x1 - x0 > 60 {
                ctx.draw(Text("I \(Fmt.num(iv))").font(.system(size: 10, weight: .semibold).monospacedDigit()).foregroundStyle(.orange),
                         at: CGPoint(x: x0 + 4, y: y(iv) - 2), anchor: .bottomLeading)
            }
        }
        ctx.draw(Text("Loudness (LUFS) – short-term\(showMomentary ? " / momentary" : ""), part integrated")
                    .font(.system(size: 9)).foregroundStyle(.secondary),
                 at: CGPoint(x: 26, y: layout.loudY + 3), anchor: .topLeading)
    }

    private func drawMarkers(_ ctx: inout GraphicsContext, _ w: CGFloat, _ h: CGFloat) {
        let sr = analysis.sampleRate
        for m in analysis.markers {
            let px = x(Double(m.frame) / sr, w)
            guard px >= -1, px <= w + 1 else { continue }
            var line = Path()
            line.move(to: CGPoint(x: px, y: TimelineLayout.ruler)); line.addLine(to: CGPoint(x: px, y: layout.height))
            if m.isEnd {
                ctx.stroke(line, with: .color(.secondary.opacity(0.8)), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                ctx.draw(Text("end").font(.system(size: 9)).foregroundStyle(.secondary),
                         at: CGPoint(x: px - 2, y: layout.waveY + 2), anchor: .topTrailing)
            } else {
                ctx.stroke(line, with: .color(.primary.opacity(0.55)), lineWidth: 1)
            }
            var tri = Path()
            tri.move(to: CGPoint(x: px - 4, y: TimelineLayout.ruler - 6))
            tri.addLine(to: CGPoint(x: px + 4, y: TimelineLayout.ruler - 6))
            tri.addLine(to: CGPoint(x: px, y: TimelineLayout.ruler))
            tri.closeSubpath()
            ctx.fill(tri, with: .color(m.isEnd ? .secondary : .primary))
        }
    }
}

// MARK: - Overlays

struct PlayheadOverlay: View {
    @EnvironmentObject private var player: PlayerEngine
    @ObservedObject var vp: Viewport
    let height: CGFloat
    let width: CGFloat

    var body: some View {
        let t = player.position
        let px = CGFloat((t - vp.start) / vp.length) * width
        ZStack(alignment: .topLeading) {
            if px >= 0 && px <= width && (player.hasFile) {
                Rectangle().fill(Color.primary.opacity(0.9))
                    .frame(width: 1.5, height: height)
                    .offset(x: px - 0.75)
            }
        }
        .frame(width: width, height: height, alignment: .topLeading)
        .allowsHitTesting(false)
        .onChange(of: player.position) { _, newValue in
            // follow the playhead
            if player.isPlaying, newValue > vp.end - vp.length * 0.02 || newValue < vp.start {
                vp.start = newValue - vp.length * 0.05
                vp.clamp()
            }
        }
    }
}

struct HoverOverlay: View {
    @ObservedObject var hover: HoverState
    let analysis: SourceAnalysis
    @ObservedObject var vp: Viewport
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let hx = hover.x {
                let t = vp.start + Double(hx / max(width, 1)) * vp.length
                Rectangle().fill(Color.secondary.opacity(0.6))
                    .frame(width: 1, height: height)
                    .offset(x: hx)
                Text(readout(t))
                    .font(.caption.monospacedDigit())
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 5))
                    .fixedSize()
                    .offset(x: hx > width - 260 ? hx - 250 : hx + 8, y: TimelineLayout.ruler + TimelineLayout.strip + 4)
            }
        }
        .frame(width: width, height: height, alignment: .topLeading)
        .allowsHitTesting(false)
    }

    private func readout(_ t: Double) -> String {
        let r = analysis.whole
        let sr = analysis.sampleRate
        let part = analysis.parts.first { t >= $0.start(sr) && t < $0.end(sr) }
        var s = String(format: "%d:%06.3f", Int(t) / 60, t.truncatingRemainder(dividingBy: 60))
        s += "   M \(Fmt.num(r.value(r.momentary, at: t)))   S \(Fmt.num(r.value(r.shortTerm, at: t)))"
        if let part { s += "   ▸ \(part.name)" }
        return s
    }
}

/// Whole-file overview with the visible window; drag or click to move.
struct OverviewBar: View {
    let analysis: SourceAnalysis
    @ObservedObject var vp: Viewport
    let checked: Set<Int>

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            ZStack(alignment: .topLeading) {
                Canvas { ctx, size in
                    let env = analysis.waveform
                    let sr = analysis.sampleRate
                    let d = analysis.duration
                    ctx.fill(Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 4),
                             with: .color(.secondary.opacity(0.08)))
                    for (i, p) in analysis.parts.enumerated() {
                        let x0 = CGFloat(p.start(sr) / d) * size.width, x1 = CGFloat(p.end(sr) / d) * size.width
                        ctx.fill(Path(CGRect(x: x0, y: 0, width: x1 - x0, height: size.height)),
                                 with: .color(Palette.track(i).opacity(checked.contains(i) ? 0.25 : 0.08)))
                    }
                    guard env.count > 0 else { return }
                    var path = Path()
                    let cols = Int(size.width)
                    for c in 0..<cols {
                        let b0 = c * env.count / max(cols, 1), b1 = max(b0 + 1, (c + 1) * env.count / max(cols, 1))
                        let (mn, mx, _) = env.reduce(b0, b1)
                        let y0 = size.height / 2 - CGFloat(mx) * size.height / 2
                        let y1 = size.height / 2 - CGFloat(mn) * size.height / 2
                        path.addRect(CGRect(x: CGFloat(c), y: y0, width: 1, height: max(0.5, y1 - y0)))
                    }
                    ctx.fill(path, with: .color(.secondary.opacity(0.7)))
                }
                let x0 = CGFloat(vp.start / max(vp.duration, 0.001)) * w
                let x1 = CGFloat(vp.end / max(vp.duration, 0.001)) * w
                RoundedRectangle(cornerRadius: 3)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .background(RoundedRectangle(cornerRadius: 3).fill(Color.accentColor.opacity(0.12)))
                    .frame(width: max(6, x1 - x0), height: h)
                    .offset(x: x0)
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                vp.center(on: Double(g.location.x / max(w, 1)) * vp.duration)
            })
        }
        .help("Overview – drag to move the visible range")
    }
}
