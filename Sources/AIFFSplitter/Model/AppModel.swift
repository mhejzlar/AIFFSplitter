import Foundation
import SwiftUI
import AppKit
import UniformTypeIdentifiers
import LoudnessKit
import SplitterCore

enum DetailMode: String, CaseIterable, Identifiable {
    case part, compare, spectrum
    var id: String { rawValue }
    var label: String {
        switch self {
        case .part: return "Part"
        case .compare: return "Compare parts"
        case .spectrum: return "Spectrum"
        }
    }
}

enum ContentKind: String, CaseIterable, Identifiable {
    case music, speech
    var id: String { rawValue }
    var label: String { self == .music ? "Music" : "Speech" }
    var category: ProfileCategory { self == .music ? .music : .speech }
}

enum PartExportState: Equatable {
    case idle, waiting, running(Double), done(String), failed(String)
}

struct ExportResultRow: Identifiable {
    let id: Int
    let fileName: String
    let url: URL?
    let integrated: Double?
    let truePeak: Double?
    let gainDB: Double
    let limiterDB: Double
    let error: String?
    var processing: [String] = []
    var seconds: Double = 0
}

/// Live export status for the panel.
struct ExportProgress {
    var start = Date()
    var partPosition = 0          // 1-based among the exported parts
    var partCount = 0
    var partName = ""
    var stage = ""
    var fraction = 0.0            // overall 0…1 (by audio duration)

    func remaining(now: Date) -> Double? {
        guard fraction > 0.03 else { return nil }
        let e = now.timeIntervalSince(start)
        return e * (1 - fraction) / fraction
    }
}

@MainActor
final class AppModel: ObservableObject {
    let player = PlayerEngine()

    // file / analysis
    @Published var analysis: SourceAnalysis?
    @Published var loadingURL: URL?
    @Published var loadProgress: Double = 0
    @Published var errorMessage: String?
    @Published var infoMessage: String?
    /// Settings file the current part names / edits / export settings came from (nil = defaults).
    @Published var settingsSource: URL?
    @Published var showGuide = false

    // selection
    @Published var checked: Set<Int> = []         // parts to export / compare
    @Published var focused: Int?                   // part shown in the Part tab
    @Published var detailMode: DetailMode = .part
    @Published var referencePart: Int?             // for spectrum difference

    // timeline display
    @Published var showWaveform = true
    @Published var showLoudness = true
    @Published var showMomentary = false
    /// Play parts with the export fades and loudness correction applied
    @Published var previewAsExported = true

    // target
    @Published var contentKind: ContentKind = .music {
        didSet {
            guard oldValue != contentKind else { return }
            profileID = contentKind == .music ? TargetProfile.youTubeMusicID : TargetProfile.youTubeSpeechID
            if !profiles.contains(where: { $0.id == profileID }) { profileID = availableProfiles.first?.id ?? profileID }
        }
    }
    @Published var profileID: UUID = TargetProfile.youTubeMusicID {
        didSet { syncCorrectionTarget() }
    }
    let profiles: [TargetProfile]
    let profilesSource: String

    // export settings
    @Published var settings = ExportSettings() { didSet { saveDefaults() } }
    @Published var keepSourceBits = true
    @Published var naming = NamingScheme() { didSet { saveDefaults() } }
    @Published var outputFolder: URL?
    @Published var overwrite = false
    /// Mode for all parts; changing it clears the per-part settings.
    @Published var correctionMode: CorrectionMode = .none {
        didSet { if oldValue != correctionMode { partModes = [:] } }
    }
    /// Per-part override of the correction mode.
    @Published var partModes: [Int: CorrectionMode] = [:]
    @Published var correctionTarget: Double = -14
    @Published var correctionCeiling: Double = -1
    @Published var commonGain = false
    @Published var exportStates: [Int: PartExportState] = [:]
    @Published var exportResults: [ExportResultRow] = []
    @Published var isExporting = false
    @Published var exportProgress = ExportProgress()
    @Published var showExportResults = false
    private var exportTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?
    private var cancelFlag = CancelFlag()

    init() {
        // Reuse the targets edited in LUFS Meter, if any.
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        let lufsMeterProfiles = base?.appendingPathComponent("LUFSMeter/profiles.json")
        if let url = lufsMeterProfiles, let data = try? Data(contentsOf: url),
           let saved = try? JSONDecoder().decode([TargetProfile].self, from: data), !saved.isEmpty {
            profiles = saved
            profilesSource = "LUFS Meter targets"
        } else {
            profiles = TargetProfile.defaults
            profilesSource = "Default targets"
        }
        if !profiles.contains(where: { $0.id == profileID }) { profileID = profiles[0].id }
        loadDefaults()
        syncCorrectionTarget()
    }

