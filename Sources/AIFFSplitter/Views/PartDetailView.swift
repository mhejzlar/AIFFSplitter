import SwiftUI
import LoudnessKit
import SplitterCore

struct PartDetailView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        if let i = model.focused, model.parts.indices.contains(i), let r = model.result(i) {
            let p = model.parts[i]
            let profile = model.profile
            let short = p.duration(model.sampleRate) < 3
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .firstTextBaseline) {
                        Circle().fill(Palette.track(i)).frame(width: 10, height: 10)
                        Text("\(i + 1). \(p.name)").font(.title2.weight(.semibold))
                        Text("\(Fmt.time(p.start(model.sampleRate))) – \(Fmt.time(p.end(model.sampleRate)))")
                            .foregroundStyle(.secondary).monospacedDigit()
                        Spacer()
                        PartTransport(index: i)
                    }
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4), spacing: 10) {
                        StatTile(title: "Integrated", value: Fmt.num(r.integrated), unit: "LUFS",
                                 status: StatusRules.integrated(r.integrated, profile),
                                 subtitle: r.integrated.map { "\(Fmt.num($0 - profile.integrated, signed: true)) LU vs target" })
                        StatTile(title: "True peak", value: Fmt.num(r.truePeak), unit: "dBTP",
                                 status: StatusRules.truePeak(r.truePeak, profile),
                                 subtitle: "ceiling \(Fmt.num(profile.maxTruePeak))")
                        StatTile(title: "Loudness range", value: short ? "—" : Fmt.num(r.loudnessRange), unit: "LU",
                                 status: StatusRules.lra(r.loudnessRange, profile),
                                 subtitle: short ? "part < 3 s" : nil)
                        StatTile(title: "PLR", value: Fmt.num(r.plr), unit: "dB", status: profile.category == .music ? StatusRules.plr(r.plr) : .neutral,
                                 subtitle: "peak to loudness")
                        StatTile(title: "Short-term max", value: short ? "—" : Fmt.num(r.maxShortTerm), unit: "LUFS",
                                 subtitle: short ? "part < 3 s" : r.maxShortTermTime.map { "at +\(Fmt.time($0))" })
                        StatTile(title: "Momentary max", value: Fmt.num(r.maxMomentary), unit: "LUFS")
                        StatTile(title: "Sample peak", value: Fmt.num(r.samplePeak), unit: "dBFS")
                        StatTile(title: "Correlation", value: Fmt.num(r.correlation, 2), unit: "",
                                 status: (r.correlation ?? 1) < 0 ? .bad : .neutral,
                                 subtitle: r.monoDrop.map { "mono \(Fmt.num(-$0, signed: true)) LU" })
                    }
                    ExportPlanBox(index: i)
                    SectionHeader(title: "Recommendations for \(profile.name)", systemImage: "lightbulb")
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Recommendations.make(for: r, profile: profile)) { RecommendationRow(rec: $0) }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 20)
            }
        } else {
            Text("Select a part in the list or on the timeline.")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// Play part → Pause while playing (resume when paused), plus Stop back to the part start.
struct PartTransport: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var player: PlayerEngine
    let index: Int

    var body: some View {
        let p = model.parts[index]
        let start = p.start(model.sampleRate), end = p.end(model.sampleRate)
        let inPart = player.position > start + 0.01 && player.position < end - 0.05
        HStack(spacing: 6) {
            if player.isPlaying && inPart {
                Button { player.pause() } label: { Label("Pause", systemImage: "pause.fill") }
            } else if inPart {
                Button { model.playPart(index, from: player.position) } label: { Label("Resume", systemImage: "play.fill") }
            } else {
                Button { model.playPart(index) } label: { Label("Play part", systemImage: "play.fill") }
            }
            if inPart || player.isPlaying {
                Button { player.stop(at: start) } label: { Label("Stop", systemImage: "stop.fill") }
            }
        }
    }
}

/// What the export will do to this part's loudness.
struct ExportPlanBox: View {
    @EnvironmentObject private var model: AppModel
    let index: Int

    var body: some View {
        let r = model.result(index)
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "dial.medium").foregroundStyle(.tint).font(.title3)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    NeedDot(advice: model.advice(index), size: 11)
                    Text(model.advice(index).map { "\($0.need.label): \($0.reason)" } ?? "")
                        .font(.callout)
                    Spacer()
                    Picker("Correction", selection: Binding(get: { model.mode(for: index) }, set: { model.setMode($0, for: index) })) {
                        ForEach(CorrectionMode.allCases) { Text($0.label).tag($0) }
                    }
                    .frame(width: 280)
                }
                if model.mode(for: index) == .none {
                    Text("Export without loudness correction").font(.callout.weight(.semibold))
                    if let i = r?.integrated {
                        let fix = FixPlan.make(integrated: i, truePeak: r?.truePeak ?? -.infinity,
                                               target: model.profile.integrated, ceiling: model.profile.maxTruePeak, mode: .limiter)
                        Text("To reach \(Fmt.num(model.profile.integrated)) LUFS this part needs \(Fmt.db(fix.gainDB, signed: true))\(fix.useLimiter ? ", with up to \(Fmt.num(fix.overCeilingDB)) dB of true-peak limiting" : "").  Turn on loudness correction in the export panel to apply it.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                } else if let plan = model.plan(for: index), let fix = plan.plan {
                    Text("On export: \(model.mode(for: index).label), \(Fmt.db(fix.gainDB, signed: true))\(model.commonGain && model.checked.contains(index) ? " (common gain)" : "")")
                        .font(.callout.weight(.semibold))
                    Text("\(Fmt.lufs(r?.integrated)) → \(Fmt.lufs(fix.predictedLoudness)),  true peak \(Fmt.dbtp(r?.truePeak)) → \(Fmt.dbtp(fix.predictedTruePeak))\(plan.correction.limiterCeilingDB != nil && fix.overCeilingDB > 0 ? ",  limiter ≈ \(Fmt.num(fix.overCeilingDB)) dB" : "")")
                        .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                    ForEach(fix.warnings, id: \.self) { w in
                        Label(w, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                    }
                    Text("The written file is re-measured and, if fades or the limiter moved it, rendered again to land on the target.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !model.checked.contains(index) {
                    Text("This part is not checked for export.").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.07)))
    }
}
