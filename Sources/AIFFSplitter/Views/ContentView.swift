import SwiftUI
import AppKit
import UniformTypeIdentifiers
import LoudnessKit
import SplitterCore

struct ContentView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var player: PlayerEngine
    @StateObject private var ui = ContentUIState()

    var body: some View {
        NavigationSplitView {
            PartsSidebar()
                .navigationSplitViewColumnWidth(min: 250, ideal: 300, max: 420)
        } detail: {
            detail
                .inspector(isPresented: $ui.showInspector) {
                    ExportPanel()
                        .inspectorColumnWidth(min: 300, ideal: 340, max: 460)
                }
        }
        .toolbar { toolbar }
        .onDrop(of: [.fileURL], isTargeted: $ui.dropTargeted) { providers in
            guard let p = providers.first else { return false }
            _ = p.loadObject(ofClass: URL.self) { url, _ in
                if let url { Task { @MainActor in model.open(url) } }
            }
            return true
        }
        .overlay {
            if ui.dropTargeted {
                RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor, lineWidth: 3).padding(6)
                    .allowsHitTesting(false)
            }
        }
        .alert("AIFF Splitter", isPresented: Binding(get: { model.errorMessage != nil },
                                                    set: { if !$0 { model.errorMessage = nil } })) {
            Button("OK") { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
        .alert("Settings", isPresented: Binding(get: { model.infoMessage != nil },
                                                set: { if !$0 { model.infoMessage = nil } })) {
            Button("OK") { model.infoMessage = nil }
        } message: {
            Text(model.infoMessage ?? "")
        }
        .sheet(isPresented: $model.showExportResults) { ExportResultsSheet() }
        .sheet(isPresented: $model.showGuide) { GuideSheet() }
        .onAppear(perform: installKeys)
        .navigationTitle(model.analysis?.url.lastPathComponent ?? "AIFF Splitter")
    }

    @ViewBuilder
    private var detail: some View {
        if let url = model.loadingURL {
            VStack(spacing: 12) {
                ProgressView(value: model.loadProgress).frame(width: 320)
                Text("Analysing \(url.lastPathComponent)…").foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.analysis != nil {
            VStack(spacing: 0) {
                TimelineView()
                    .padding(.horizontal, 14)
                    .padding(.top, 10)
                    .padding(.bottom, 8)
                Divider()
                Picker("", selection: $model.detailMode) {
                    ForEach(DetailMode.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 380)
                .padding(.vertical, 8)
                Group {
                    switch model.detailMode {
                    case .part: PartDetailView()
                    case .compare: CompareView()
                    case .spectrum: SpectrumView()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
            }
        } else {
            ScrollView {
                VStack(spacing: 22) {
                    VStack(spacing: 10) {
                        Image(systemName: "scissors").font(.system(size: 40)).foregroundStyle(.secondary)
                        Text("Drop an AIFF bounced from Logic Pro here").font(.title3)
                        Button("Open AIFF…") { model.openPanel() }.keyboardShortcut("o")
                    }
                    GroupBox {
                        GuideView().padding(8)
                    } label: {
                        Label("How it works", systemImage: "questionmark.circle")
                    }
                    .frame(maxWidth: 640)
                }
                .padding(30)
                .frame(maxWidth: .infinity)
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button { model.openPanel() } label: { Label("Open", systemImage: "folder") }
                .help("Open an AIFF (⌘O)")
            Button { model.reload() } label: { Label("Reload", systemImage: "arrow.clockwise") }
                .help("Reload the AIFF from disk, e.g. after a new bounce from Logic (⌘R). Names, region edits and settings are kept.")
                .disabled(model.analysis == nil || model.loadingURL != nil)
        }
        ToolbarItemGroup(placement: .principal) {
            Button { model.togglePlay() } label: {
                Label(player.isPlaying ? "Pause" : "Play", systemImage: player.isPlaying ? "pause.fill" : "play.fill")
            }
            .help("Play / pause (Space)")
            .disabled(model.analysis == nil)
            Button {
                let f = model.focused.flatMap { model.parts.indices.contains($0) ? model.parts[$0].start(model.sampleRate) : nil }
                player.stop(at: f ?? 0)
            } label: { Label("Stop", systemImage: "stop.fill") }
            .help("Stop and return to the start of the focused part")
            .disabled(model.analysis == nil || (!player.isPlaying && player.position == 0))
            Text(Fmt.time(player.position)).monospacedDigit().foregroundStyle(.secondary).frame(width: 56)
            Toggle(isOn: $model.previewAsExported) {
                Label("Preview fades", systemImage: "waveform.path.ecg.rectangle")
            }
            .toggleStyle(.button)
            .help("Play parts as they will be exported: with the fade in / fade out and the loudness correction from the export panel")
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Picker("Content", selection: $model.contentKind) {
                ForEach(ContentKind.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .help("Content type: chooses suitable targets and advice")
            Picker("Purpose", selection: $model.profileID) {
                ForEach(model.availableProfiles) { p in
                    Text("\(p.name)  (\(Fmt.num(p.integrated)) LUFS)").tag(p.id)
                }
            }
            .frame(width: 260)
            .help("Output purpose – target loudness and true-peak ceiling (\(model.profilesSource))")
            Button { ui.showInspector.toggle() } label: { Label("Export", systemImage: "square.and.arrow.up") }
                .help("Show / hide the export settings")
        }
    }

    private func installKeys() {
        guard ui.keyMonitor == nil else { return }
        ui.keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // Space = play/pause unless a text field is being edited
            if event.keyCode == 49, event.modifierFlags.intersection([.command, .option, .control]).isEmpty,
               !(NSApp.keyWindow?.firstResponder is NSText) {
                var handled = false
                MainActor.assumeIsolated {
                    if model.analysis != nil { model.togglePlay(); handled = true }
                }
                return handled ? nil : event
            }
            return event
        }
    }
}

@MainActor
final class ContentUIState: ObservableObject {
    @Published var showInspector = true
    @Published var dropTargeted = false
    var keyMonitor: Any?
}

// MARK: - Sidebar

struct PartsSidebar: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            if let a = model.analysis {
                List(selection: Binding(get: { model.focused }, set: { v in
                    model.focused = v
                    if v != nil { model.detailMode = .part }
                })) {
                    Section {
                        ForEach(a.parts.indices, id: \.self) { i in
                            PartRow(index: i).tag(i)
                                .contextMenu {
                                    Button("Play Part") { model.playPart(i) }
                                    Button("Rename…") { model.promptRename(i) }
                                    Button(model.checked.contains(i) ? "Don't Export" : "Export") { toggle(i) }
                                    Button("Use as Spectrum Reference") { model.referencePart = i }
                                }
                        }
                    } header: {
                        HStack {
                            Text("\(a.parts.count) part\(a.parts.count == 1 ? "" : "s") · \(model.checked.count) checked")
                            Spacer()
                            Button(model.checked.count == a.parts.count ? "None" : "All") {
                                model.checked = model.checked.count == a.parts.count ? [] : Set(a.parts.indices)
                            }
                            .buttonStyle(.link)
                            .font(.caption)
                        }
                    }
                    Section("File") {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(a.url.lastPathComponent).font(.callout.weight(.medium)).lineLimit(2)
                            Text("\(a.formatName) · \(a.isFloat ? "32-bit float" : "\(a.bitDepth)-bit") · \(Self.khz(a.sampleRate)) · \(a.channels == 1 ? "mono" : a.channels == 2 ? "stereo" : "\(a.channels) ch") · \(Fmt.time(a.duration))")
                                .font(.caption).foregroundStyle(.secondary)
                            Text("Whole file: \(Fmt.lufs(a.whole.integrated)) · TP \(Fmt.dbtp(a.whole.truePeak))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Section("Data sources") {
                        DataSourcesInfo(analysis: a)
                    }
                }
                .listStyle(.sidebar)
            } else {
                Text("No file").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func toggle(_ i: Int) {
        if model.checked.contains(i) { model.checked.remove(i) } else { model.checked.insert(i) }
    }

    static func khz(_ sr: Double) -> String {
        let k = sr / 1000
        return k == k.rounded() ? "\(Int(k)) kHz" : String(format: "%.1f kHz", k)
    }
}

/// Says where the parts and settings come from, and how markers become parts.
struct DataSourcesInfo: View {
    @EnvironmentObject private var model: AppModel
    let analysis: SourceAnalysis

    var body: some View {
        let a = analysis
        let ends = a.markers.filter(\.isEnd).count
        let starts = a.markers.count - ends
        VStack(alignment: .leading, spacing: 5) {
            Label {
                Text(a.markers.isEmpty
                     ? "No markers in the \(a.formatName) file: the whole file is one part."
                     : "Parts from \(starts) marker\(starts == 1 ? "" : "s") in the \(a.formatName) file (MARK chunk)\(ends > 0 ? ", \(ends) “end” marker\(ends == 1 ? "" : "s")" : "").")
            } icon: { Image(systemName: "flag") }
            Label {
                if let u = model.settingsSource {
                    Text("Names, edits and export settings from \(u.lastPathComponent).")
                        .help(u.path)
                } else {
                    Text("No settings file applied. ⌘S saves one next to the AIFF (\(a.url.deletingPathExtension().lastPathComponent).\(SplitterSession.fileExtension)).")
                }
            } icon: { Image(systemName: "doc.badge.gearshape") }
            Button("How it works (⌘?)") { model.showGuide = true }.buttonStyle(.link)
            DisclosureGroup("How markers become parts") {
                Text("""
                • A named marker starts a part. The part runs to the next marker.
                • A marker named “end” only closes the part before it, so a gap (applause, talking) can be left out. It never starts a part.
                • Without an “end” marker the part runs to the next named marker; the last part runs to the end of the file.
                • Logic’s “Timestamp” marker is ignored.
                • Logic writes its markers into the bounced AIFF; the app reads them from there, nothing else is needed.
                • Saved settings are matched to parts by marker name, so they survive moved markers after a new bounce.
                """)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 2)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}

struct PartRow: View {
    @EnvironmentObject private var model: AppModel
    let index: Int

    var body: some View {
        let p = model.parts[index]
        let r = model.result(index)
        let sr = model.sampleRate
        HStack(spacing: 8) {
            Toggle("", isOn: Binding(get: { model.checked.contains(index) },
                                     set: { on in if on { model.checked.insert(index) } else { model.checked.remove(index) } }))
                .toggleStyle(.checkbox)
                .labelsHidden()
            RoundedRectangle(cornerRadius: 2).fill(Palette.track(index)).frame(width: 4, height: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(index + 1). \(p.name)").lineLimit(1)
                Text("\(Fmt.time(p.start(sr))) – \(Fmt.time(p.end(sr)))  ·  \(Fmt.time(p.duration(sr)))\(model.isEdited(index) ? "  ·  edited" : p.endedByEndMarker ? "  ·  end" : "")")
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 2) {
                Text(Fmt.num(r?.integrated)).monospacedDigit().font(.callout.weight(.semibold))
                    .foregroundStyle(StatusRules.integrated(r?.integrated, model.profile).color == .secondary ? Color.primary : StatusRules.integrated(r?.integrated, model.profile).color)
                Text("TP \(Fmt.num(r?.truePeak))").font(.caption2).foregroundStyle(.secondary).monospacedDigit()
            }
            NeedDot(advice: model.advice(index))
            stateIcon
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var stateIcon: some View {
        switch model.exportStates[index] ?? .idle {
        case .idle: EmptyView()
        case .waiting: Image(systemName: "clock").foregroundStyle(.secondary)
        case .running(let p): ProgressView(value: p).progressViewStyle(.circular).controlSize(.small)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed(let e): Image(systemName: "xmark.octagon.fill").foregroundStyle(.red).help(e)
        }
    }
}
