import SwiftUI
import Charts
import LoudnessKit
import SplitterCore

/// Long-term spectrum of each part (adapted from LUFSMeter).
struct SpectrumView: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var ui = SpectrumUIState()

    private struct Curve: Identifiable {
        let id: Int
        let label: String
        let color: Color
        let points: [ChartPoint]
    }

    var body: some View {
        let curves = makeCurves()
        let y = yDomain(curves)
        let refIndex = referenceIndex
        ScrollView {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                SectionHeader(title: "Long-term spectrum per part (1/6 octave, loudness-normalised)", systemImage: "waveform")
                Spacer()
                Picker("Show", selection: $ui.difference) {
                    Text("Spectra").tag(false)
                    Text("Difference vs reference").tag(true)
                }
                .pickerStyle(.segmented)
                .frame(width: 320)
            }
            if ui.difference {
                Picker("Reference part", selection: Binding(get: { refIndex ?? -1 }, set: { model.referencePart = $0 >= 0 ? $0 : nil })) {
                    ForEach(model.comparedIndices, id: \.self) { i in Text("\(i + 1). \(model.parts[i].name)").tag(i) }
                }
                .frame(maxWidth: 380)
            }
            if curves.isEmpty {
                Text("No analysed parts.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 200)
            } else {
                Chart {
                    if ui.difference {
                        RuleMark(y: .value("Zero", 0.0)).foregroundStyle(Color.secondary)
                    }
                    ForEach(curves) { c in
                        ForEach(c.points) { p in
                            LineMark(x: .value("Hz", p.t), y: .value("dB", min(max(p.v, y.lowerBound), y.upperBound)),
                                     series: .value("Part", c.label))
                                .foregroundStyle(by: .value("Part", c.label))
                                .interpolationMethod(.catmullRom)
                        }
                    }
                }
                .chartForegroundStyleScale(domain: curves.map(\.label), range: curves.map(\.color))
                .chartLegend(.hidden)
                .chartXScale(domain: 20.0...20_000.0, type: .log)
                .chartYScale(domain: y)
                .chartXAxis {
                    AxisMarks(values: [20.0, 50.0, 100.0, 200.0, 500.0, 1000.0, 2000.0, 5000.0, 10_000.0, 20_000.0]) { value in
                        AxisGridLine()
                        AxisTick()
                        AxisValueLabel {
                            if let f = value.as(Double.self) { Text(Self.freqLabel(f)) }
                        }
                    }
                }
                .chartYAxis {
                    AxisMarks(values: .stride(by: (y.upperBound - y.lowerBound) <= 24 ? 3 : 6)) { _ in
                        AxisGridLine()
                        AxisTick()
                        AxisValueLabel()
                    }
                }
                .chartXAxisLabel("Frequency (Hz)", position: .bottom, alignment: .center)
                .chartYAxisLabel(ui.difference ? "dB vs reference" : "dB re. integrated loudness")
                .chartOverlay { proxy in
                    GeometryReader { geo in
                        let frame: CGRect = proxy.plotFrame.map { geo[$0] } ?? .zero
                        SpectrumHover(proxy: proxy, plotFrame: frame, curves: curves.map { ($0.label, $0.color, $0.points) },
                                      unit: ui.difference ? "dB vs ref" : "dB")
                    }
                }
                .frame(height: 300)

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), spacing: 12, alignment: .leading)],
                          alignment: .leading, spacing: 4) {
                    ForEach(curves) { c in LegendSwatch(color: c.color, label: c.label) }
                }
                Text("Curves are shifted by each part's integrated loudness, so they compare tonal balance, not level. Bass and treble differences of more than about 3 dB between parts of one show are usually audible.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    private var referenceIndex: Int? {
        let idx = model.comparedIndices
        if let r = model.referencePart, idx.contains(r) { return r }
        return model.focused.flatMap { idx.contains($0) ? $0 : nil } ?? idx.first
    }

    private func yDomain(_ curves: [Curve]) -> ClosedRange<Double> {
        let values = curves.flatMap { c in c.points.filter { $0.t >= 30 && $0.t <= 16_000 }.map(\.v) }
        guard !values.isEmpty else { return -60...0 }
        if ui.difference {
            let m = values.map { abs($0) }.max() ?? 6
            let lim = min(24, max(6, (m / 3).rounded(.up) * 3))
            return -lim...lim
        }
        let top = (((values.max() ?? 0) + 3) / 6).rounded(.up) * 6
        return (top - 54)...top
    }

    private func normalised(_ i: Int) -> [Double]? {
        guard let r = model.result(i), let s = r.spectrum else { return nil }
        let offset = r.integrated ?? 0
        return s.levels.map { $0 - offset }
    }

    private func makeCurves() -> [Curve] {
        let idx = model.comparedIndices.filter { model.result($0)?.spectrum != nil }
        guard !idx.isEmpty else { return [] }
        let refLevels = referenceIndex.flatMap(normalised) ?? []
        return idx.compactMap { i -> Curve? in
            guard let spectrum = model.result(i)?.spectrum, let levels = normalised(i) else { return nil }
            var points: [ChartPoint] = []
            for k in 0..<min(levels.count, spectrum.frequencies.count) {
                let f = spectrum.frequencies[k]
                guard f >= 20, f <= 20_000 else { continue }
                if ui.difference {
                    guard k < refLevels.count else { continue }
                    points.append(ChartPoint(id: k, t: f, v: levels[k] - refLevels[k]))
                } else {
                    points.append(ChartPoint(id: k, t: f, v: levels[k]))
                }
            }
            return Curve(id: i, label: "\(i + 1). \(model.parts[i].name)", color: Palette.track(i), points: points)
        }
    }

    static func freqLabel(_ f: Double) -> String {
        f >= 1000 ? "\(Int(f / 1000))k" : "\(Int(f))"
    }
}

