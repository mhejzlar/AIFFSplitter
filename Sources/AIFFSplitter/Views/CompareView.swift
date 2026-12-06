import SwiftUI
import Charts
import LoudnessKit
import SplitterCore

struct ChartPoint: Identifiable {
    let id: Int
    let t: Double
    let v: Double
}

enum CurveMode: String, CaseIterable, Identifiable {
    case measured, matched, exported
    var id: String { rawValue }
    var label: String {
        switch self {
        case .measured: return "As measured"
        case .matched: return "Loudness-matched"
        case .exported: return "After export correction"
        }
    }
}

struct CompareView: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var ui = CompareUIState()

    private struct Curve: Identifiable {
        let id: Int
        let label: String
        let color: Color
        let points: [ChartPoint]
    }

    var body: some View {
        let idx = model.comparedIndices
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if model.checked.isEmpty {
                    Text("No part is checked – comparing all parts.").font(.caption).foregroundStyle(.secondary)
                }
                adviceBox(idx)
                HStack(alignment: .top, spacing: 16) {
                    VStack(alignment: .leading, spacing: 6) {
                        SectionHeader(title: "Integrated loudness per part", systemImage: "chart.bar")
                        barChart(idx).frame(height: 240)
                    }
                    .frame(maxWidth: 420)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            SectionHeader(title: "Short-term loudness from part start", systemImage: "waveform.path.ecg")
                            Spacer()
                            Picker("", selection: $ui.curveMode) {
                                ForEach(CurveMode.allCases) { Text($0.label).tag($0) }
                            }
                            .labelsHidden()
                            .frame(width: 200)
                        }
                        overlayChart(idx).frame(height: 240)
                    }
                }
                CompareTable(indices: idx)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 20)
        }
    }

    // MARK: advice

    @ViewBuilder
    private func adviceBox(_ idx: [Int]) -> some View {
        let recs = compareAdvice(idx)
        if !recs.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(recs) { RecommendationRow(rec: $0) }
            }
        }
    }

    private func compareAdvice(_ idx: [Int]) -> [Recommendation] {
        let p = model.profile
        let pairs = idx.compactMap { i in model.result(i)?.integrated.map { (i, $0) } }
        guard pairs.count >= 2 else { return [] }
        var out: [Recommendation] = []
        let values = pairs.map(\.1)
        let spread = (values.max() ?? 0) - (values.min() ?? 0)
        let loud = pairs.max { $0.1 < $1.1 }!, quiet = pairs.min { $0.1 < $1.1 }!
        let names = "loudest “\(model.parts[loud.0].name)” \(Fmt.num(loud.1)), quietest “\(model.parts[quiet.0].name)” \(Fmt.num(quiet.1)) LUFS"
        if spread > 3 {
            out.append(Recommendation(.warning, "Parts differ by \(Fmt.num(spread)) LU",
                "\(names). If they are played one after another (a show, an album), decide whether that difference is intended.",
                logic: "To even them out: Export ▸ Loudness correction with “Common gain” off normalises each part to \(Fmt.num(p.integrated)) LUFS. To keep the intended balance, turn “Common gain” on."))
        } else {
            out.append(Recommendation(.ok, "Parts are within \(Fmt.num(spread)) LU of each other", names + "."))
        }
        let album = AlbumLoudness(results: idx.compactMap { model.result($0) })
        if let ai = album.integrated {
            out.append(Recommendation(.info, "All compared parts together: \(Fmt.lufs(ai)), true peak \(Fmt.dbtp(album.truePeak))",
                "A common gain of \(Fmt.db(p.integrated - ai, signed: true)) would bring the set to \(Fmt.num(p.integrated)) LUFS while keeping the balance between parts."))
        }
        let tps = idx.compactMap { i in model.result(i).map { (i, $0.truePeak) } }.filter { $0.1 > p.maxTruePeak + 0.05 }
        if !tps.isEmpty {
            out.append(Recommendation(.warning, "\(tps.count) part\(tps.count == 1 ? "" : "s") above the \(Fmt.dbtp(p.maxTruePeak)) ceiling",
                tps.map { "\(model.parts[$0.0].name) \(Fmt.dbtp($0.1))" }.joined(separator: ", "),
                logic: "Use “Gain + true-peak limiter” on export, or lower the limiter ceiling in Logic."))
        }
        return out
    }

    // MARK: charts

    private func barChart(_ idx: [Int]) -> some View {
        let p = model.profile
        let items = idx.compactMap { i -> (Int, String, Double, Double)? in
            guard let r = model.result(i), let v = r.integrated else { return nil }
            return (i, "\(i + 1)", v, r.truePeak)
        }
        let low = min(p.integrated - 10, (items.map(\.2).min() ?? p.integrated) - 4)
        let floorV = (low / 3).rounded(.down) * 3
        return Chart {
            RectangleMark(yStart: .value("lo", p.integrated - p.tolerance), yEnd: .value("hi", p.integrated + p.tolerance))
                .foregroundStyle(p.color.opacity(0.12))
            RuleMark(y: .value("Target", p.integrated))
                .foregroundStyle(p.color)
                .lineStyle(StrokeStyle(lineWidth: 1, dash: [5, 4]))
                .annotation(position: .top, alignment: .trailing) {
                    Text("target \(Fmt.num(p.integrated))").font(.caption2).foregroundStyle(p.color)
                }
            ForEach(items, id: \.0) { item in
                BarMark(x: .value("Part", item.1), yStart: .value("Floor", floorV), yEnd: .value("LUFS", item.2), width: .ratio(0.6))
                    .foregroundStyle(Palette.track(item.0))
                    .annotation(position: .top) {
                        Text(Fmt.num(item.2)).font(.caption2.monospacedDigit())
                    }
            }
        }
        .chartYScale(domain: floorV...max(0, p.integrated + 4))
        .chartYAxisLabel("LUFS")
        .chartXAxisLabel("Part")
    }

    private func curves(_ idx: [Int]) -> [Curve] {
        let plans = model.plans
        let match = model.profile.integrated
        return idx.compactMap { i in
            guard let r = model.result(i) else { return nil }
            var series = r.shortTerm
            if !series.contains(where: \.isFinite) { series = r.momentary }   // parts < 3 s
            var offset = 0.0
            switch ui.curveMode {
            case .measured: offset = 0
            case .matched: offset = r.integrated.map { match - $0 } ?? 0
            case .exported: offset = (plans[i] ?? model.plan(for: i))?.correction.gainDB ?? 0
            }
            let step = max(1, series.count / 500)
            var pts: [ChartPoint] = []
            var k = 0
            while k < series.count {
                var v: Float = -.infinity
                for j in k..<min(k + step, series.count) where series[j].isFinite { v = max(v, series[j]) }
                if v.isFinite && v > -70 { pts.append(ChartPoint(id: k, t: r.time(ofHop: k), v: Double(v) + offset)) }
                k += step
            }
            return Curve(id: i, label: "\(i + 1). \(model.parts[i].name)", color: Palette.track(i), points: pts)
        }
    }

    private func overlayChart(_ idx: [Int]) -> some View {
        let cs = curves(idx)
        let p = model.profile
        let all = cs.flatMap { $0.points.map(\.v) }
        let top = min(3, ((all.max() ?? p.integrated) + 3).rounded(.up))
        let bottom = max(-60, ((all.min() ?? p.integrated - 20) - 3).rounded(.down))
        return Chart {
            RuleMark(y: .value("Target", p.integrated))
                .foregroundStyle(p.color.opacity(0.8))
                .lineStyle(StrokeStyle(lineWidth: 1, dash: [5, 4]))
            ForEach(cs) { c in
                ForEach(c.points) { pt in
                    LineMark(x: .value("Time", pt.t), y: .value("LUFS", min(max(pt.v, bottom), top)), series: .value("Part", c.label))
                        .foregroundStyle(by: .value("Part", c.label))
                        .lineStyle(StrokeStyle(lineWidth: 1.5))
                }
            }
        }
        .chartForegroundStyleScale(domain: cs.map(\.label), range: cs.map(\.color))
        .chartYScale(domain: bottom...top)
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 8)) { value in
                AxisGridLine(); AxisTick()
                AxisValueLabel { if let t = value.as(Double.self) { Text(Fmt.time(t).components(separatedBy: ".").first ?? "") } }
            }
        }
        .chartYAxisLabel("LUFS")
        .chartLegend(position: .bottom, alignment: .leading)
    }
}