    // MARK: - Derived

    var profile: TargetProfile { profiles.first { $0.id == profileID } ?? profiles[0] }

    var availableProfiles: [TargetProfile] {
        profiles.filter { $0.category == contentKind.category || $0.category == .broadcast }
    }

    var parts: [AudioPart] { analysis?.parts ?? [] }
    var sampleRate: Double { analysis?.sampleRate ?? 48_000 }

    func result(_ i: Int) -> LoudnessResult? {
        guard let a = analysis, a.partResults.indices.contains(i) else { return nil }
        return a.partResults[i]
    }

    var checkedIndices: [Int] { parts.indices.filter { checked.contains($0) } }

    /// Parts shown in Compare / Spectrum: the checked ones, or all when none is checked.
    var comparedIndices: [Int] {
        let c = checkedIndices
        return c.isEmpty ? Array(parts.indices) : c
    }

    static func color(_ i: Int) -> Color { Palette.track(i) }

    /// Effective export settings (bit depth follows the source when "Source" is chosen).
    var effectiveSettings: ExportSettings {
        var s = settings
        if keepSourceBits, let a = analysis {
            s.bitDepth = a.isFloat ? 32 : (a.bitDepth <= 16 ? 16 : 24)
        }
        if s.format == .flac, s.bitDepth > 24 { s.bitDepth = 24 }
        if !s.format.bitDepths.isEmpty, !s.format.bitDepths.contains(s.bitDepth) { s.bitDepth = 24 }
        return s
    }

    var outputSampleRate: Double {
        PartExporter.effectiveSampleRate(effectiveSettings, sourceRate: sampleRate)
    }

    var plans: [Int: CorrectionPlan] {
        let idx = checkedIndices
        let rs = idx.compactMap { result($0) }
        guard rs.count == idx.count else { return [:] }
        let p = CorrectionPlanner.plan(results: rs, modes: idx.map { mode(for: $0) }, target: correctionTarget,
                                       ceiling: correctionCeiling, commonGain: commonGain)
        return Dictionary(uniqueKeysWithValues: zip(idx, p))
    }

    /// Plan for one part as if it were exported (used in the Part tab even when not checked).
    func plan(for i: Int) -> CorrectionPlan? {
        if let p = plans[i] { return p }
        guard let r = result(i) else { return nil }
        return CorrectionPlanner.plan(results: [r], mode: mode(for: i), target: correctionTarget,
                                      ceiling: correctionCeiling, commonGain: false).first
    }

    // MARK: - Settings file (re-apply after a new bounce)

    func makeSession() -> SplitterSession? {
        guard let a = analysis, originalParts.count == a.parts.count else { return nil }
        let sr = a.sampleRate
        let keys = SplitterSession.keys(markerNames: originalParts.map(\.name))
        let entries = a.parts.indices.map { i in
            SplitterSession.Entry(markerName: keys[i].0, occurrence: keys[i].1, name: a.parts[i].name,
                                  startOffset: Double(a.parts[i].startFrame - originalParts[i].startFrame) / sr,
                                  endOffset: Double(a.parts[i].endFrame - originalParts[i].endFrame) / sr,
                                  checked: checked.contains(i), correctionMode: partModes[i])
        }
        return SplitterSession(sourceFileName: a.url.lastPathComponent, parts: entries, export: settings,
                               keepSourceBits: keepSourceBits, naming: naming, overwrite: overwrite,
                               outputFolder: outputFolder?.path, correctionMode: correctionMode,
                               correctionTarget: correctionTarget, correctionCeiling: correctionCeiling,
                               commonGain: commonGain, contentKind: contentKind.rawValue, profileID: profileID,
                               previewAsExported: previewAsExported)
    }

