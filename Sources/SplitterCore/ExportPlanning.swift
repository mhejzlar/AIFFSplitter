import Foundation
import LoudnessKit

/// How exported files are named: "[NN<sep>]<marker name><suffix>.<ext>"
public struct NamingScheme: Sendable, Equatable, Codable {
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
public enum CorrectionMode: String, CaseIterable, Identifiable, Sendable, Codable {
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
    /// Same mode for every part.
    public static func plan(results: [LoudnessResult], mode: CorrectionMode, target: Double, ceiling: Double,
                            commonGain: Bool) -> [CorrectionPlan] {
        plan(results: results, modes: results.map { _ in mode }, target: target, ceiling: ceiling, commonGain: commonGain)
    }

    /// One mode per part. With `commonGain`, every corrected part gets the same gain (album-style),
    /// computed from all corrected parts together, which keeps their relative balance.
    public static func plan(results: [LoudnessResult], modes: [CorrectionMode], target: Double, ceiling: Double,
                            commonGain: Bool) -> [CorrectionPlan] {
        var albumGain: Double? = nil
        var albumPeakSafeGain: Double? = nil
        let corrected = zip(results, modes).filter { $0.1 != .none }.map(\.0)
        if commonGain, !corrected.isEmpty {
            let album = AlbumLoudness(results: corrected)
            if let i = album.integrated {
                albumGain = target - i
                albumPeakSafeGain = album.truePeak.isFinite ? min(target - i, ceiling - album.truePeak) : target - i
            }
        }
        return zip(results, modes).map { r, mode in
            guard let pm = mode.processingMode else { return CorrectionPlan(plan: nil, correction: .none) }
            let common = pm == .peakSafe ? albumPeakSafeGain : albumGain
            let p = FixPlan.make(integrated: r.integrated, truePeak: r.truePeak, target: target, ceiling: ceiling,
                                 mode: pm, albumGainDB: common)
            var c = LoudnessCorrection(gainDB: p.gainDB)
            if pm == .limiter, p.useLimiter || r.truePeak + p.gainDB > ceiling - 0.5 { c.limiterCeilingDB = ceiling }
            if pm != .gainOnly { c.enforceCeilingDB = ceiling }
            if !commonGain, r.integrated != nil { c.matchTargetLUFS = target }
            return CorrectionPlan(plan: p, correction: c)
        }
    }
}

/// Traffic light: is a loudness correction recommended for this part?
public enum CorrectionNeed: Int, Comparable, Sendable {
    case notNeeded = 0      // green
    case optional = 1       // orange
    case recommended = 2    // red
    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

public struct CorrectionAdvice: Sendable {
    public var need: CorrectionNeed
    public var suggestedMode: CorrectionMode
    public var reason: String
}

public enum CorrectionAdvisor {
    /// - target / ceiling: the correction target; `profile` supplies tolerance and platform behaviour.
    public static func advise(_ r: LoudnessResult, profile p: TargetProfile, target: Double, ceiling: Double) -> CorrectionAdvice {
        guard let i = r.integrated else {
            return CorrectionAdvice(need: .notNeeded, suggestedMode: .none, reason: "No measurable loudness.")
        }
        let d = i - target
        let tpOver = r.truePeak.isFinite && r.truePeak > ceiling + 0.05
        let tol = p.tolerance
        // suggested mode: raise with a limiter when the peaks would pass the ceiling, otherwise plain gain
        let needsLimiter = tpOver || (r.truePeak.isFinite && r.truePeak - d > ceiling)
        let mode: CorrectionMode = needsLimiter ? .limiter : .gainOnly
        if abs(d) <= tol && !tpOver {
            return CorrectionAdvice(need: .notNeeded, suggestedMode: .none,
                                    reason: "On target (\(Fmt.num(d, signed: true)) LU), true peak \(Fmt.dbtp(r.truePeak)).")
        }
        var reasons: [String] = []
        var need = CorrectionNeed.optional
        if tpOver {
            need = .recommended
            reasons.append("true peak \(Fmt.dbtp(r.truePeak)) above \(Fmt.dbtp(ceiling))")
        }
        if abs(d) > tol {
            let side = d < 0 ? "too quiet" : "too loud"
            reasons.append("\(Fmt.num(abs(d))) LU \(side)")
            switch p.normalization {
            case .deliverySpec:
                need = .recommended
            case .downOnly:
                if d < 0 { need = .recommended }           // the platform will not turn it up
                else if d > tol + 3 { need = max(need, .optional) }
            case .upToPeakLimit:
                if d < 0, let pb = PlatformPlayback.preview(integrated: i, truePeak: r.truePeak, profile: p), pb.limitedByPeak,
                   target - pb.loudness > tol {
                    need = .recommended
                }
            case .upAndDown:
                break                                     // the platform normalises both ways
            }
            if abs(d) > tol + 3 { need = .recommended }
        }
        return CorrectionAdvice(need: need, suggestedMode: mode,
                                reason: reasons.joined(separator: ", ").prefix(1).uppercased() + reasons.joined(separator: ", ").dropFirst() + ".")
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
