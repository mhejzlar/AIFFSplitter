// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "AIFFSplitter",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "AIFFSplitter", targets: ["AIFFSplitter"]),
        .executable(name: "splitter", targets: ["splitter"]),
    ],
    targets: [
        // Loudness measurement core, copied from LUFSMeter (ITU-R BS.1770-4 / EBU R128 / Tech 3342).
        .target(name: "LoudnessKit"),
        // AIFF markers, parts, single-pass analysis, export (fades, resample, loudness correction).
        .target(name: "SplitterCore", dependencies: ["LoudnessKit"]),
        // The SwiftUI app.
        .executableTarget(name: "AIFFSplitter", dependencies: ["LoudnessKit", "SplitterCore"]),
        // Command-line tool + self-test.
        .executableTarget(name: "splitter", dependencies: ["LoudnessKit", "SplitterCore"]),
    ]
)