    func saveSettings(choose: Bool) {
        guard let a = analysis, let s = makeSession() else { return }
        var url = SplitterSession.defaultURL(for: a.url)
        if choose {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = url.lastPathComponent
            panel.directoryURL = url.deletingLastPathComponent()
            panel.message = "Settings are re-applied automatically when an AIFF with the same name is opened from this folder."
            guard panel.runModal() == .OK, let u = panel.url else { return }
            url = u
        }
        do {
            try s.write(to: url)
            settingsSource = url
            infoMessage = "Settings saved to \(url.lastPathComponent). After a new bounce from Logic, open the AIFF again: part names, region edits, checks, loudness correction and export settings are applied to the parts with the same marker names."
        } catch {
            errorMessage = "Could not save settings: \(error.localizedDescription)"
        }
    }

    func loadSettingsPanel() {
        guard analysis != nil else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.directoryURL = analysis?.url.deletingLastPathComponent()
        panel.message = "Choose an AIFF Splitter settings file to apply to this file."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { applySession(try SplitterSession.read(from: url), source: url) }
        catch { errorMessage = "Could not read settings: \(error.localizedDescription)" }
    }

    private func offerSavedSettings(for audio: URL) {
        let url = SplitterSession.defaultURL(for: audio)
        guard FileManager.default.fileExists(atPath: url.path),
              let s = try? SplitterSession.read(from: url) else { return }
        let alert = NSAlert()
        alert.messageText = "Apply saved settings?"
        let date = DateFormatter.localizedString(from: s.savedAt, dateStyle: .medium, timeStyle: .short)
        alert.informativeText = "\(url.lastPathComponent) (saved \(date)) has part names, region edits, checks, loudness correction and export settings for \(s.parts.count) part\(s.parts.count == 1 ? "" : "s")."
        alert.addButton(withTitle: "Apply")
        alert.addButton(withTitle: "Ignore")
        if alert.runModal() == .alertFirstButtonReturn { applySession(s, source: url) }
    }

    /// quiet: only report when parts could not be matched (used by Reload).
    func applySession(_ s: SplitterSession, source: URL, quiet: Bool = false) {
        guard var a = analysis, originalParts.count == a.parts.count else { return }
        // global settings (order matters: content kind → profile → target / ceiling → mode → per part)
        settings = s.export
        keepSourceBits = s.keepSourceBits
        naming = s.naming
        overwrite = s.overwrite
        outputFolder = s.outputFolder.map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let k = ContentKind(rawValue: s.contentKind) { contentKind = k }
        if profiles.contains(where: { $0.id == s.profileID }) { profileID = s.profileID }
        correctionTarget = s.correctionTarget
        correctionCeiling = s.correctionCeiling
        commonGain = s.commonGain
        previewAsExported = s.previewAsExported
        correctionMode = s.correctionMode
        partModes = [:]

        // parts: start from the marker regions of this bounce
        a.parts = originalParts
        analysis = a
        let (matched, unmatched) = s.match(markerNames: originalParts.map(\.name))
        let sr = a.sampleRate
        var newChecked = Set(a.parts.indices)
        for (i, e) in matched.sorted(by: { $0.key < $1.key }) {
            if !e.checked { newChecked.remove(i) }
            if let m = e.correctionMode { partModes[i] = m }
            renamePart(i, e.name)
            if e.startOffset != 0 {
                moveBoundary(of: i, start: true, toFrame: originalParts[i].startFrame + Int((e.startOffset * sr).rounded()), commit: e.endOffset == 0)
            }
            if e.endOffset != 0 {
                moveBoundary(of: i, start: false, toFrame: originalParts[i].endFrame + Int((e.endOffset * sr).rounded()), commit: true)
            }
        }
        checked = newChecked
        if !quiet { settingsSource = source }
        var lines = ["Applied \(source.lastPathComponent) to \(matched.count) of \(a.parts.count) part\(a.parts.count == 1 ? "" : "s")."]
        let fresh = a.parts.indices.filter { matched[$0] == nil }.map { "“\(originalParts[$0].name)”" }
        if !fresh.isEmpty { lines.append("New parts (default settings): \(fresh.joined(separator: ", ")).") }
        if !unmatched.isEmpty { lines.append("No marker found for: \(unmatched.map { "“\($0.markerName)”" }.joined(separator: ", ")).") }
        if !quiet || lines.count > 1 {
            if quiet { lines[0] = "Reloaded – your edits were kept for \(matched.count) of \(a.parts.count) part\(a.parts.count == 1 ? "" : "s")." }
            infoMessage = lines.joined(separator: "\n")
        }
    }

    // MARK: - Region editing

    /// Part boundaries can be dragged on the timeline only when unlocked.
    @Published var regionsUnlocked = false
    /// Regions as read from the markers (for reset / "edited" badges).
    private(set) var originalParts: [AudioPart] = []
    @Published var measuring: Set<Int> = []

