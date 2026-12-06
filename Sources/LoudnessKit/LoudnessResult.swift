import Foundation

public struct Spectrum: Sendable, Equatable {
    /// 1/6-octave band centre frequencies (Hz)
    public var frequencies: [Double]
    /// Band energy in dB (sine of amplitude A ≈ 20·log10(A/√2))
    public var levels: [Double]

    public init(frequencies: [Double], levels: [Double]) {
        self.frequencies = frequencies
        self.levels = levels
    }
}

/// Full analysis of one file. Timelines are sampled every `hopDuration` seconds;
/// value at index k describes the window ending at (k+1)·hopDuration. Missing values are NaN.
public struct LoudnessResult: Sendable {
    public var sampleRate: Double
    public var channelCount: Int
    public var frameCount: Int
    public var duration: Double
    public var hopDuration: Double = 0.1

    // EBU R128 core
    public var integrated: Double?
    public var loudnessRange: Double?
    public var lraLow: Double?
    public var lraHigh: Double?
    public var maxMomentary: Double?
    public var maxMomentaryTime: Double?
    public var maxShortTerm: Double?
    public var maxShortTermTime: Double?

    // Peaks
    public var truePeak: Double            // dBTP (-inf for digital silence)
    public var truePeakTime: Double?
    public var samplePeak: Double          // dBFS
    public var truePeakOversampling: Int
    public var intersampleOverTimes: [Double]

    // Dynamics
    public var plr: Double?                // true peak − integrated
    public var psrMin: Double?             // min (true peak in 3 s − short-term)
    public var psrMinTime: Double?

    // Hygiene / stereo
    public var dcOffset: [Double]          // linear mean per channel
    public var correlation: Double?        // −1…+1 (stereo only)
    public var monoIntegrated: Double?     // integrated loudness of the (L+R)/2 fold-down on both speakers
    public var monoDrop: Double?           // integrated − monoIntegrated (positive = quieter in mono)
    public var clipEventCount: Int
    public var clipEventTimes: [Double]
    public var floatOverCount: Int

    // Timelines (dB values as Float, NaN = n/a)
    public var momentary: [Float]
    public var shortTerm: [Float]
    public var integratedRunning: [Float]
    public var truePeakTimeline: [Float]
    public var samplePeakTimeline: [Float]
    public var correlationTimeline: [Float]
    public var psrTimeline: [Float]

    // Raw gating blocks (for album analysis)
    public var momentaryBlockPowers: [Double]
    public var shortTermBlockPowers: [Double]

    public var spectrum: Spectrum?

    public var hopCount: Int { shortTerm.count }

    public func time(ofHop k: Int) -> Double { Double(k + 1) * hopDuration }

    /// Value of a timeline at time t (seconds), nil when not available.
    public func value(_ timeline: [Float], at t: Double) -> Double? {
        guard !timeline.isEmpty else { return nil }
        let k = Int((t / hopDuration).rounded()) - 1
        guard k >= 0, k < timeline.count else { return nil }
        let v = timeline[k]
        return v.isFinite ? Double(v) : nil
    }

    public var summary: LoudnessSummary {
        LoudnessSummary(
            durationSeconds: duration, sampleRate: sampleRate, channels: channelCount,
            integratedLUFS: integrated, loudnessRangeLU: loudnessRange,
            maxMomentaryLUFS: maxMomentary, maxShortTermLUFS: maxShortTerm,
            truePeakDBTP: truePeak.isFinite ? truePeak : nil,
            samplePeakDBFS: samplePeak.isFinite ? samplePeak : nil,
            plrDB: plr, psrMinDB: psrMin, correlation: correlation,
            monoDropLU: monoDrop, clipEvents: clipEventCount,
            intersampleOvers: intersampleOverTimes.count,
            dcOffsetDBFS: dcOffset.map { $0 == 0 ? nil : 20 * log10(abs($0)) })
    }
}

/// Codable subset of the result for JSON/CSV export.
public struct LoudnessSummary: Codable, Sendable {
    public var durationSeconds: Double
    public var sampleRate: Double
    public var channels: Int
    public var integratedLUFS: Double?
    public var loudnessRangeLU: Double?
    public var maxMomentaryLUFS: Double?
    public var maxShortTermLUFS: Double?
    public var truePeakDBTP: Double?
    public var samplePeakDBFS: Double?
    public var plrDB: Double?
    public var psrMinDB: Double?
    public var correlation: Double?
    public var monoDropLU: Double?
    public var clipEvents: Int
    public var intersampleOvers: Int
    public var dcOffsetDBFS: [Double?]
}
