import SwiftUI
import AppKit
import LoudnessKit
import SplitterCore

struct ExportPanel: View {
    @EnvironmentObject private var model: AppModel
    private let mp3Encoder = PartExporter.mp3EncoderName
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000]
    /// LAME -V presets with typical average bit rates
    private static let vbrQualities: [(Int, String)] = [
        (0, "~245 kbps (best)"), (1, "~225 kbps"), (2, "~190 kbps"), (3, "~175 kbps"), (4, "~165 kbps"),
        (5, "~130 kbps"), (6, "~115 kbps"), (7, "~100 kbps"), (8, "~85 kbps"), (9, "~65 kbps"),
    ]

    var body: some View {
        Form {
            Section("Output") {
                LabeledContent("Folder") {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(model.resolvedOutputFolder?.lastPathComponent ?? "—")
                            .lineLimit(1).truncationMode(.middle)
                            .help(model.resolvedOutputFolder?.path ?? "")
                        HStack {
                            if model.outputFolder != nil {
                                Button("Default") { model.outputFolder = nil }.buttonStyle(.link)
                            }
                            Button("Choose…") { model.chooseOutputFolder() }.buttonStyle(.link)
                        }
                        .font(.caption)
                    }
                }
                Picker("Format", selection: $model.settings.format) {
                    ForEach(OutputFormat.allCases) { f in
                        Text(f == .mp3 && mp3Encoder == nil ? "MP3 (needs LAME)" : f.label).tag(f)
                    }
                }
                if model.settings.format == .mp3 {
                    Picker("Bit rate", selection: $model.settings.mp3VBR) {
                        Text("Constant (CBR)").tag(false)
                        Text("Variable (VBR)").tag(true)
                    }
                    if model.settings.mp3VBR {
                        Picker("VBR quality", selection: $model.settings.mp3VBRQuality) {
                            ForEach(Self.vbrQualities, id: \.0) { q in Text("V\(q.0) – \(q.1)").tag(q.0) }
                        }
                        Text("Same quality for all exported parts. V0 is the highest quality.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Picker("Bit rate (CBR)", selection: $model.settings.mp3Kbps) {
                            ForEach([320, 256, 192, 128], id: \.self) { Text("\($0) kbps").tag($0) }
                        }
                    }
                    if mp3Encoder == nil {
                        Text("macOS has no MP3 encoder. Install LAME with Homebrew:  brew install lame")
                            .font(.caption).foregroundStyle(.orange).textSelection(.enabled)
                    } else {
                        Text("Encoder: \(mp3Encoder!)").font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Picker("Bit depth", selection: bitBinding) {
                        Text("Source (\(sourceBitsLabel))").tag(0)
                        ForEach(model.settings.format.bitDepths, id: \.self) { b in
                            Text(b == 32 ? "32-bit float" : "\(b)-bit").tag(b)
                        }
                    }
                    if model.effectiveSettings.bitDepth == 16 {
                        Toggle("TPDF dither", isOn: $model.settings.dither)
                    }
                }
                Picker("Sample rate", selection: rateBinding) {
                    Text("Source (\(PartsSidebar.khz(model.sampleRate)))").tag(0.0)
                    ForEach(Self.rates.filter { abs($0 - model.sampleRate) > 1 }, id: \.self) { r in
                        Text("\(PartsSidebar.khz(r)) – resample").tag(r)
                    }
                }
                if abs(model.outputSampleRate - model.sampleRate) > 1 {
                    Text("High-quality resampling (Core Audio mastering SRC) to \(PartsSidebar.khz(model.outputSampleRate)).")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            Section("Fades") {
                LabeledContent("Fade in") { msField($model.settings.fadeInMs) }
                LabeledContent("Fade out") { msField($model.settings.fadeOutMs) }
                Picker("Curve", selection: $model.settings.fadeCurve) {
                    ForEach(FadeCurve.allCases) { Text($0.label).tag($0) }
                }
                Button("Reset to 500 / 1500 ms") {
                    model.settings.fadeInMs = 500
                    model.settings.fadeOutMs = 1500
                }
                .buttonStyle(.link).font(.caption)
            }

            Section("File names") {
                Toggle("Number prefix", isOn: $model.naming.numbered)
                if model.naming.numbered {
                    LabeledContent("Start at") {
                        HStack(spacing: 4) {
                            TextField("", text: $model.naming.startNumber, prompt: Text("01"))
                                .labelsHidden().frame(width: 60).multilineTextAlignment(.trailing)
                            Stepper("", onIncrement: { stepStart(1) }, onDecrement: { stepStart(-1) }).labelsHidden()
                        }
                    }
                    LabeledContent("Separator") {
                        TextField("", text: $model.naming.separator, prompt: Text("space"))
                            .labelsHidden().frame(width: 60).multilineTextAlignment(.trailing)
                    }
                }
                LabeledContent("Suffix") {
                    TextField("", text: $model.naming.suffix, prompt: Text("e.g. _master"))
                        .labelsHidden().frame(width: 140)
                }
                Toggle("Overwrite existing files", isOn: $model.overwrite)
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(model.checkedIndices.prefix(4), id: \.self) { i in
                        Text(model.fileName(for: i)).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                    }
                    if model.checkedIndices.count > 4 {
                        Text("… \(model.checkedIndices.count - 4) more").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }

            Section("Loudness correction") {
                Picker("All parts", selection: $model.correctionMode) {
                    ForEach(CorrectionMode.allCases) { Text($0.label).tag($0) }
                }
                Text(model.correctionMode.help).font(.caption).foregroundStyle(.secondary)
                Button("Use recommended per part") { model.applyRecommendedModes() }
                    .buttonStyle(.link).font(.caption)
                    .help("Green parts: no correction. Orange / red parts: gain, or gain + limiter where the peaks need it.")
                partModesList
                if model.correctionMode != .none || model.checkedIndices.contains(where: { model.mode(for: $0) != .none }) {
                    LabeledContent("Target") { dbField($model.correctionTarget, unit: "LUFS") }
                    LabeledContent("TP ceiling") { dbField($model.correctionCeiling, unit: "dBTP") }
                    if model.correctionTarget != model.profile.integrated || model.correctionCeiling != model.profile.maxTruePeak {
                        Button("Use \(model.profile.name) (\(Fmt.num(model.profile.integrated)) / \(Fmt.num(model.profile.maxTruePeak)))") {
                            model.resetCorrectionToProfile()
                        }
                        .buttonStyle(.link).font(.caption)
                    }
                    Toggle("Common gain (keep balance between parts)", isOn: $model.commonGain)
                    planSummary
                }
            }

            Section {
                if model.isExporting {
                    ExportStatusView()
                } else {
                    Button {
                        model.startExport()
                    } label: {
                        Label("Export \(model.checked.count) part\(model.checked.count == 1 ? "" : "s")", systemImage: "square.and.arrow.up")
                            .frame(maxWidth: .infinity)
                    }
                    .controlSize(.large)
                    .buttonStyle(.borderedProminent)
                    .disabled(model.analysis == nil || model.checked.isEmpty
                              || (model.settings.format == .mp3 && mp3Encoder == nil))
                    if !model.exportResults.isEmpty {
                        Button("Show last export results") { model.showExportResults = true }.buttonStyle(.link)
                    }
                    Button {
                        model.saveSettings(choose: false)
                    } label: {
                        Label("Save settings for the next bounce (⌘S)", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(.link)
                    .help("Saves part names, region edits, checks, loudness correction and export settings next to the AIFF. They are offered again when the re-bounced AIFF is opened.")
                }
            }
        }
        .formStyle(.grouped)
        .disabled(model.analysis == nil)
    }

    // MARK: helpers

    private var sourceBitsLabel: String {
        guard let a = model.analysis else { return "—" }
        if a.isFloat { return model.settings.format == .flac ? "24-bit" : "32-bit float" }
        return "\(min(a.bitDepth, 24))-bit"
    }

    private var bitBinding: Binding<Int> {
        Binding(get: { model.keepSourceBits ? 0 : model.settings.bitDepth },
                set: { v in
                    if v == 0 { model.keepSourceBits = true } else { model.keepSourceBits = false; model.settings.bitDepth = v }
                })
    }

    private var rateBinding: Binding<Double> {
        Binding(get: { model.settings.sampleRate ?? 0 },
                set: { model.settings.sampleRate = $0 == 0 ? nil : $0 })
    }

    /// Steps the start number, keeping its zero padding ("01" → "02", "09" → "10").
    private func stepStart(_ delta: Int) {
        let digits = model.naming.startNumber.filter(\.isNumber)
        let width = max(1, digits.count)
        let n = String(max(0, (Int(digits) ?? 1) + delta))
        model.naming.startNumber = String(repeating: "0", count: max(0, width - n.count)) + n
    }

    private func msField(_ value: Binding<Double>) -> some View {
        HStack(spacing: 4) {
            TextField("", value: value, format: .number.precision(.fractionLength(0)))
                .frame(width: 70).multilineTextAlignment(.trailing)
            Stepper("", value: value, in: 0...60_000, step: 100).labelsHidden()
            Text("ms").foregroundStyle(.secondary)
        }
    }

    private func dbField(_ value: Binding<Double>, unit: String) -> some View {
        HStack(spacing: 4) {
            TextField("", value: value, format: .number.precision(.fractionLength(1)))
                .frame(width: 60).multilineTextAlignment(.trailing)
            Stepper("", value: value, in: -60...0, step: 0.5).labelsHidden()
            Text(unit).foregroundStyle(.secondary)
        }
    }

    /// One row per checked part: traffic light, name, own correction mode.
    private var partModesList: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(model.checkedIndices, id: \.self) { i in
                HStack(spacing: 6) {
                    Button {
                        model.showPart(i)
                    } label: {
                        HStack(spacing: 6) {
                            NeedDot(advice: model.advice(i))
                            Text("\(i + 1). \(model.parts[i].name)").lineLimit(1).truncationMode(.tail)
                                .fontWeight(model.focused == i ? .semibold : .regular)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Show this part's details and zoom the timeline to it")
                    Spacer(minLength: 4)
                    Picker("", selection: Binding(get: { model.mode(for: i) }, set: { model.setMode($0, for: i) })) {
                        ForEach(CorrectionMode.allCases) { m in Text(Self.shortLabel(m)).tag(m) }
                    }
                    .labelsHidden()
                    .frame(width: 118)
                }
                .font(.caption)
                let tags = model.processingTags(for: i)
                Text(tags.isEmpty ? "no processing" : tags.joined(separator: " · "))
                    .font(.caption2).foregroundStyle(tags.isEmpty ? .tertiary : .secondary)
                    .lineLimit(2)
                    .padding(.leading, 15)
            }
            HStack(spacing: 10) {
                ForEach([CorrectionNeed.notNeeded, .optional, .recommended], id: \.rawValue) { n in
                    HStack(spacing: 3) {
                        Circle().fill(n.color).frame(width: 7, height: 7)
                        Text(n == .notNeeded ? "not needed" : n == .optional ? "optional" : "recommended")
                    }
                }
            }
            .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private static func shortLabel(_ m: CorrectionMode) -> String {
        switch m {
        case .none: return "None"
        case .gainOnly: return "Gain"
        case .peakSafe: return "Gain ≤ ceiling"
        case .limiter: return "Gain + limiter"
        }
    }

    @ViewBuilder
    private var planSummary: some View {
        let plans = model.plans
        VStack(alignment: .leading, spacing: 3) {
            ForEach(model.checkedIndices, id: \.self) { i in
                if let p = plans[i], let fix = p.plan {
                    HStack(spacing: 4) {
                        Circle().fill(Palette.track(i)).frame(width: 6, height: 6)
                        Text("\(i + 1).").foregroundStyle(.secondary)
                        Text("\(Fmt.num(model.result(i)?.integrated)) → \(Fmt.num(fix.predictedLoudness))")
                        Spacer()
                        Text(Fmt.db(fix.gainDB, signed: true))
                        if p.correction.limiterCeilingDB != nil && fix.overCeilingDB > 0.05 {
                            Text("lim \(Fmt.num(fix.overCeilingDB))").foregroundStyle(fix.overCeilingDB > 3 ? .orange : .secondary)
                        }
                    }
                    .font(.caption.monospacedDigit())
                }
            }
        }
    }
}

struct ExportStatusView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        let p = model.exportProgress
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Part \(p.partPosition) of \(p.partCount)").font(.callout.weight(.semibold))
                Spacer()
                Button("Cancel") { model.cancelExport() }
            }
            Text(p.partName).lineLimit(1).truncationMode(.middle)
            Text(p.stage).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            ProgressView(value: p.fraction)
            SwiftUI.TimelineView(.periodic(from: .now, by: 1)) { ctx in
                let elapsed = ctx.date.timeIntervalSince(p.start)
                HStack {
                    Text("Elapsed \(Self.clock(elapsed))")
                    Spacer()
                    Text(p.remaining(now: ctx.date).map { "Remaining ≈ \(Self.clock($0))" } ?? "Estimating…")
                }
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
    }

    static func clock(_ s: Double) -> String {
        let t = Int(s.rounded())
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }
}

struct ExportResultsSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            let failed = model.exportResults.filter { $0.error != nil }.count
            Text(failed == 0 ? "Exported \(model.exportResults.count) file\(model.exportResults.count == 1 ? "" : "s")"
                             : "\(failed) of \(model.exportResults.count) exports failed")
                .font(.title3.weight(.semibold))
            if let f = model.resolvedOutputFolder {
                Text(f.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Text("Total time \(ExportStatusView.clock(model.exportTotalSeconds))").font(.caption).foregroundStyle(.secondary)
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
                GridRow {
                    Text("File"); Text("I (LUFS)"); Text("TP (dBTP)"); Text("Gain"); Text("Limiter"); Text("Processing"); Text("Time")
                }
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(model.exportResults) { r in
                    GridRow {
                        HStack(spacing: 6) {
                            Image(systemName: r.error == nil ? "checkmark.circle.fill" : "xmark.octagon.fill")
                                .foregroundStyle(r.error == nil ? .green : .red)
                            Text(r.fileName).lineLimit(1)
                        }
                        if let e = r.error {
                            Text(e).foregroundStyle(.red).gridCellColumns(6).lineLimit(3)
                        } else {
                            Text(Fmt.num(r.integrated))
                            Text(Fmt.num(r.truePeak))
                            Text(Fmt.db(r.gainDB, signed: true))
                            Text(r.limiterDB > 0.05 ? "−\(Fmt.num(r.limiterDB)) dB" : "—")
                            HStack(spacing: 4) {
                                Image(systemName: r.processing.isEmpty ? "circle" : "wand.and.stars")
                                    .foregroundStyle(r.processing.isEmpty ? Color.secondary : Color.orange)
                                Text(r.processing.isEmpty ? "none (plain copy)" : r.processing.joined(separator: " · "))
                                    .font(.caption).lineLimit(2)
                            }
                            .frame(maxWidth: 320, alignment: .leading)
                            Text(ExportStatusView.clock(r.seconds)).font(.caption)
                        }
                    }
                    .font(.callout.monospacedDigit())
                }
            }
            Text("Loudness and true peak are measured on the written files.").font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Show in Finder") { model.revealOutput() }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(minWidth: 880)
    }
}