    func isEdited(_ i: Int) -> Bool {
        guard originalParts.indices.contains(i), parts.indices.contains(i) else { return false }
        return originalParts[i].startFrame != parts[i].startFrame || originalParts[i].endFrame != parts[i].endFrame
            || originalParts[i].name != parts[i].name
    }

    private func rangeEdited(_ i: Int) -> Bool {
        originalParts.indices.contains(i) && parts.indices.contains(i)
            && (originalParts[i].startFrame != parts[i].startFrame || originalParts[i].endFrame != parts[i].endFrame)
    }

    /// Asks for a new name (used for the timeline label and the export file name).
    func promptRename(_ i: Int) {
        guard parts.indices.contains(i) else { return }
        let alert = NSAlert()
        alert.messageText = "Rename part \(i + 1)"
        alert.informativeText = "The name is used on the timeline and for the exported file name. The marker in the AIFF file is not changed."
        let field = NSTextField(string: parts[i].name)
        field.frame = NSRect(x: 0, y: 0, width: 320, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")
        if originalParts.indices.contains(i), originalParts[i].name != parts[i].name {
            alert.addButton(withTitle: "Use Marker Name")
        }
        alert.window.initialFirstResponder = field
        let r = alert.runModal()
        if r == .alertFirstButtonReturn {
            renamePart(i, field.stringValue)
        } else if r == .alertThirdButtonReturn {
            renamePart(i, originalParts[i].name)
        }
    }

    func renamePart(_ i: Int, _ name: String) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty, var a = analysis, a.parts.indices.contains(i) else { return }
        a.parts[i].name = n
        analysis = a
    }

    var hasEditedRegions: Bool { parts.indices.contains { isEdited($0) } }

    /// Allowed range for part i's boundaries: between its neighbours and the file ends.
    func limits(for i: Int) -> (lo: Int, hi: Int) {
        guard let a = analysis else { return (0, 0) }
        let lo = i > 0 ? a.parts[i - 1].endFrame : 0
        let hi = i + 1 < a.parts.count ? a.parts[i + 1].startFrame : a.frameCount
        return (lo, hi)
    }

    /// Moves a boundary of part i. `commit` re-measures the part.
    func moveBoundary(of i: Int, start: Bool, toFrame f: Int, commit: Bool) {
        guard var a = analysis, a.parts.indices.contains(i) else { return }
        let minLen = Int(0.1 * a.sampleRate)
        let (lo, hi) = limits(for: i)
        var p = a.parts[i]
        if start {
            p.startFrame = min(max(lo, f), p.endFrame - minLen)
        } else {
            p.endFrame = max(min(hi, f), p.startFrame + minLen)
        }
        if p != a.parts[i] {
            a.parts[i] = p
            analysis = a
        }
        if commit { remeasure(i) }
    }

    func resetRegions() {
        guard var a = analysis, originalParts.count == a.parts.count else { return }
        let edited = parts.indices.filter { rangeEdited($0) }
        a.parts = originalParts
        analysis = a
        edited.forEach(remeasure)
    }

    private func remeasure(_ i: Int) {
        guard let a = analysis, a.parts.indices.contains(i) else { return }
        let p = a.parts[i]
        let url = a.url
        measuring.insert(i)
        Task {
            let r = await Task.detached(priority: .userInitiated) {
                try? SourceAnalyzer.measure(url: url, startFrame: p.startFrame, endFrame: p.endFrame)
            }.value
            guard var cur = analysis, cur.url == url, cur.parts.indices.contains(i) else { return }
            // a newer edit is on its way – it will measure again
            guard cur.parts[i].startFrame == p.startFrame, cur.parts[i].endFrame == p.endFrame else { return }
            measuring.remove(i)
            if let r {
                cur.partResults[i] = r
                analysis = cur
            }
        }
    }

    /// Asks the timeline to zoom to `zoomPart`.
    @Published var zoomToken = 0
    var zoomPart: Int?

    /// Opens a part's details in the middle area and zooms the timeline to it.
    func showPart(_ i: Int) {
        guard parts.indices.contains(i) else { return }
        focused = i
        detailMode = .part
        zoomPart = i
        zoomToken += 1
    }

    func mode(for i: Int) -> CorrectionMode { partModes[i] ?? correctionMode }

