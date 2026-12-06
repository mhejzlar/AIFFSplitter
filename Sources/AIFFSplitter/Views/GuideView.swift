import SwiftUI
import SplitterCore

/// "How it works" – shown when no file is open and from Help ▸ How AIFF Splitter Works (⌘?).
/// Meant to bring back the whole workflow after a long break.
struct GuideView: View {
    var compact = false

    private struct Step: Identifiable {
        let id: Int
        let icon: String
        let title: String
        let text: String
    }

    private static let steps: [Step] = [
        Step(id: 1, icon: "flag", title: "Markers in Logic Pro",
             text: "Put a marker at the start of every part and name it – the name becomes the file name. Logic writes the markers into the bounced AIFF; the app reads them from there (the AIFF MARK chunk). Logic’s “Timestamp” marker is ignored."),
        Step(id: 2, icon: "flag.slash", title: "“end” marker closes a part",
             text: "A part runs from its marker to the next marker. To leave out a gap (applause, talking), add a marker named “end” where the part should stop – it never starts a part. The last part runs to the end of the file. No markers at all = the whole file is one part."),
        Step(id: 3, icon: "square.and.arrow.down", title: "Bounce and open",
             text: "Bounce the project as AIFF and open it here (⌘O or drag & drop). The app measures every part (EBU R128) and shows the waveform, loudness and parts. The sidebar’s “Data sources” says how many markers were read and whether a settings file was applied."),
        Step(id: 4, icon: "slider.horizontal.3", title: "Check and adjust",
             text: "Click a part for its details. The traffic light shows if loudness correction is recommended (red), optional (orange) or not needed (green) for the chosen purpose and content. Unlock the lock icon on the timeline to drag part boundaries; double-click a part’s name to rename it. Space plays, “Preview fades” plays with the export fades and correction."),
        Step(id: 5, icon: "doc.badge.gearshape", title: "Save settings next to the AIFF",
             text: "⌘S writes “<name>.aiffsplitter.json” next to the AIFF: part names, region edits, checks, per-part correction and all export settings. Your audio is never changed."),
        Step(id: 6, icon: "arrow.clockwise", title: "After a new bounce",
             text: "Reload (⌘R) keeps your edits in the open session. When you open the AIFF later, the app offers to apply the saved settings file. Parts are matched by marker name, so moved markers and changed lengths are fine; new or missing markers are reported."),
        Step(id: 7, icon: "square.and.arrow.up", title: "Export",
             text: "Choose format (WAV / FLAC / MP3), bit depth, sample rate, fades (500 / 1500 ms by default) and file names in the panel on the right, then Export (⌘E). Files go to “<name> parts” next to the AIFF unless you choose another folder."),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 10 : 14) {
            ForEach(Self.steps) { s in
                HStack(alignment: .top, spacing: 12) {
                    ZStack {
                        Circle().fill(Color.accentColor.opacity(0.15)).frame(width: 30, height: 30)
                        Image(systemName: s.icon).foregroundStyle(.tint)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(s.id). \(s.title)").font(.headline)
                        Text(s.text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }
}

/// Sheet version with a title and a close button.
struct GuideSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("How AIFF Splitter works").font(.title2.weight(.semibold))
            ScrollView { GuideView(compact: true).padding(.trailing, 8) }
            HStack {
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 640, height: 640)
    }
}
