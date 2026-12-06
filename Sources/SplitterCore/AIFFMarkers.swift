import Foundation

/// A point marker from an AIFF/AIFC `MARK` chunk.
public struct AudioMarker: Sendable, Equatable, Identifiable {
    public var id: Int            // marker id from the file (Logic's ids are not in time order)
    public var frame: Int         // position in sample frames
    public var name: String

    public init(id: Int, frame: Int, name: String) {
        self.id = id
        self.frame = frame
        self.name = name
    }

    /// Logic Pro adds a marker named "Timestamp: N" at frame 0 carrying the bounce start time.
    public var isLogicTimestamp: Bool {
        name.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("timestamp:")
    }

    /// A marker named "end" closes the previous part and does not start a new one.
    public var isEnd: Bool {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "end"
    }
}

/// What the AIFF container says about the audio and its markers.
public struct AIFFContainerInfo: Sendable {
    public var isAIFC: Bool
    public var channels: Int
    public var frameCount: Int
    public var bitDepth: Int
    public var sampleRate: Double
    public var compression: String?     // AIFC compression type, e.g. "NONE", "sowt", "fl32"
    /// All markers sorted by position (Logic's timestamp marker included; filter with `visibleMarkers`).
    public var markers: [AudioMarker]
    public var chunkIDs: [String]

    public var visibleMarkers: [AudioMarker] { markers.filter { !$0.isLogicTimestamp } }
}

public enum AIFFParseError: LocalizedError {
    case notAIFF
    case truncated
    case missingCOMM

    public var errorDescription: String? {
        switch self {
        case .notAIFF: return "Not an AIFF / AIFC file."
        case .truncated: return "The AIFF file is truncated."
        case .missingCOMM: return "The AIFF file has no COMM chunk."
        }
    }
}

public enum AIFFParser {
    /// Reads only the chunk headers plus COMM / MARK (the sound data is skipped).
    public static func parse(url: URL) throws -> AIFFContainerInfo {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let header = try handle.read(upToCount: 12), header.count == 12 else { throw AIFFParseError.truncated }
        guard String(data: header[0..<4], encoding: .ascii) == "FORM" else { throw AIFFParseError.notAIFF }
        let form = String(data: header[8..<12], encoding: .ascii) ?? ""
        guard form == "AIFF" || form == "AIFC" else { throw AIFFParseError.notAIFF }

        let fileSize = Int((try? handle.seekToEnd()) ?? 0)
        var offset = 12
        var comm: Data?
        var mark: Data?
        var ids: [String] = []
        while offset + 8 <= fileSize {
            try handle.seek(toOffset: UInt64(offset))
            guard let ch = try handle.read(upToCount: 8), ch.count == 8 else { break }
            let cid = String(data: ch[0..<4], encoding: .ascii) ?? "????"
            let size = Int(be32(ch, 4))
            ids.append(cid)
            if cid == "COMM" || cid == "MARK" {
                guard let body = try handle.read(upToCount: size), body.count == size else { throw AIFFParseError.truncated }
                if cid == "COMM" { comm = body } else { mark = body }
            }
            offset += 8 + size + (size & 1)
        }
        guard let comm, comm.count >= 18 else { throw AIFFParseError.missingCOMM }
        let channels = Int(be16(comm, 0))
        let frames = Int(be32(comm, 2))
        let bits = Int(be16(comm, 6))
        let rate = extended80(comm, 8)
        var compression: String? = nil
        if form == "AIFC", comm.count >= 22 {
            compression = String(data: comm[comm.startIndex + 18 ..< comm.startIndex + 22], encoding: .ascii)
        }
        let markers = mark.map(parseMarkers) ?? []
        return AIFFContainerInfo(isAIFC: form == "AIFC", channels: channels, frameCount: frames, bitDepth: bits,
                                 sampleRate: rate, compression: compression, markers: markers, chunkIDs: ids)
    }

    /// Parses the body of a MARK chunk. Markers are returned sorted by position (then id).
    public static func parseMarkers(_ body: Data) -> [AudioMarker] {
        let d = Data(body)   // re-base indices at 0
        guard d.count >= 2 else { return [] }
        let count = Int(be16(d, 0))
        var p = 2
        var out: [AudioMarker] = []
        for _ in 0..<count {
            guard p + 7 <= d.count else { break }
            let id = Int(Int16(bitPattern: be16(d, p)))
            let pos = Int(be32(d, p + 2))
            let len = Int(d[p + 6])
            let textStart = p + 7
            guard textStart + len <= d.count else { break }
            let name = decodeName(d.subdata(in: textStart ..< textStart + len))
            out.append(AudioMarker(id: id, frame: pos, name: name))
            // pstring: count byte + text, padded to an even total length
            p = textStart + len + ((len + 1) & 1)
        }
        return out.sorted { ($0.frame, $0.id) < ($1.frame, $1.id) }
    }

