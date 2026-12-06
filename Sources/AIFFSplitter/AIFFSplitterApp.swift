import SwiftUI
import AppKit

@main
struct AIFFSplitterApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        Window("AIFF Splitter", id: "main") {
            ContentView()
                .environmentObject(model)
                .environmentObject(model.player)
                .frame(minWidth: 1100, minHeight: 720)
                .onAppear { appDelegate.model = model }
        }
        .commands { AppCommands(model: model) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?
    private var pending: URL?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if MainActor.assumeIsolated({ Snapshot.runIfRequested() }) { exit(0) }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        if let url = pending {
            pending = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                MainActor.assumeIsolated { self?.model?.open(url) }
            }
        }
    }

    /// Files dropped on the Dock icon / "Open With".
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first else { return }
        if let model {
            MainActor.assumeIsolated { model.open(url) }
        } else {
            pending = url
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

struct AppCommands: Commands {
    @ObservedObject var model: AppModel

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Open AIFF…") { model.openPanel() }
                .keyboardShortcut("o")
            Button("Reload File") { model.reload() }
                .keyboardShortcut("r")
                .disabled(model.analysis == nil)
            Divider()
            Button("Save Settings Next to AIFF") { model.saveSettings(choose: false) }
                .keyboardShortcut("s")
                .disabled(model.analysis == nil)
            Button("Save Settings As…") { model.saveSettings(choose: true) }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(model.analysis == nil)
            Button("Apply Settings File…") { model.loadSettingsPanel() }
                .keyboardShortcut("l", modifiers: [.command, .shift])
                .disabled(model.analysis == nil)
        }
        CommandGroup(after: .importExport) {
            Button("Export Checked Parts") { model.startExport() }
                .keyboardShortcut("e")
                .disabled(model.analysis == nil || model.checked.isEmpty || model.isExporting)
        }
        CommandGroup(replacing: .help) {
            Button("How AIFF Splitter Works") { model.showGuide = true }
                .keyboardShortcut("?", modifiers: .command)
        }
        CommandMenu("Parts") {
            Button("Play / Pause (Space)") { model.togglePlay() }
                .disabled(model.analysis == nil)
            Button("Play Focused Part") { if let f = model.focused { model.playPart(f) } }
                .keyboardShortcut("p")
                .disabled(model.focused == nil)
            Divider()
            Button("Check All") { model.checked = Set(model.parts.indices) }
                .keyboardShortcut("a", modifiers: [.command, .shift])
            Button("Uncheck All") { model.checked = [] }
            Divider()
            Button("Part") { model.detailMode = .part }.keyboardShortcut("1")
            Button("Compare Parts") { model.detailMode = .compare }.keyboardShortcut("2")
            Button("Spectrum") { model.detailMode = .spectrum }.keyboardShortcut("3")
        }
    }
}
