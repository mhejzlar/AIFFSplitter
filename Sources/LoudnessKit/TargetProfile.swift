import Foundation

/// How a platform reacts to a file that is not at its target loudness.
public enum NormalizationBehavior: String, Codable, CaseIterable, Sendable, Identifiable {
    /// Only loud material is turned down (YouTube, Apple Music Sound Check mostly).
    case downOnly
    /// Turned up and down freely.
    case upAndDown
    /// Turned up only until the true peak reaches the profile ceiling (Spotify Normal).
    case upToPeakLimit
    /// Not a player – a delivery spec that must be met (EBU R128, ATSC A/85).
    case deliverySpec

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .downOnly: return "Turns loud content down only"
        case .upAndDown: return "Turns up and down"
        case .upToPeakLimit: return "Turns up until peaks hit the ceiling"
        case .deliverySpec: return "Delivery spec (must comply)"
        }
    }
}

public enum ProfileCategory: String, Codable, CaseIterable, Sendable, Identifiable {
    case music, speech, broadcast
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .music: return "Music"
        case .speech: return "Speech / Podcast"
        case .broadcast: return "Broadcast"
        }
    }
}

/// An editable loudness target (platform / spec).
public struct TargetProfile: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var category: ProfileCategory
    /// Integrated loudness target, LUFS
    public var integrated: Double
    /// ± tolerance, LU
    public var tolerance: Double
    /// Max true peak, dBTP
    public var maxTruePeak: Double
    /// Optional upper bound for loudness range, LU
    public var lraMax: Double?
    public var normalization: NormalizationBehavior
    /// Draw this target as a line on the timeline charts
    public var showOnChart: Bool
    /// "#RRGGBB"
    public var colorHex: String
    public var notes: String

    public init(id: UUID = UUID(), name: String, category: ProfileCategory, integrated: Double,
                tolerance: Double, maxTruePeak: Double, lraMax: Double? = nil,
                normalization: NormalizationBehavior, showOnChart: Bool = false,
                colorHex: String, notes: String = "") {
        self.id = id
        self.name = name
        self.category = category
        self.integrated = integrated
        self.tolerance = tolerance
        self.maxTruePeak = maxTruePeak
        self.lraMax = lraMax
        self.normalization = normalization
        self.showOnChart = showOnChart
        self.colorHex = colorHex
        self.notes = notes
    }
}

public extension TargetProfile {
    /// Stable ids so the default selection survives edits.
    static let youTubeMusicID = UUID(uuidString: "6A0B7C3E-0001-4C1A-9E57-1D2B3C4D5E01")!
    static let youTubeSpeechID = UUID(uuidString: "6A0B7C3E-0002-4C1A-9E57-1D2B3C4D5E02")!

