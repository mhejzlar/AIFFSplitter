import Foundation

/// Look-ahead true-peak limiter (streaming, any channel count, linked gain).
///
/// Design: the peak of every sample is estimated with the same polyphase interpolator as the
/// true-peak meter, the required gain is min-filtered over the look-ahead window and then
/// box-smoothed over the same window, so the gain reaches its target exactly when the peak
/// arrives. Release is a one-pole recovery. Output is delayed by `latency` frames.
public final class TruePeakLimiter {
    public let channels: Int
    public let latency: Int
    /// Lowest gain applied so far (linear).
    public private(set) var minGain: Double = 1
    /// Frames processed with more than 0.1 dB of gain reduction.
    public private(set) var limitedFrames = 0

    private let ceiling: Float
    private let lookahead: Int
    private let releaseCoef: Double
    private let phases: Int
    private let taps: Int
    private let tpDelay: Int
    private let coefficients: [Float]

    private var hist: [Float]          // channels × taps ring
    private var histPos = 0
    private var delay: [Float]         // channels × latency ring
    private var delayPos = 0
    private var dqIndex: [Int]
    private var dqValue: [Double]
    private var dqHead = 0
    private var dqCount = 0
    private var box: [Double]
    private var boxSum: Double
    private var boxPos = 0
    private var env = 1.0
    private var counter = 0

    public init(sampleRate: Double, channels: Int, ceilingDB: Double,
                lookaheadMs: Double = 2.0, releaseMs: Double = 80.0) {
        precondition(channels > 0 && sampleRate > 0)
        let la = max(2, Int((lookaheadMs * sampleRate / 1000).rounded()))
        let factor = TruePeakFilter.oversamplingFactor(for: sampleRate)
        let filter = TruePeakFilter(factor: factor)
        let tapCount = filter.tapsPerPhase
        let tpd = factor > 1 ? (tapCount - 1) / 2 : 0
        let lat = tpd + la - 1

        self.channels = channels
        self.lookahead = la
        self.latency = lat
        self.ceiling = Float(pow(10.0, ceilingDB / 20.0))
        self.releaseCoef = 1.0 - exp(-1.0 / (releaseMs / 1000.0 * sampleRate))
        self.phases = factor - 1
        self.taps = tapCount
        self.tpDelay = tpd
        self.coefficients = filter.coefficients
        self.hist = [Float](repeating: 0, count: channels * tapCount)
        self.delay = [Float](repeating: 0, count: channels * max(1, lat))
        self.dqIndex = [Int](repeating: 0, count: la + 1)
        self.dqValue = [Double](repeating: 1, count: la + 1)
        self.box = [Double](repeating: 1, count: la)
        self.boxSum = Double(la)
    }

    public var maxReductionDB: Double { minGain < 1 ? -20 * log10(minGain) : 0 }

    /// Processes `frameCount` frames. Output frame i is input frame (i − latency), gain-reduced.
    public func process(_ input: [UnsafePointer<Float>], _ output: [UnsafeMutablePointer<Float>], frameCount: Int) {
        let ch = channels
        let cap = lookahead + 1
        coefficients.withUnsafeBufferPointer { coeffs in
            hist.withUnsafeMutableBufferPointer { h in
                delay.withUnsafeMutableBufferPointer { d in
                    for i in 0..<frameCount {
                        // 1. peak of the frame `tpDelay` samples ago (sample + interpolated values)
                        var peak: Float = 0
                        for c in 0..<ch {
                            let base = c * taps
                            h[base + histPos] = input[c][i]
                            let centre = (histPos - tpDelay + taps) % taps
                            var p = abs(h[base + centre])
                            if phases > 0, let c0 = coeffs.baseAddress {
                                for ph in 0..<phases {
                                    let cp = c0 + ph * taps
                                    var acc: Float = 0
                                    var idx = histPos
                                    for k in 0..<taps {
                                        acc += cp[k] * h[base + idx]
                                        idx = idx == 0 ? taps - 1 : idx - 1
                                    }
                                    let a = abs(acc)
                                    if a > p { p = a }
                                }
                            }
                            if p > peak { peak = p }
                        }
                        histPos = (histPos + 1) % taps

                        // 2. required gain, sliding minimum over the look-ahead window
                        let r = peak > ceiling ? Double(ceiling / peak) : 1.0
                        while dqCount > 0 {
                            let tail = (dqHead + dqCount - 1) % cap
                            if dqValue[tail] >= r { dqCount -= 1 } else { break }
                        }
                        let slot = (dqHead + dqCount) % cap
                        dqIndex[slot] = counter
                        dqValue[slot] = r
                        dqCount += 1
                        while dqIndex[dqHead] <= counter - lookahead {
                            dqHead = (dqHead + 1) % cap
                            dqCount -= 1
                        }
                        let m = dqValue[dqHead]
                        counter += 1

                        // 3. box smoothing (attack ramp) + release
                        boxSum += m - box[boxPos]
                        box[boxPos] = m
                        boxPos = (boxPos + 1) % lookahead
                        let b = min(1.0, boxSum / Double(lookahead))
                        if b < env { env = b } else { env += (b - env) * releaseCoef }
                        if env < minGain { minGain = env }
                        if env < 0.98855 { limitedFrames += 1 }   // > 0.1 dB

                        // 4. delayed output
                        let g = Float(env)
                        if latency == 0 {
                            for c in 0..<ch { output[c][i] = input[c][i] * g }
                        } else {
                            for c in 0..<ch {
                                let at = c * latency + delayPos
                                output[c][i] = d[at] * g
                                d[at] = input[c][i]
                            }
                            delayPos = (delayPos + 1) % latency
                        }
                    }
                }
            }
        }
        // keep the running box sum from drifting
        if counter % 1_000_000 < frameCount { boxSum = box.reduce(0, +) }
    }
}

