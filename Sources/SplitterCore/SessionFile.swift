import Foundation

/// Settings for one source file, saved next to it as JSON so they can be re-applied after the
/// AIFF is edited in Logic Pro and bounced again. Parts are matched by marker name (and the
/// occurrence number for repeated names), so they survive moved markers and changed lengths.
/// Region edits are stored as offsets from the marker positions.
public struct SplitterSession: Codable, Sendable {
    public static let fileExtension = "aiffsplitter.json"

    public struct Entry: Codable, Sendable, Equatable {
        /// Name of the marker that starts the part (as read from the AIFF)
        public var markerName: String
        /// 0 for the first part with this marker name, 1 for the second…
        public var occurrence: Int
        /// Display / export name (may differ from the marker name after renaming)
        public var name: String
        /// Region edits relative to the marker-defined region, seconds
        public var startOffset: Double
        public var endOffset: Double
        public var checked: Bool
        /// Own loudness correction mode; nil = follows the setting for all parts
        public var correctionMode: CorrectionMode?

        public init(markerName: String, occurrence: Int, name: String, startOffset: Double, endOffset: Double,
                    checked: Bool, correctionMode: CorrectionMode?) {
            self.markerName = markerName
            self.occurrence = occurrence
            self.name = name
            self.startOffset = startOffset
            self.endOffset = endOffset
            self.checked = checked
            self.correctionMode = correctionMode
        }
    }

    public var version: Int = 1
    public var app: String = "AIFF Splitter"
    public var sourceFileName: String
    public var savedAt: Date
    public var parts: [Entry]

    public var export: ExportSettings
    public var keepSourceBits: Bool
    public var naming: NamingScheme
    public var overwrite: Bool
    public var outputFolder: String?

    public var correctionMode: CorrectionMode
    public var correctionTarget: Double
    public var correctionCeiling: Double
    public var commonGain: Bool
    public var contentKind: String
    public var profileID: UUID
    public var previewAsExported: Bool

    public init(sourceFileName: String, parts: [Entry], export: ExportSettings, keepSourceBits: Bool,
                naming: NamingScheme, overwrite: Bool, outputFolder: String?, correctionMode: CorrectionMode,
                correctionTarget: Double, correctionCeiling: Double, commonGain: Bool, contentKind: String,
                profileID: UUID, previewAsExported: Bool) {
        self.sourceFileName = sourceFileName
        self.savedAt = Date()
        self.parts = parts
        self.export = export
        self.keepSourceBits = keepSourceBits
        self.naming = naming
        self.overwrite = overwrite
        self.outputFolder = outputFolder
        self.correctionMode = correctionMode
        self.correctionTarget = correctionTarget
        self.correctionCeiling = correctionCeiling
        self.commonGain = commonGain
        self.contentKind = contentKind
        self.profileID = profileID
        self.previewAsExported = previewAsExported
    }

    /// Default location: next to the audio file, "<name>.aiffsplitter.json".
    public static func defaultURL(for audio: URL) -> URL {
        audio.deletingPathExtension().appendingPathExtension(fileExtension)
    }

    /// (marker name, occurrence) for each part, in order.
    public static func keys(markerNames: [String]) -> [(String, Int)] {
        var seen: [String: Int] = [:]
        return markerNames.map { n in
            let k = n.lowercased()
            let o = seen[k, default: 0]
            seen[k] = o + 1
            return (n, o)
        }
    }

    /// Matches saved entries to the parts of a (re-bounced) file.
    /// Returns entry per part index, plus the entries that found no part.
    public func match(markerNames: [String]) -> (matched: [Int: Entry], unmatched: [Entry]) {
        var matched: [Int: Entry] = [:]
        var used = Set<Int>()
        for (i, key) in Self.keys(markerNames: markerNames).enumerated() {
            if let k = parts.indices.first(where: {
                !used.contains($0) && parts[$0].markerName.lowercased() == key.0.lowercased() && parts[$0].occurrence == key.1
            }) {
                matched[i] = parts[k]
                used.insert(k)
            }
        }
        let unmatched = parts.indices.filter { !used.contains($0) }.map { parts[$0] }
        return (matched, unmatched)
    }

    public func write(to url: URL) throws {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        try e.encode(self).write(to: url, options: .atomic)
    }

    public static func read(from url: URL) throws -> SplitterSession {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return try d.decode(SplitterSession.self, from: Data(contentsOf: url))
    }
}