    /// Factory defaults (values as published by the platforms, Oct 2026).
    static let defaults: [TargetProfile] = [
        TargetProfile(
            id: youTubeMusicID, name: "YouTube – Music", category: .music,
            integrated: -14, tolerance: 1, maxTruePeak: -1,
            normalization: .downOnly, showOnChart: true, colorHex: "#FF453A",
            notes: "YouTube normalises playback to about −14 LUFS and only turns loud uploads down. Quieter uploads stay quieter than everything around them."),
        TargetProfile(
            id: youTubeSpeechID, name: "YouTube – Speech / Podcast", category: .speech,
            integrated: -16, tolerance: 1, maxTruePeak: -1, lraMax: 8,
            normalization: .downOnly, showOnChart: true, colorHex: "#64D2FF",
            notes: "Spoken word reads clearly at −16 LUFS (AES / Apple podcast practice). Keep the loudness range small so listeners don't ride the volume. Mono speech: aim for −19 LUFS measured (plays like −16 on two speakers)."),
        TargetProfile(
            name: "Spotify – Normal", category: .music,
            integrated: -14, tolerance: 1, maxTruePeak: -1,
            normalization: .upToPeakLimit, colorHex: "#30D158",
            notes: "Turns quiet tracks up only until peaks reach −1 dBTP. Spotify suggests −2 dBTP for masters louder than −14 LUFS. Album-aware."),
        TargetProfile(
            name: "Spotify – Loud", category: .music,
            integrated: -11, tolerance: 1, maxTruePeak: -2,
            normalization: .upAndDown, colorHex: "#32D74B",
            notes: "Premium 'Loud' setting, −11 LUFS with a limiter on playback."),
        TargetProfile(
            name: "Apple Music", category: .music,
            integrated: -16, tolerance: 1, maxTruePeak: -1,
            normalization: .downOnly, colorHex: "#FF375F",
            notes: "Sound Check (AES TD1008) mostly lowers loud material; the quietest of the big music services."),
        TargetProfile(
            name: "Amazon Music", category: .music,
            integrated: -14, tolerance: 1, maxTruePeak: -1,
            normalization: .upAndDown, colorHex: "#5AC8FA"),
        TargetProfile(
            name: "TIDAL", category: .music,
            integrated: -14, tolerance: 1, maxTruePeak: -1,
            normalization: .upAndDown, colorHex: "#BF5AF2",
            notes: "Album-aware normalisation, on by default."),
        TargetProfile(
            name: "Deezer", category: .music,
            integrated: -15, tolerance: 1, maxTruePeak: -1,
            normalization: .upAndDown, colorHex: "#FF9F0A"),
        TargetProfile(
            name: "SoundCloud", category: .music,
            integrated: -14, tolerance: 1, maxTruePeak: -1,
            normalization: .downOnly, colorHex: "#FF6B00",
            notes: "Normalisation is newer and its behaviour for quiet tracks is not documented."),
        TargetProfile(
            name: "Apple Podcasts", category: .speech,
            integrated: -16, tolerance: 1, maxTruePeak: -1, lraMax: 8,
            normalization: .deliverySpec, colorHex: "#AF52DE",
            notes: "Recommendation (−16 ±1 LUFS, ≤ −1 dBTP). Mono shows: −19 LUFS."),
        TargetProfile(
            name: "Spotify – Podcast", category: .speech,
            integrated: -14, tolerance: 1, maxTruePeak: -1, lraMax: 8,
            normalization: .upToPeakLimit, colorHex: "#34C759"),
        TargetProfile(
            name: "EBU R128 (broadcast)", category: .broadcast,
            integrated: -23, tolerance: 0.5, maxTruePeak: -1,
            normalization: .deliverySpec, colorHex: "#FFD60A",
            notes: "EBU R128 / Tech 3343. ±0.5 LU for file-based programmes, ±1 LU for live."),
        TargetProfile(
            name: "ATSC A/85 (US TV)", category: .broadcast,
            integrated: -24, tolerance: 2, maxTruePeak: -2,
            normalization: .deliverySpec, colorHex: "#FFCC00",
            notes: "CALM Act; −24 LKFS ±2, −2 dBTP."),
    ]
}

/// What a platform will do on playback.
public struct PlaybackPreview: Sendable {
    public var gain: Double
    public var loudness: Double
    public var truePeak: Double
    /// Turn-up was limited by peak headroom (Spotify Normal behaviour).
    public var limitedByPeak: Bool
}

public enum PlatformPlayback {
    public static func preview(integrated: Double?, truePeak: Double, profile p: TargetProfile) -> PlaybackPreview? {
        guard let i = integrated else { return nil }
        let wanted = p.integrated - i
        var gain: Double
        var limited = false
        switch p.normalization {
        case .deliverySpec:
            return nil
        case .downOnly:
            gain = min(0, wanted)
        case .upAndDown:
            gain = wanted
        case .upToPeakLimit:
            if wanted <= 0 || !truePeak.isFinite {
                gain = wanted
            } else {
                let headroom = max(0, p.maxTruePeak - truePeak)
                if headroom < wanted { gain = headroom; limited = true } else { gain = wanted }
            }
        }
        return PlaybackPreview(gain: gain, loudness: i + gain, truePeak: truePeak + gain, limitedByPeak: limited)
    }
}