// MARK: - Fix planning

public enum ProcessingMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Plain gain to the target; peaks may exceed the ceiling.
    case gainOnly
    /// Gain to the target but never past the ceiling (may stay below target).
    case peakSafe
    /// Gain to the target, true-peak limiter catches what exceeds the ceiling.
    case limiter

    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .gainOnly: return "Gain only"
        case .peakSafe: return "Gain, stop at ceiling"
        case .limiter: return "Gain + true-peak limiter"
        }
    }
    public var help: String {
        switch self {
        case .gainOnly: return "Exact target loudness. Peaks may end up above the ceiling."
        case .peakSafe: return "No limiting: gain is reduced if needed so true peak stays under the ceiling. May land below the target."
        case .limiter: return "Exact gain to the target; a look-ahead true-peak limiter (2 ms, 80 ms release) catches the peaks above the ceiling."
        }
    }
}

public struct FixPlan: Sendable {
    public var gainDB: Double
    public var predictedTruePeak: Double
    /// Integrated loudness after gain (before any limiting)
    public var predictedLoudness: Double?
    public var useLimiter: Bool
    /// How far above the ceiling the peaks would go after gain (dB) – limiter work.
    public var overCeilingDB: Double
    public var warnings: [String]

    /// - albumGainDB: if set, this gain is used instead of per-track normalisation.
    public static func make(integrated: Double?, truePeak: Double, target: Double, ceiling: Double,
                            mode: ProcessingMode, albumGainDB: Double? = nil) -> FixPlan {
        var warnings: [String] = []
        var gain: Double
        if let a = albumGainDB {
            gain = a
        } else if let i = integrated {
            gain = target - i
        } else {
            gain = 0
            warnings.append("No integrated loudness (silent file) – gain 0 dB.")
        }
        let tp = truePeak.isFinite ? truePeak : -120
        var useLimiter = false
        var over = max(0, tp + gain - ceiling)
        switch mode {
        case .gainOnly:
            if over > 0.05 {
                warnings.append("True peak will be \(Fmt.dbtp(tp + gain)) – \(Fmt.num(over)) dB over the ceiling.")
            }
        case .peakSafe:
            if over > 0 {
                gain -= over
                warnings.append("Gain reduced by \(Fmt.num(over)) dB to respect the ceiling – lands \(Fmt.num(over)) LU below target.")
                over = 0
            }
        case .limiter:
            if over > 0.0 { useLimiter = true }
            if over > 6 {
                warnings.append("Limiter will reduce peaks by up to \(Fmt.num(over)) dB – audible pumping or distortion is likely; consider less gain.")
            } else if over > 3 {
                warnings.append("Limiter will reduce peaks by up to \(Fmt.num(over)) dB – check transients by ear.")
            }
        }
        let predictedI = integrated.map { $0 + gain }
        return FixPlan(gainDB: gain, predictedTruePeak: useLimiter ? min(tp + gain, ceiling) : tp + gain,
                       predictedLoudness: predictedI, useLimiter: useLimiter, overCeilingDB: over,
                       warnings: warnings)
    }
}