/// Hover read-out for the spectrum: frequency and each curve's value.
struct SpectrumHover: View {
    let proxy: ChartProxy
    let plotFrame: CGRect
    let curves: [(String, Color, [ChartPoint])]
    let unit: String
    @StateObject private var ui = SpectrumHoverState()

    var body: some View {
        ZStack(alignment: .topLeading) {
            Rectangle().fill(Color.clear).contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let p):
                        ui.x = (p.x >= plotFrame.minX && p.x <= plotFrame.maxX) ? p.x : nil
                    case .ended:
                        ui.x = nil
                    }
                }
            if let x = ui.x, let f: Double = proxy.value(atX: x - plotFrame.minX) {
                Rectangle().fill(Color.secondary.opacity(0.6))
                    .frame(width: 1, height: plotFrame.height)
                    .position(x: x, y: plotFrame.midY)
                    .allowsHitTesting(false)
                VStack(alignment: .leading, spacing: 2) {
                    Text(f >= 1000 ? String(format: "%.1f kHz", f / 1000) : String(format: "%.0f Hz", f))
                        .font(.caption.weight(.semibold))
                    ForEach(Array(curves.prefix(8).enumerated()), id: \.offset) { item in
                        let nearest = item.element.2.min { abs(log($0.t / f)) < abs(log($1.t / f)) }
                        HStack(spacing: 4) {
                            Circle().fill(item.element.1).frame(width: 6, height: 6)
                            Text("\(Fmt.num(nearest?.v)) \(unit)").monospacedDigit()
                            Text(item.element.0).lineLimit(1).foregroundStyle(.secondary)
                        }
                        .font(.caption)
                    }
                }
                .padding(6)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                .frame(maxWidth: 260, alignment: .leading)
                .fixedSize()
                .position(x: x < plotFrame.midX ? min(x + 140, plotFrame.maxX - 130) : max(x - 140, plotFrame.minX + 130),
                          y: plotFrame.minY + 60)
                .allowsHitTesting(false)
            }
        }
    }
}

@MainActor
final class SpectrumUIState: ObservableObject {
    @Published var difference = false
}

@MainActor
final class SpectrumHoverState: ObservableObject {
    @Published var x: CGFloat?
}
