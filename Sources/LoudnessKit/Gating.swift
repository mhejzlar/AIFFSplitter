import Foundation

/// Gating and statistics per ITU-R BS.1770-4 (integrated loudness) and EBU Tech 3342 (loudness range).
public enum Gating {
    public static let absoluteGate = -70.0

    /// Loudness (LUFS) of a mean-square, channel-weighted, K-filtered power.
    @inline(__always)
    public static func loudness(_ power: Double) -> Double {
        power > 0 ? -0.691 + 10.0 * log10(power) : -Double.infinity
    }

    @inline(__always)
    public static func power(forLoudness l: Double) -> Double {
        pow(10.0, (l + 0.691) / 10.0)
    }

    /// Integrated loudness from 400 ms gating-block powers (75 % overlap). nil = silence.
    public static func integrated<C: Collection>(_ blocks: C) -> Double? where C.Element == Double {
        let absP = power(forLoudness: absoluteGate)
        var sum = 0.0
        var n = 0
        for p in blocks where p > absP { sum += p; n += 1 }
        guard n > 0 else { return nil }
        let relP = power(forLoudness: loudness(sum / Double(n)) - 10.0)
        let threshold = max(absP, relP)
        sum = 0
        n = 0
        for p in blocks where p > threshold { sum += p; n += 1 }
        guard n > 0 else { return nil }
        return loudness(sum / Double(n))
    }

    public struct RangeResult: Sendable, Equatable {
        public var lra: Double
        public var low: Double
        public var high: Double
    }

    /// Loudness range (LRA) from 3 s short-term block powers (≥10 Hz rate).
    public static func loudnessRange<C: Collection>(_ blocks: C) -> RangeResult? where C.Element == Double {
        let absP = power(forLoudness: absoluteGate)
        let above = blocks.filter { $0 > absP }
        guard !above.isEmpty else { return nil }
        let mean = above.reduce(0, +) / Double(above.count)
        let relP = power(forLoudness: loudness(mean) - 20.0)
        var values = above.filter { $0 > relP }.map { loudness($0) }
        guard !values.isEmpty else { return nil }
        values.sort()
        let count = values.count
        func percentile(_ q: Double) -> Double {
            values[Int((Double(count - 1) * q).rounded())]
        }
        let lo = percentile(0.10)
        let hi = percentile(0.95)
        return RangeResult(lra: hi - lo, low: lo, high: hi)
    }
}

/// Album (multi-track) loudness – gating blocks of all tracks pooled together.
public struct AlbumLoudness: Sendable {
    public var integrated: Double?
    public var loudnessRange: Double?
    public var truePeak: Double
    public var maxShortTerm: Double?
    public var trackCount: Int

    public init(results: [LoudnessResult]) {
        var momentary: [Double] = []
        var shortTerm: [Double] = []
        var tp = -Double.infinity
        var maxS = -Double.infinity
        for r in results {
            momentary.append(contentsOf: r.momentaryBlockPowers)
            shortTerm.append(contentsOf: r.shortTermBlockPowers)
            tp = max(tp, r.truePeak)
            if let s = r.maxShortTerm { maxS = max(maxS, s) }
        }
        integrated = Gating.integrated(momentary)
        loudnessRange = Gating.loudnessRange(shortTerm)?.lra
        truePeak = tp
        maxShortTerm = maxS.isFinite ? maxS : nil
        trackCount = results.count
    }
}