    func setMode(_ m: CorrectionMode, for i: Int) { partModes[i] = m }

    var hasPartOverrides: Bool { parts.indices.contains { partModes[$0] != nil && partModes[$0] != correctionMode } }

    /// Traffic light for part i against the current correction target.
    func advice(_ i: Int) -> CorrectionAdvice? {
        guard let r = result(i) else { return nil }
        return CorrectionAdvisor.advise(r, profile: profile, target: correctionTarget, ceiling: correctionCeiling)
    }

    /// Sets each part to the suggested mode (green parts: no correction).
    func applyRecommendedModes() {
        for i in parts.indices {
            guard let a = advice(i) else { continue }
            partModes[i] = a.need == .notNeeded ? CorrectionMode.none : a.suggestedMode
        }
    }

    func fileName(for i: Int) -> String {
        let order = checkedIndices.firstIndex(of: i) ?? 0
        return naming.fileName(index: order, name: parts[i].name, ext: effectiveSettings.format.fileExtension)
    }

    var defaultOutputFolder: URL? {
        guard let a = analysis else { return nil }
        let base = a.url.deletingPathExtension().lastPathComponent
        return a.url.deletingLastPathComponent().appendingPathComponent("\(base) parts", isDirectory: true)
    }

    var resolvedOutputFolder: URL? { outputFolder ?? defaultOutputFolder }

    private func syncCorrectionTarget() {
        correctionTarget = profile.integrated
        correctionCeiling = profile.maxTruePeak
    }

    func resetCorrectionToProfile() { syncCorrectionTarget() }

    // MARK: - Opening

