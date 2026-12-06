import Foundation

public enum Severity: Int, Comparable, Sendable, CaseIterable {
    case ok = 0, info, warning, critical
    public static func < (a: Severity, b: Severity) -> Bool { a.rawValue < b.rawValue }
}

public struct Recommendation: Identifiable, Sendable {
    public let id = UUID()
    public var severity: Severity
    public var title: String
    public var detail: String
    /// Concrete step in Logic Pro (output-limiter workflow).
    public var logic: String?

    public init(_ severity: Severity, _ title: String, _ detail: String = "", logic: String? = nil) {
        self.severity = severity
        self.title = title
        self.detail = detail
        self.logic = logic
    }
}

/// Number / time formatting shared by app, CLI and reports.
public enum Fmt {
    public static func num(_ v: Double?, _ digits: Int = 1, signed: Bool = false) -> String {
        guard let v, v.isFinite else { return "—" }
        let s = String(format: signed ? "%+.\(digits)f" : "%.\(digits)f", v)
        return s.replacingOccurrences(of: "-", with: "−")
    }

    public static func time(_ t: Double?) -> String {
        guard let t, t.isFinite, t >= 0 else { return "—" }
        let total = Int(t)
        let tenths = Int((t - Double(total)) * 10)
        if total >= 3600 {
            return String(format: "%d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
        }
        return String(format: "%d:%02d.%d", total / 60, total % 60, tenths)
    }

    public static func lufs(_ v: Double?) -> String { "\(num(v)) LUFS" }
    public static func lu(_ v: Double?, signed: Bool = false) -> String { "\(num(v, signed: signed)) LU" }
    public static func dbtp(_ v: Double?) -> String { "\(num(v)) dBTP" }
    public static func db(_ v: Double?, signed: Bool = false) -> String { "\(num(v, signed: signed)) dB" }
}

public enum Recommendations {
    /// Advice for one file against one target. `codecTruePeak` = true peak after an AAC round trip, if measured.
    public static func make(for r: LoudnessResult, profile p: TargetProfile, codecTruePeak: Double? = nil) -> [Recommendation] {
        var out: [Recommendation] = []
        let isMusic = p.category == .music

        // ---------- Integrated loudness ----------
        if let i = r.integrated {
            let d = i - p.integrated
            if abs(d) <= p.tolerance {
                out.append(Recommendation(.ok, "Integrated loudness on target",
                    "\(Fmt.lufs(i)) — \(p.name) target \(Fmt.num(p.integrated)) ±\(Fmt.num(p.tolerance)) LU."))
            } else if d < 0 {
                let need = -d
                let plrNote: String
                if let plr = r.plr, plr < 8 {
                    plrNote = " PLR is already \(Fmt.db(plr)) — pushing the limiter harder will mostly cost punch. Consider adding density earlier (bus compression / saturation) or accept the quieter master."
                } else {
                    plrNote = ""
                }
                let raiseTip = "Raise the Gain on the output limiter (Adaptive Limiter ▸ Gain) by about \(Fmt.num(need)) dB, re-bounce and re-measure. With the limiter already working, each dB of gain usually adds a little less than 1 LU." + plrNote
                switch p.normalization {
                case .downOnly:
                    out.append(Recommendation(.warning, "\(Fmt.num(need)) LU below the \(p.name) target",
                        "\(p.name) does not turn quiet uploads up, so this will play \(Fmt.num(need)) LU quieter than material at \(Fmt.num(p.integrated)) LUFS.",
                        logic: raiseTip))
                case .upAndDown:
                    out.append(Recommendation(.info, "Platform will turn it up by \(Fmt.db(need))",
                        "\(p.name) raises quiet material, so no extra limiting is needed for this platform.",
                        logic: nil))
                case .upToPeakLimit:
                    let pb = PlatformPlayback.preview(integrated: i, truePeak: r.truePeak, profile: p)
                    if let pb, pb.limitedByPeak {
                        let missing = need - pb.gain
                        out.append(Recommendation(.warning, "Only \(Fmt.db(pb.gain, signed: true)) of the needed \(Fmt.db(need, signed: true)) can be applied",
                            "\(p.name) turns tracks up only until peaks reach \(Fmt.dbtp(p.maxTruePeak)); with a true peak of \(Fmt.dbtp(r.truePeak)) this plays \(Fmt.num(missing)) LU below target.",
                            logic: "Raise the limiter Gain by ≈ \(Fmt.num(missing)) dB (keeping Out Ceiling at \(Fmt.num(p.maxTruePeak)) dB), or keep the dynamics if you prefer." + plrNote))
                    } else {
                        out.append(Recommendation(.info, "Platform will turn it up by \(Fmt.db(need))",
                            "Enough peak headroom for \(p.name) to raise it to target."))
                    }
                case .deliverySpec:
                    out.append(Recommendation(.critical, "Out of spec: \(Fmt.num(need)) LU too quiet",
                        "\(p.name) requires \(Fmt.num(p.integrated)) ±\(Fmt.num(p.tolerance)) LUFS.",
                        logic: p.category == .broadcast
                            ? "Raise the master by \(Fmt.num(need)) dB with gain before the limiter and confirm the true peak stays ≤ \(Fmt.dbtp(p.maxTruePeak))."
                            : raiseTip))
                }
            } else {
                switch p.normalization {
                case .deliverySpec:
                    out.append(Recommendation(.critical, "Out of spec: \(Fmt.num(d)) LU too loud",
                        "\(p.name) requires \(Fmt.num(p.integrated)) ±\(Fmt.num(p.tolerance)) LUFS.",
                        logic: p.category == .broadcast
                            ? "Lower the master by \(Fmt.num(d)) dB with plain gain (Gain plug-in / fader before the limiter) — do not use more limiting."
                            : "Lower the Gain on the output limiter by about \(Fmt.num(d)) dB."))
                default:
                    let plrText = r.plr.map { " (PLR now \(Fmt.db($0)))" } ?? ""
                    out.append(Recommendation(d > 2 ? .warning : .info,
                        "\(Fmt.num(d)) LU louder than target — will be turned down",
                        "\(p.name) will play it \(Fmt.db(d)) quieter. The extra loudness buys nothing after normalisation but costs transient detail.",
                        logic: "Lower the Gain on the output limiter by about \(Fmt.num(d)) dB to land at \(Fmt.num(p.integrated)) LUFS — you get back up to \(Fmt.num(d)) dB of peak-to-loudness headroom\(plrText)."))
                }
            }
        } else {
            out.append(Recommendation(.info, "Integrated loudness not available",
                "The file is silent or shorter than 400 ms."))
        }

        // ---------- True peak ----------
        if r.truePeak.isFinite {
            let ceiling = p.maxTruePeak
            if r.truePeak > ceiling + 0.05 {
                var detail = "Lossy encoders used by streaming (AAC, Opus, MP3) add overshoot; peaks above the ceiling may clip after encoding."
                if !r.intersampleOverTimes.isEmpty {
                    detail += " \(r.intersampleOverTimes.count) intersample overs above 0 dBTP (first at \(Fmt.time(r.intersampleOverTimes.first)))."
                }
                out.append(Recommendation(r.truePeak > 0 ? .critical : .warning,
                    "True peak \(Fmt.dbtp(r.truePeak)) exceeds the \(Fmt.dbtp(ceiling)) ceiling",
                    detail,
                    logic: "Adaptive Limiter: set Out Ceiling to \(Fmt.num(ceiling)) dB and enable True Peak Detection. If your limiter has no true-peak mode, set its ceiling about 1 dB lower (≈ \(Fmt.num(ceiling - 1)) dB)."))
            } else {
                out.append(Recommendation(.ok, "True peak within ceiling",
                    "\(Fmt.dbtp(r.truePeak)) ≤ \(Fmt.dbtp(ceiling)) (\(r.truePeakOversampling)× oversampling)."))
            }
            if isMusic, let i = r.integrated, i > -14, ceiling > -2, r.truePeak > -2 {
                out.append(Recommendation(.info, "Loud master — consider a −2 dBTP ceiling",
                    "Above −14 LUFS lossy encoders overshoot more on dense material; Spotify recommends −2 dBTP for such masters.",
                    logic: "Adaptive Limiter ▸ Out Ceiling −2.0 dB (True Peak Detection on)."))
            }
        }
        if let ctp = codecTruePeak, ctp.isFinite, r.truePeak.isFinite {
            let rise = ctp - r.truePeak
            if ctp > p.maxTruePeak + 0.05 {
                out.append(Recommendation(.warning,
                    "After AAC encoding the true peak rises to \(Fmt.dbtp(ctp)) (\(Fmt.db(rise, signed: true)))",
                    "What listeners hear on streaming will exceed the \(Fmt.dbtp(p.maxTruePeak)) ceiling.",
                    logic: "Lower the limiter Out Ceiling by ≈ \(Fmt.num(ctp - p.maxTruePeak)) dB (to \(Fmt.num(p.maxTruePeak - (ctp - p.maxTruePeak))) dB)."))
            } else {
                out.append(Recommendation(.ok, "AAC encode stays within the ceiling",
                    "True peak after AAC 256 kbps: \(Fmt.dbtp(ctp)) (\(Fmt.db(rise, signed: true)))."))
            }
        }

        // ---------- Clipping ----------
        if r.clipEventCount > 0 {
            out.append(Recommendation(.warning,
                "\(r.clipEventCount) clipped run\(r.clipEventCount == 1 ? "" : "s") at full scale",
                "Runs of ≥3 consecutive samples at 0 dBFS (first at \(Fmt.time(r.clipEventTimes.first))). Usually clipping before or after the limiter, or a ceiling at 0 dB.",
                logic: "Make sure nothing after the limiter adds gain (Stereo Out fader at 0 dB, no plug-ins after it) and bounce 24-bit or 32-bit float."))
        }
        if r.floatOverCount > 0 {
            out.append(Recommendation(.warning, "Samples above 0 dBFS in a float file",
                "\(r.floatOverCount) samples exceed full scale; they will clip on conversion to fixed-point or lossy formats.",
                logic: "Lower the limiter Out Ceiling / check the Stereo Out fader."))
        }

        // ---------- Dynamics ----------
        if isMusic, let plr = r.plr {
            if plr < 7 {
                out.append(Recommendation(.warning, "Heavily limited (PLR \(Fmt.db(plr)))",
                    "Normalised to \(Fmt.num(p.integrated)) LUFS, dense masters sound smaller next to more dynamic ones.",
                    logic: "Back off the limiter Gain or use a longer Release; PLR ≥ 8–9 dB suits −14 LUFS platforms."))
            } else if plr > 18 {
                out.append(Recommendation(.info, "Very high PLR (\(Fmt.db(plr)))",
                    "Peaks sit far above the average level. If the target loudness is not reached, gentle peak control (clipper / faster limiter attack) helps."))
            }
        }
        if isMusic, let psr = r.psrMin, psr < 6 {
            out.append(Recommendation(.info, "Densest section PSR \(Fmt.db(psr)) at \(Fmt.time(r.psrMinTime))",
                "The loudest 3 s are squashed hard; check that drums still punch there."))
        }

        // ---------- Loudness range ----------
        if let lra = r.loudnessRange {
            if let maxLRA = p.lraMax, lra > maxLRA {
                out.append(Recommendation(.warning, "Loudness range \(Fmt.lu(lra)) is wide for this target (≤ \(Fmt.num(maxLRA)) LU)",
                    p.category == .speech ? "Listeners will be reaching for the volume control." : "",
                    logic: "Level the voice first (clip gain or a Compressor with slow release), then the limiter."))
            } else if isMusic && lra < 3 {
                out.append(Recommendation(.info, "Very small loudness range (\(Fmt.lu(lra)))",
                    "Little difference between quiet and loud sections."))
            } else if isMusic && lra > 15 {
                out.append(Recommendation(.info, "Very wide loudness range (\(Fmt.lu(lra)))",
                    "Quiet passages may get lost on phones or in the car."))
            }
        }

        // ---------- DC / stereo ----------
        let dcMax = r.dcOffset.map { abs($0) }.max() ?? 0
        if dcMax > 0.001 {
            out.append(Recommendation(.warning, "DC offset (\(Fmt.num(20 * log10(dcMax))) dBFS)",
                "A DC component wastes headroom and makes limiting less predictable.",
                logic: "Channel EQ on the Stereo Out: enable the low-cut band at ~20 Hz before the limiter."))
        }
        if r.channelCount == 2 {
            if let c = r.correlation, c < 0 {
                out.append(Recommendation(.critical, "Negative stereo correlation (\(Fmt.num(c, 2)))",
                    "Left and right are largely out of phase and will cancel in mono.",
                    logic: "Check polarity of stereo sources and wideners (Direction Mixer, Stereo Spread)."))
            } else if let drop = r.monoDrop, drop > 3 {
                out.append(Recommendation(.warning, "Loses \(Fmt.lu(drop)) when summed to mono",
                    "Phones, smart speakers and many Bluetooth speakers play mono.",
                    logic: "Reduce widening on bass-heavy parts; keep content below ~120 Hz mono."))
            }
        }
        if r.channelCount == 1 && p.category == .speech {
            out.append(Recommendation(.info, "Mono file",
                "Players reproduce mono on both speakers (+3 dB). Apple suggests −19 LUFS for mono shows, which plays like −16 LUFS stereo."))
        }
        if r.duration < 3 {
            out.append(Recommendation(.info, "Shorter than 3 s", "Short-term loudness and LRA need at least 3 s of audio."))
        }

        return out.sorted { $0.severity > $1.severity }
    }
}