    /// Marker names are Pascal strings. The AIFF spec says Mac Roman; some apps write UTF-8.
    /// Strict UTF-8 is tried first (Mac Roman text with accents is almost never valid UTF-8),
    /// then Mac Roman, which decodes every byte.
    public static func decodeName(_ bytes: Data) -> String {
        var b = bytes
        while let last = b.last, last == 0 { b.removeLast() }
        let s: String
        if let u = String(data: b, encoding: .utf8) {
            s = u
        } else if let m = String(data: b, encoding: .macOSRoman) {
            s = m
        } else {
            s = String(decoding: b, as: UTF8.self)
        }
        return s.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: helpers

    static func be16(_ d: Data, _ i: Int) -> UInt16 {
        let s = d.startIndex + i
        return UInt16(d[s]) << 8 | UInt16(d[s + 1])
    }

    static func be32(_ d: Data, _ i: Int) -> UInt32 {
        let s = d.startIndex + i
        return UInt32(d[s]) << 24 | UInt32(d[s + 1]) << 16 | UInt32(d[s + 2]) << 8 | UInt32(d[s + 3])
    }

    /// IEEE 754 80-bit extended (big-endian), as used for the AIFF sample rate.
    static func extended80(_ d: Data, _ i: Int) -> Double {
        let s = d.startIndex + i
        let expon = Int(UInt16(d[s] & 0x7F) << 8 | UInt16(d[s + 1]))
        var mant: UInt64 = 0
        for k in 0..<8 { mant = mant << 8 | UInt64(d[s + 2 + k]) }
        if expon == 0 && mant == 0 { return 0 }
        let sign: Double = (d[s] & 0x80) != 0 ? -1 : 1
        return sign * Double(mant) * pow(2.0, Double(expon - 16383 - 63))
    }

    static func encodeExtended80(_ value: Double) -> [UInt8] {
        guard value > 0 else { return [UInt8](repeating: 0, count: 10) }
        var e = Int(floor(log2(value)))
        var mant = UInt64(value / pow(2.0, Double(e - 63)))
        if mant & (1 << 63) == 0 { e -= 1; mant = UInt64(value / pow(2.0, Double(e - 63))) }
        let expon = UInt16(e + 16383)
        var out: [UInt8] = [UInt8(expon >> 8), UInt8(expon & 0xFF)]
        for k in (0..<8).reversed() { out.append(UInt8((mant >> (UInt64(k) * 8)) & 0xFF)) }
        return out
    }
}

// MARK: - Parts

/// A region of the file between markers, exported as one file.
public struct AudioPart: Sendable, Identifiable, Equatable {
    public var id: Int               // index in time order
    public var name: String
    public var startFrame: Int
    public var endFrame: Int         // exclusive
    /// The part was closed by an explicit "end" marker.
    public var endedByEndMarker: Bool

    public var frameCount: Int { endFrame - startFrame }

    public func start(_ sampleRate: Double) -> Double { Double(startFrame) / sampleRate }
    public func end(_ sampleRate: Double) -> Double { Double(endFrame) / sampleRate }
    public func duration(_ sampleRate: Double) -> Double { Double(frameCount) / sampleRate }
}

public enum PartBuilder {
    /// Builds parts from markers: each named marker starts a part that runs to the next marker
    /// (an "end" marker, or the next named marker); the last part runs to the end of the file.
    /// "end" markers never start a part; Logic's "Timestamp: N" marker is ignored.
    /// Without any usable marker the whole file is one part named `fallbackName`.
    public static func parts(markers: [AudioMarker], totalFrames: Int, fallbackName: String = "Full file") -> [AudioPart] {
        let ms = markers.filter { !$0.isLogicTimestamp && $0.frame < totalFrames }
            .sorted { ($0.frame, $0.id) < ($1.frame, $1.id) }
        var parts: [AudioPart] = []
        for (i, m) in ms.enumerated() where !m.isEnd {
            // next marker strictly after this one's position
            let next = ms[(i + 1)...].first { $0.frame > m.frame }
            let end = next?.frame ?? totalFrames
            guard end > m.frame else { continue }
            let name = m.name.isEmpty ? "Marker \(m.id)" : m.name
            parts.append(AudioPart(id: parts.count, name: name, startFrame: m.frame, endFrame: end,
                                   endedByEndMarker: next?.isEnd ?? false))
        }
        if parts.isEmpty && totalFrames > 0 {
            parts = [AudioPart(id: 0, name: fallbackName, startFrame: 0, endFrame: totalFrames, endedByEndMarker: false)]
        }
        return parts
    }
}