@MainActor
final class CompareUIState: ObservableObject {
    @Published var curveMode: CurveMode = .measured
}

struct CompareTable: View {
    @EnvironmentObject private var model: AppModel
    let indices: [Int]

    private struct Row: Identifiable {
        let id: Int
        let name: String
        let duration: Double
        let r: LoudnessResult
        let gain: Double?
        let worst: Recommendation?
    }

    var body: some View {
        let p = model.profile
        let plans = model.plans
        let rows: [Row] = indices.compactMap { i in
            guard let r = model.result(i) else { return nil }
            let recs = Recommendations.make(for: r, profile: p)
            let g = model.correctionMode == .none ? nil : (plans[i] ?? model.plan(for: i))?.correction.gainDB
            return Row(id: i, name: model.parts[i].name, duration: model.parts[i].duration(model.sampleRate),
                       r: r, gain: g, worst: recs.first)
        }
        VStack(alignment: .leading, spacing: 6) {
            SectionHeader(title: "Parts", systemImage: "tablecells")
            Grid(alignment: .trailing, horizontalSpacing: 14, verticalSpacing: 6) {
                GridRow {
                    Text("Part").gridColumnAlignment(.leading)
                    Text("Length"); Text("I"); Text("Δ target"); Text("LRA"); Text("S max"); Text("M max")
                    Text("TP"); Text("PLR"); Text("Export gain")
                    Text("Main finding").gridColumnAlignment(.leading)
                }
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Divider()
                ForEach(rows) { row in
                    GridRow {
                        HStack(spacing: 6) {
                            Circle().fill(Palette.track(row.id)).frame(width: 8, height: 8)
                            Text("\(row.id + 1). \(row.name)").lineLimit(1)
                        }
                        .onTapGesture { model.focused = row.id; model.detailMode = .part }
                        Text(Fmt.time(row.duration))
                        Text(Fmt.num(row.r.integrated)).foregroundStyle(color(StatusRules.integrated(row.r.integrated, p)))
                        Text(row.r.integrated.map { Fmt.num($0 - p.integrated, signed: true) } ?? "—")
                        Text(Fmt.num(row.r.loudnessRange))
                        Text(Fmt.num(row.r.maxShortTerm))
                        Text(Fmt.num(row.r.maxMomentary))
                        Text(Fmt.num(row.r.truePeak)).foregroundStyle(color(StatusRules.truePeak(row.r.truePeak, p)))
                        Text(Fmt.num(row.r.plr))
                        Text(row.gain.map { Fmt.db($0, signed: true) } ?? "—")
                        HStack(spacing: 4) {
                            if let w = row.worst {
                                Image(systemName: Palette.severityIcon(w.severity)).foregroundStyle(Palette.severity(w.severity))
                                Text(w.title).lineLimit(1)
                            }
                        }
                    }
                    .font(.callout.monospacedDigit())
                }
            }
            Text("Each part is measured on its own (EBU R128). Short-term max and LRA need at least 3 s.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func color(_ s: TileStatus) -> Color { s == .neutral ? .primary : s.color }
}
