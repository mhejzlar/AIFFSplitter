import SwiftUI
import AppKit
import SplitterCore

/// Developer aid: `AIFFSplitter --snapshot FILE.aif OUT_DIR` renders the timeline and the
/// comparison views to PNGs without showing a window, then quits.
@MainActor
enum Snapshot {
    static func runIfRequested() -> Bool {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--snapshot"), i + 2 < args.count else { return false }
        let url = URL(fileURLWithPath: args[i + 1])
        let out = URL(fileURLWithPath: args[i + 2], isDirectory: true)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        guard let a = try? SourceAnalyzer.analyze(url: url) else { print("analysis failed"); exit(1) }
        let model = AppModel()
        model.analysis = a
        model.checked = Set(a.parts.indices)
        model.focused = 0
        model.correctionMode = .limiter

        func save<V: View>(_ view: V, _ name: String, _ size: CGSize) {
            let r = ImageRenderer(content: view.frame(width: size.width, height: size.height)
                .background(Color(nsColor: .windowBackgroundColor))
                .environmentObject(model).environmentObject(model.player))
            r.scale = 2
            if let img = r.nsImage, let tiff = img.tiffRepresentation,
               let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: out.appendingPathComponent(name))
                print("wrote \(name)")
            }
        }
        let layout = TimelineLayout(showWave: true, showLoud: true)
        save(TimelineCanvas(analysis: a, start: 0, length: a.duration, layout: layout, checked: [0, 2],
                            focused: 1, showMomentary: true, profile: model.profile), "timeline.png",
             CGSize(width: 1100, height: layout.height))
        save(TimelineCanvas(analysis: a, start: 40, length: 15, layout: layout, checked: [0, 1, 2],
                            focused: 1, showMomentary: false, profile: model.profile), "timeline-zoom.png",
             CGSize(width: 1100, height: layout.height))
        save(PartDetailView(), "part.png", CGSize(width: 1000, height: 900))
        save(CompareView(), "compare.png", CGSize(width: 1100, height: 900))
        save(SpectrumView(), "spectrum.png", CGSize(width: 1000, height: 600))
        save(GuideView().padding(20), "guide.png", CGSize(width: 680, height: 820))
        save(DataSourcesInfo(analysis: a).padding(12), "datasources.png", CGSize(width: 300, height: 260))
        return true
    }
}