    func openPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.aiff, UTType(filenameExtension: "aif") ?? .aiff,
                                     UTType(filenameExtension: "aifc") ?? .aiff, .wav, .audio]
        panel.allowsMultipleSelection = false
        panel.message = "Choose an AIFF bounced from Logic Pro (markers are read from the file)."
        if panel.runModal() == .OK, let url = panel.url { open(url) }
    }

    /// Re-reads the current file from disk (e.g. after a new bounce) and keeps the edits:
    /// names, region edits, checks, per-part correction and export settings, matched by marker name.
    func reload() {
        guard let a = analysis, loadingURL == nil else { return }
        open(a.url, keeping: makeSession())
    }

    func open(_ url: URL) { open(url, keeping: nil) }

    private func open(_ url: URL, keeping session: SplitterSession?) {
        let previousPosition = session != nil ? player.position : 0
        loadTask?.cancel()
        cancelFlag.cancelled = true
        let flag = CancelFlag()
        cancelFlag = flag
        player.unload()
        loadingURL = url
        loadProgress = 0
        errorMessage = nil
        loadTask = Task {
            let progressBox = ProgressBox()
            let result: Result<SourceAnalysis, Error> = await Task.detached(priority: .userInitiated) {
                do {
                    let a = try SourceAnalyzer.analyze(url: url, progress: { p in
                        if progressBox.shouldReport(p) {
                            Task { @MainActor [weak self] in self?.loadProgress = p }
                        }
                    }, isCancelled: { flag.cancelled })
                    return .success(a)
                } catch {
                    return .failure(error)
                }
            }.value
            guard !flag.cancelled else { return }
            loadingURL = nil
            switch result {
            case .success(let a):
                if session == nil { settingsSource = nil }
                analysis = a
                originalParts = a.parts
                regionsUnlocked = false
                checked = Set(a.parts.indices)
                focused = a.parts.isEmpty ? nil : 0
                referencePart = nil
                outputFolder = nil
                exportStates = [:]
                exportResults = []
                partModes = [:]
                player.load(url: a.url)
                if a.markers.isEmpty {
                    errorMessage = "No markers found in this file – it is treated as one part."
                }
                if let session {
                    applySession(session, source: url, quiet: true)
                    player.seek(to: min(previousPosition, a.duration))
                } else {
                    offerSavedSettings(for: a.url)
                }
            case .failure(let e):
                errorMessage = "Could not open \(url.lastPathComponent): \(e.localizedDescription)"
            }
        }
    }

    func chooseOutputFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = resolvedOutputFolder?.deletingLastPathComponent()
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let url = panel.url { outputFolder = url }
    }

    // MARK: - Playback

    func playPart(_ i: Int, from: Double? = nil) {
        guard parts.indices.contains(i), let a = analysis else { return }
        let p = parts[i]
        let start = p.start(sampleRate), end = p.end(sampleRate)
        let t = from ?? start
        guard previewAsExported else {
            player.play(from: t, until: end)
            return
        }
        let settings = effectiveSettings
        let correction = plan(for: i)?.correction ?? .none
        let url = a.url, sr = sampleRate
        player.playPreview(start: start, end: end, from: t) { offset in
            try ProcessedPart(url: url, startFrame: p.startFrame, endFrame: p.endFrame,
                              beginAt: Int(offset * sr), settings: settings, correction: correction)
        }
    }

    func togglePlay() {
        if player.isPlaying {
            player.pause()
            return
        }
        var t = player.position
        if t >= player.duration - 0.05 { t = 0 }
        if t == 0, let f = focused, parts.indices.contains(f) {
            playPart(f)
        } else if previewAsExported, let i = partIndex(at: t) {
            playPart(i, from: t)
        } else {
            player.toggle()
        }
    }

    /// Click on the timeline: move the playhead; while playing, keep playing from there
    /// (through the export preview when the click lands in a part).
    func seek(to t: Double) {
        if player.isPlaying, previewAsExported, let i = partIndex(at: t) {
            playPart(i, from: t)
        } else {
            player.seek(to: t)
        }
    }

    func partIndex(at time: Double) -> Int? {
        parts.firstIndex { time >= $0.start(sampleRate) && time < $0.end(sampleRate) }
    }

    // MARK: - Export

    func startExport() {
        guard let a = analysis, let folder = resolvedOutputFolder, !isExporting else { return }
        let indices = checkedIndices
        guard !indices.isEmpty else { return }
        let s = effectiveSettings
        if s.format == .mp3, PartExporter.mp3EncoderName == nil {
            errorMessage = ExportError.noMP3Encoder.localizedDescription
            return
        }
        let planMap = plans
        var jobs: [(Int, PartExportJob)] = []
        var used = Set<String>()
        for i in indices {
            let p = a.parts[i]
            var name = fileName(for: i)
            var dst = folder.appendingPathComponent(name)
            // avoid collisions among this batch and (unless overwriting) with existing files
            var k = 2
            let stem = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
            while used.contains(name.lowercased()) || (!overwrite && FileManager.default.fileExists(atPath: dst.path)) {
                name = "\(stem) (\(k)).\(ext)"
                dst = folder.appendingPathComponent(name)
                k += 1
            }
            used.insert(name.lowercased())
            jobs.append((i, PartExportJob(source: a.url, startFrame: p.startFrame, endFrame: p.endFrame,
                                          destination: dst, title: p.name, settings: s,
                                          correction: planMap[i]?.correction ?? .none)))
        }
        isExporting = true
        exportResults = []
        let durations = jobs.map { Double($0.1.endFrame - $0.1.startFrame) / a.sampleRate }
        let totalDuration = max(durations.reduce(0, +), 0.001)
        exportProgress = ExportProgress(start: Date(), partPosition: 0, partCount: jobs.count, partName: "", stage: "Starting", fraction: 0)
        let plannedTags = Dictionary(uniqueKeysWithValues: indices.map { ($0, processingTags(for: $0, includeCorrection: false)) })
        exportStates = Dictionary(uniqueKeysWithValues: indices.map { ($0, .waiting) })
        let flag = CancelFlag()
        exportCancel = flag
        exportTask = Task {
            var rows: [ExportResultRow] = []
            var doneDuration = 0.0
            for (k, (i, job)) in jobs.enumerated() {
                if flag.cancelled { break }
                exportStates[i] = .running(0)
                exportProgress.partPosition = k + 1
                exportProgress.partName = job.title
                exportProgress.stage = "Preparing"
                let partStart = Date()
                let done = doneDuration, dur = durations[k]
                let progressBox = ProgressBox()
                let r: Result<PartExportOutcome, Error> = await Task.detached(priority: .userInitiated) {
                    do {
                        return .success(try PartExporter.run(job, progress: { p in
                            if progressBox.shouldReport(p) {
                                Task { @MainActor [weak self] in
                                    guard let self else { return }
                                    if case .running = self.exportStates[i] { self.exportStates[i] = .running(p) }
                                    let f = (done + dur * p) / totalDuration
                                    if f > self.exportProgress.fraction { self.exportProgress.fraction = min(1, f) }
                                }
                            }
                        }, isCancelled: { flag.cancelled }, stage: { text in
                            Task { @MainActor [weak self] in self?.exportProgress.stage = text }
                        }))
                    } catch { return .failure(error) }
                }.value
                switch r {
                case .success(let o):
                    exportStates[i] = .done(o.destination.lastPathComponent)
                    var tags = plannedTags[i] ?? []
                    if abs(o.finalGainDB) > 0.05 { tags.append("gain \(Fmt.db(o.finalGainDB, signed: true))") }
                    if o.limiterMaxReductionDB > 0.05 { tags.append("limiter −\(Fmt.num(o.limiterMaxReductionDB)) dB") }
                    if o.passes > 1 { tags.append("\(o.passes) passes") }
                    if job.settings.format != .wav { tags.append("encoder \(o.encoder)") }
                    rows.append(ExportResultRow(id: i, fileName: o.destination.lastPathComponent, url: o.destination,
                                                integrated: o.measured?.integrated, truePeak: o.measured?.truePeak,
                                                gainDB: o.finalGainDB, limiterDB: o.limiterMaxReductionDB, error: nil,
                                                processing: tags, seconds: Date().timeIntervalSince(partStart)))
                case .failure(let e):
                    exportStates[i] = .failed(e.localizedDescription)
                    rows.append(ExportResultRow(id: i, fileName: job.destination.lastPathComponent, url: nil,
                                                integrated: nil, truePeak: nil, gainDB: 0, limiterDB: 0,
                                                error: e.localizedDescription))
                }
                doneDuration += dur
                exportProgress.fraction = max(exportProgress.fraction, doneDuration / totalDuration)
            }
            exportTotalSeconds = Date().timeIntervalSince(exportProgress.start)
            exportResults = rows
            isExporting = false
            showExportResults = true
        }
    }

    private var exportCancel = CancelFlag()
    @Published var exportTotalSeconds: Double = 0

    /// What the export will do to part i (shown before and after the export).
    func processingTags(for i: Int, includeCorrection: Bool = true) -> [String] {
        guard let a = analysis, parts.indices.contains(i) else { return [] }
        let s = effectiveSettings
        var t: [String] = []
        if originalParts.indices.contains(i) {
            let o = originalParts[i], p = parts[i]
            if o.startFrame != p.startFrame || o.endFrame != p.endFrame { t.append("edited region") }
            if o.name != p.name { t.append("renamed") }
        }
        if s.fadeInMs > 0 || s.fadeOutMs > 0 {
            t.append("fade \(Int(s.fadeInMs)) / \(Int(s.fadeOutMs)) ms")
        }
        if includeCorrection, let plan = plan(for: i), let fix = plan.plan, mode(for: i) != .none {
            t.append("gain \(Fmt.db(fix.gainDB, signed: true))")
            if plan.correction.limiterCeilingDB != nil && fix.overCeilingDB > 0.05 { t.append("limiter ≈\(Fmt.num(fix.overCeilingDB)) dB") }
        }
        let outRate = outputSampleRate
        if abs(outRate - a.sampleRate) > 0.5 {
            t.append("resample \(PartsSidebar.khz(a.sampleRate)) → \(PartsSidebar.khz(outRate))")
        }
        switch s.format {
        case .mp3:
            t.append(s.mp3VBR ? "MP3 VBR V\(s.mp3VBRQuality)" : "MP3 \(s.mp3Kbps) kbps")
        case .flac, .wav:
            let srcBits = a.isFloat ? 32 : a.bitDepth
            if s.bitDepth != srcBits {
                t.append("\(srcBits == 32 && a.isFloat ? "32f" : "\(srcBits)")→\(s.bitDepth == 32 ? "32f" : "\(s.bitDepth)")-bit\(s.bitDepth == 16 && s.dither ? " + dither" : "")")
            }
            if s.format == .flac { t.append("FLAC") }
        }
        return t
    }

    func cancelExport() { exportCancel.cancelled = true }

    func revealOutput() {
        if let first = exportResults.compactMap(\.url).first {
            NSWorkspace.shared.activateFileViewerSelecting(exportResults.compactMap(\.url).isEmpty ? [first] : exportResults.compactMap(\.url))
        } else if let f = resolvedOutputFolder {
            NSWorkspace.shared.open(f)
        }
    }

    // MARK: - Defaults

    private func loadDefaults() {
        let d = UserDefaults.standard
        var s = ExportSettings()
        if let f = d.string(forKey: "format").flatMap(OutputFormat.init) { s.format = f }
        if d.object(forKey: "fadeInMs") != nil { s.fadeInMs = d.double(forKey: "fadeInMs") }
        if d.object(forKey: "fadeOutMs") != nil { s.fadeOutMs = d.double(forKey: "fadeOutMs") }
        if let c = d.string(forKey: "fadeCurve").flatMap(FadeCurve.init) { s.fadeCurve = c }
        if d.object(forKey: "mp3Kbps") != nil { s.mp3Kbps = d.integer(forKey: "mp3Kbps") }
        s.mp3VBR = d.bool(forKey: "mp3VBR")
        if d.object(forKey: "mp3VBRQuality") != nil { s.mp3VBRQuality = d.integer(forKey: "mp3VBRQuality") }
        settings = s
        var n = NamingScheme()
        n.numbered = d.bool(forKey: "numbered")
        if let v = d.string(forKey: "startNumber") { n.startNumber = v }
        if let v = d.string(forKey: "separator") { n.separator = v }
        if let v = d.string(forKey: "suffix") { n.suffix = v }
        naming = n
    }

    private func saveDefaults() {
        let d = UserDefaults.standard
        d.set(settings.format.rawValue, forKey: "format")
        d.set(settings.fadeInMs, forKey: "fadeInMs")
        d.set(settings.fadeOutMs, forKey: "fadeOutMs")
        d.set(settings.fadeCurve.rawValue, forKey: "fadeCurve")
        d.set(settings.mp3Kbps, forKey: "mp3Kbps")
        d.set(settings.mp3VBR, forKey: "mp3VBR")
        d.set(settings.mp3VBRQuality, forKey: "mp3VBRQuality")
        d.set(naming.numbered, forKey: "numbered")
        d.set(naming.startNumber, forKey: "startNumber")
        d.set(naming.separator, forKey: "separator")
        d.set(naming.suffix, forKey: "suffix")
    }
}

