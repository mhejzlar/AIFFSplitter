import Foundation
import LoudnessKit

/// How exported files are named: "[NN<sep>]<marker name><suffix>.<ext>"
public struct NamingScheme: Sendable, Equatable {
    public var numbered: Bool = false
    /// Editable start number; its length sets the zero padding ("01" → 01, 02…; "1" → 1, 2…).
    public var startNumber: String = "01"
    public var separator: String = " "
    public var suffix: String = ""

    public init() {}

    /// `index` is the position of the part among the exported parts (0-based).
    public func fileName(index: Int, name: String, ext: String) -> String {
        var base = Self.sanitize(name)
        if base.isEmpty { base = "Part \(index + 1)" }
        if numbered {
            let digits = startNumber.filter(\.isNumber)
            let start = Int(digits) ?? 1
            let width = max(1, digits.count)
            let n = String(start + index)
            let padded = String(repeating: "0", count: max(0, width - n.count)) + n
            base = padded + separator + base
        }
        base += Self.sanitize(suffix, trim: false)
        return base + "." + ext
    }

    /// Removes characters that are not allowed (or awkward) in macOS file names.
    public static func sanitize(_ s: String, trim: Bool = true) -> String {
        var out = s.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        out = String(out.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.map(Character.init))
        if trim { out = out.trimmingCharacters(in: .whitespacesAndNewlines) }
        while out.hasPrefix(".") { out.removeFirst() }
        return out
    }
}

/// Loudness correction applied on export.
public enum CorrectionMode: String, CaseIterable, Identifiable, Sendable {
    case none, gainOnly, peakSafe, limiter
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .none: return "No correction"
        case .gainOnly: return "Gain only"
        case .peakSafe: return "Gain, stop at ceiling"
        case .limiter: return "Gain + true-peak limiter"
        }
    }
    public var help: String {
        switch self {
        case .none: return "Parts are exported at their original level."
        case .gainOnly: return "Exact target loudness. Peaks may end up above the ceiling."
        case .peakSafe: return "No limiting: gain is reduced if needed so the true peak stays under the ceiling. May land below the target."
        case .limiter: return "Gain to the target; a look-ahead true-peak limiter (2 ms, 80 ms release, 4× oversampling) catches peaks above the ceiling."
        }
    }
    var processingMode: ProcessingMode? {
        switch self {
        case .none: return nil
        case .gainOnly: return .gainOnly
        case .peakSafe: return .peakSafe
        case .limiter: return .limiter
        }
    }
}

public struct CorrectionPlan: Sendable {
    public var plan: FixPlan?
    public var correction: LoudnessCorrection
}

public enum CorrectionPlanner {
    /// - commonGain: when true, all parts get the same gain (album-style), keeping their relative balance.
    public static func plan(results: [LoudnessResult], mode: CorrectionMode, target: Double, ceiling: Double,
                            commonGain: Bool) -> [CorrectionPlan] {
        guard let pm = mode.processingMode else {
            return results.map { _ in CorrectionPlan(plan: nil, correction: .none) }
        }
        var albumGain: Double? = nil
        if commonGain, !results.isEmpty {
            let album = AlbumLoudness(results: results)
            if let i = album.integrated {
                albumGain = target - i
                if pm == .peakSafe, album.truePeak.isFinite {
                    albumGain = min(albumGain!, ceiling - album.truePeak)
                }
            }
        }
        return results.map { r in
            let p = FixPlan.make(integrated: r.integrated, truePeak: r.truePeak, target: target, ceiling: ceiling,
                                 mode: pm, albumGainDB: albumGain)
            var c = LoudnessCorrection(gainDB: p.gainDB)
            if pm == .limiter, p.useLimiter || r.truePeak + p.gainDB > ceiling - 0.5 { c.limiterCeilingDB = ceiling }
            if pm != .gainOnly { c.enforceCeilingDB = ceiling }
            if !commonGain, r.integrated != nil { c.matchTargetLUFS = target }
            return CorrectionPlan(plan: p, correction: c)
        }
    }
}

/// Minimal AIFF writer (24-bit PCM with markers) – used by the self-test.
public enum AIFFWriter {
    public static func write(url: URL, channels: [[Float]], sampleRate: Double,
                             markers: [(id: Int, frame: Int, nameBytes: [UInt8])]) throws {
        let frames = channels.first?.count ?? 0
        let nch = channels.count
        func be16(_ v: Int) -> [UInt8] { [UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }
        func be32(_ v: Int) -> [UInt8] { [UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }
        func chunk(_ id: String, _ body: [UInt8]) -> [UInt8] {
            var c = Array(id.utf8) + be32(body.count) + body
            if body.count % 2 == 1 { c.append(0) }
            return c
        }
        let comm = be16(nch) + be32(frames) + be16(24) + AIFFParser.encodeExtended80(sampleRate)
        var mark = be16(markers.count)
        for m in markers {
            mark += be16(m.id) + be32(m.frame) + [UInt8(m.nameBytes.count)] + m.nameBytes
            if (m.nameBytes.count + 1) % 2 == 1 { mark.append(0) }
        }
        var ssnd = be32(0) + be32(0)
        ssnd.reserveCapacity(8 + frames * nch * 3)
        for i in 0..<frames {
            for c in 0..<nch {
                let v = Int((Double(max(-1, min(1, channels[c][i]))) * 8_388_607).rounded())
                ssnd += [UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
            }
        }
        // Like Logic: COMM, SSND, then MARK at the end
        let body = Array("AIFF".utf8) + chunk("COMM", comm) + chunk("SSND", ssnd) + chunk("MARK", mark)
        let file = Array("FORM".utf8) + be32(body.count) + body
        try Data(file).write(to: url)
    }
}