final class CancelFlag: @unchecked Sendable {
    var cancelled = false
}

/// Throttles progress callbacks from background work.
final class ProgressBox: @unchecked Sendable {
    private var last = -1.0
    func shouldReport(_ p: Double) -> Bool {
        if p - last >= 0.01 || p >= 1 { last = p; return true }
        return false
    }
}

enum Palette {
    static let tracks: [Color] = [
        Color(hex: "#0A84FF"), Color(hex: "#FF9F0A"), Color(hex: "#30D158"), Color(hex: "#FF375F"),
        Color(hex: "#BF5AF2"), Color(hex: "#64D2FF"), Color(hex: "#FFD60A"), Color(hex: "#AC8E68"),
        Color(hex: "#5E5CE6"), Color(hex: "#FF6961"),
    ]
    static func track(_ i: Int) -> Color { tracks[((i % tracks.count) + tracks.count) % tracks.count] }

    static func severity(_ s: Severity) -> Color {
        switch s {
        case .ok: return .green
        case .info: return .blue
        case .warning: return .orange
        case .critical: return .red
        }
    }

    static func severityIcon(_ s: Severity) -> String {
        switch s {
        case .ok: return "checkmark.circle.fill"
        case .info: return "info.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .critical: return "xmark.octagon.fill"
        }
    }
}

extension Color {
    init(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") { s.removeFirst() }
        var value: UInt64 = 0
        Scanner(string: s).scanHexInt64(&value)
        let r = Double((value >> 16) & 0xFF) / 255
        let g = Double((value >> 8) & 0xFF) / 255
        let b = Double(value & 0xFF) / 255
        self.init(.sRGB, red: r, green: g, blue: b, opacity: 1)
    }
}

extension CorrectionNeed {
    var color: Color {
        switch self {
        case .notNeeded: return .green
        case .optional: return .orange
        case .recommended: return .red
        }
    }
    var label: String {
        switch self {
        case .notNeeded: return "Correction not needed"
        case .optional: return "Correction optional"
        case .recommended: return "Correction recommended"
        }
    }
}

/// Traffic-light dot with the reason as tooltip.
struct NeedDot: View {
    let advice: CorrectionAdvice?
    var size: CGFloat = 9
    var body: some View {
        Circle().fill(advice?.need.color ?? .gray.opacity(0.4))
            .frame(width: size, height: size)
            .help(advice.map { "\($0.need.label): \($0.reason)" } ?? "")
    }
}

extension TargetProfile {
    var color: Color { Color(hex: colorHex) }
}
