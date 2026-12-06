import Foundation

public struct AnalyzerOptions: Sendable {
    public var computeTruePeak: Bool = true
    public var computeSpectrum: Bool = true
    /// Total frames, if known – used to keep spectrum work bounded on long files.
    public var expectedFrames: Int? = nil
    /// |sample| at or above this counts as full scale for clip detection.
    public var clipThreshold: Float = 0.9999
    /// Consecutive full-scale samples that make one clip event.
    public var clipRunLength: Int = 3

    public init() {}
}

/// Streaming EBU R128 / ITU-R BS.1770-4 analyzer.
/// Feed de-interleaved Float32 audio with `process`, then call `finish` once.
public final class LoudnessAnalyzer {
    public let sampleRate: Double
    public let channelCount: Int
    public let options: AnalyzerOptions

    private let weights: [Double]
    private var kFilters: [KWeightingFilter]
    private var midFilter: KWeightingFilter
    private let truePeak: [TruePeakChannel]
    private let oversampling: Int
    private let spectrum: SpectrumAccumulator?
    private var scratch: UnsafeMutablePointer<Float>
    private var scratchCapacity: Int

    private var totalFrames = 0
    private var hopIndex = 0
    private var hopStart = 0
    private var hopEnd: Int

    // current 100 ms hop accumulators
    private var accEnergy = 0.0
    private var accMid = 0.0
    private var accTP: Float = 0
    private var accSP: Float = 0
    private var accLR = 0.0, accLL = 0.0, accRR = 0.0

    // per-hop storage
    private var hopEnergy: [Double] = []
    private var hopMid: [Double] = []
    private var hopFrames: [Double] = []
    private var hopTP: [Float] = []
    private var hopSP: [Float] = []
    private var hopCorr: [Float] = []

    // totals
    private var dcSum: [Double]
    private var totLR = 0.0, totLL = 0.0, totRR = 0.0
    private var maxTPAll: Float = 0
    private var maxSPAll: Float = 0
    private var clipRun: [Int]
    private var clipEvents = 0
    private var clipTimes: [Double] = []
    private var floatOvers = 0

    public init(sampleRate: Double, channelCount: Int, options: AnalyzerOptions = AnalyzerOptions()) {
        precondition(sampleRate > 0 && channelCount > 0)
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.options = options
        weights = LoudnessAnalyzer.channelWeights(channelCount)
        kFilters = Array(repeating: KWeightingFilter(sampleRate: sampleRate), count: channelCount)
        midFilter = KWeightingFilter(sampleRate: sampleRate)
        let factor = options.computeTruePeak ? TruePeakFilter.oversamplingFactor(for: sampleRate) : 1
        oversampling = factor
        let filter = TruePeakFilter(factor: factor)
        truePeak = (0..<channelCount).map { _ in TruePeakChannel(filter: filter) }
        spectrum = options.computeSpectrum
            ? SpectrumAccumulator(sampleRate: sampleRate, expectedFrames: options.expectedFrames)
            : nil
        let scratchSize = 16_384
        let scratchBuffer = UnsafeMutablePointer<Float>.allocate(capacity: scratchSize)
        scratchBuffer.initialize(repeating: 0, count: scratchSize)
        scratchCapacity = scratchSize
        scratch = scratchBuffer
        dcSum = Array(repeating: 0, count: channelCount)
        clipRun = Array(repeating: 0, count: channelCount)
        hopEnd = Int((sampleRate / 10.0).rounded())
    }

    deinit { scratch.deallocate() }

    /// BS.1770 channel weights. Assumes common layouts: 1–2 ch: front;
    /// 4 ch: L R Ls Rs; 5 ch: L R C Ls Rs; 6 ch: L R C LFE Ls Rs (WAV/Core Audio 5.1 order).
    public static func channelWeights(_ n: Int) -> [Double] {
        switch n {
        case 4: return [1, 1, 1.41, 1.41]
        case 5: return [1, 1, 1, 1.41, 1.41]
        case 6: return [1, 1, 1, 0, 1.41, 1.41]
        default: return Array(repeating: 1.0, count: n)
        }
    }

    private func boundary(_ k: Int) -> Int {
        Int((Double(k) * sampleRate / 10.0).rounded())
    }

    private func ensureScratch(_ n: Int) {
        guard n > scratchCapacity else { return }
        scratch.deallocate()
        scratchCapacity = n
        scratch = .allocate(capacity: n)
        scratch.initialize(repeating: 0, count: n)
    }

    /// Feed `frameCount` frames. `channels` holds one pointer per channel (de-interleaved).
    public func process(_ channels: [UnsafePointer<Float>], frameCount: Int) {
        precondition(channels.count >= channelCount, "not enough channel pointers")
        var offset = 0
        while offset < frameCount {
            let n = min(hopEnd - totalFrames, frameCount - offset)
            processSegment(channels, offset: offset, count: n)
            offset += n
            totalFrames += n
            if totalFrames == hopEnd { closeHop() }
        }
    }

    private func processSegment(_ channels: [UnsafePointer<Float>], offset: Int, count n: Int) {
        guard n > 0 else { return }
        let threshold = options.clipThreshold
        let runLength = options.clipRunLength

        for c in 0..<channelCount {
            let x = channels[c] + offset
            var filter = kFilters[c]
            var energy = 0.0
            var dc = 0.0
            var run = clipRun[c]
            for i in 0..<n {
                let s = x[i]
                let y = filter.process(Double(s))
                energy += y * y
                dc += Double(s)
                let a = abs(s)
                if a >= threshold {
                    run += 1
                    if run == runLength {
                        clipEvents += 1
                        if clipTimes.count < 1000 {
                            clipTimes.append(Double(totalFrames + i) / sampleRate)
                        }
                    }
                    if a > 1.0 { floatOvers += 1 }
                } else {
                    run = 0
                }
            }
            kFilters[c] = filter
            clipRun[c] = run
            accEnergy += weights[c] * energy
            dcSum[c] += dc

            // true peak (also yields the sample peak when oversampling == 1)
            let tp = truePeak[c].process(x, count: n)
            if tp > accTP { accTP = tp }
            var sp: Float = 0
            for i in 0..<n {
                let a = abs(x[i])
                if a > sp { sp = a }
            }
            if sp > accSP { accSP = sp }
        }

        if channelCount == 2 {
            let l = channels[0] + offset
            let r = channels[1] + offset
            ensureScratch(n)
            var mf = midFilter
            var midEnergy = 0.0, lr = 0.0, ll = 0.0, rr = 0.0
            for i in 0..<n {
                let a = Double(l[i]), b = Double(r[i])
                lr += a * b
                ll += a * a
                rr += b * b
                let m = 0.5 * (a + b)
                let y = mf.process(m)
                midEnergy += y * y
                scratch[i] = Float(m)
            }
            midFilter = mf
            accMid += 2.0 * midEnergy   // fold-down reproduced on both speakers
            accLR += lr; accLL += ll; accRR += rr
            spectrum?.feed(scratch, count: n)
        } else if channelCount == 1 {
            spectrum?.feed(channels[0] + offset, count: n)
        } else if let spectrum {
            ensureScratch(n)
            let scale = 1.0 / Float(channelCount)
            for i in 0..<n {
                var s: Float = 0
                for c in 0..<channelCount { s += channels[c][offset + i] }
                scratch[i] = s * scale
            }
            spectrum.feed(scratch, count: n)
        }
    }

    private func closeHop() {
        hopEnergy.append(accEnergy)
        hopMid.append(accMid)
        hopFrames.append(Double(totalFrames - hopStart))
        hopTP.append(accTP)
        hopSP.append(accSP)
        if accLL > 1e-12 && accRR > 1e-12 {
            hopCorr.append(Float(accLR / (accLL * accRR).squareRoot()))
        } else {
            hopCorr.append(.nan)
        }
        totLR += accLR; totLL += accLL; totRR += accRR
        maxTPAll = max(maxTPAll, accTP)
        maxSPAll = max(maxSPAll, accSP)

        accEnergy = 0; accMid = 0; accTP = 0; accSP = 0
        accLR = 0; accLL = 0; accRR = 0

        hopIndex += 1
        hopStart = totalFrames
        hopEnd = boundary(hopIndex + 1)
    }

    // MARK: - Finish

    private static func prefixSums(_ a: [Double]) -> [Double] {
        var out = [Double](repeating: 0, count: a.count + 1)
        for i in 0..<a.count { out[i + 1] = out[i] + a[i] }
        return out
    }

    private static func db(_ linear: Float) -> Double {
        linear > 0 ? 20.0 * log10(Double(linear)) : -Double.infinity
    }

    public func finish() -> LoudnessResult {
        // fold the incomplete last hop into peaks / totals (not into loudness)
        maxTPAll = max(maxTPAll, accTP)
        maxSPAll = max(maxSPAll, accSP)
        totLR += accLR; totLL += accLL; totRR += accRR

        let hops = hopEnergy.count
        let hop = 0.1
        let cumE = Self.prefixSums(hopEnergy)
        let cumMid = Self.prefixSums(hopMid)
        let cumF = Self.prefixSums(hopFrames)

        func windowPower(_ cum: [Double], end k: Int, length: Int) -> Double {
            let e = cum[k + 1] - cum[k + 1 - length]
            let f = cumF[k + 1] - cumF[k + 1 - length]
            return f > 0 ? e / f : 0
        }

        var momentary = [Float](repeating: .nan, count: hops)
        var shortTerm = [Float](repeating: .nan, count: hops)
        var mPowers: [Double] = []
        var sPowers: [Double] = []
        var monoPowers: [Double] = []
        mPowers.reserveCapacity(hops)
        sPowers.reserveCapacity(hops)

        var maxM = -Double.infinity, maxMTime: Double? = nil
        var maxS = -Double.infinity, maxSTime: Double? = nil

        for k in 0..<hops {
            if k >= 3 {
                let p = windowPower(cumE, end: k, length: 4)
                mPowers.append(p)
                let l = Gating.loudness(p)
                momentary[k] = Float(l)
                if l > maxM { maxM = l; maxMTime = Double(k + 1) * hop }
                if channelCount == 2 {
                    monoPowers.append(windowPower(cumMid, end: k, length: 4))
                }
            }
            if k >= 29 {
                let p = windowPower(cumE, end: k, length: 30)
                sPowers.append(p)
                let l = Gating.loudness(p)
                shortTerm[k] = Float(l)
                if l > maxS { maxS = l; maxSTime = Double(k + 1) * hop }
            }
        }

        let integrated = Gating.integrated(mPowers)
        let range = Gating.loudnessRange(sPowers)

        // running integrated loudness (evaluated at most ~600 times)
        var running = [Float](repeating: .nan, count: hops)
        if hops > 3 {
            let step = max(1, hops / 600)
            var last: Float = .nan
            var nextEval = 3
            for k in 3..<hops {
                if k >= nextEval || k == hops - 1 {
                    if let v = Gating.integrated(mPowers[0...(k - 3)]) {
                        last = Float(v)
                    } else {
                        last = .nan
                    }
                    nextEval = k + step
                }
                running[k] = last
            }
        }

        // peaks
        let tpTimeline = hopTP.map { Float(Self.db($0)) }
        let spTimeline = hopSP.map { Float(Self.db($0)) }
        let truePeakDB = Self.db(maxTPAll)
        let samplePeakDB = Self.db(maxSPAll)
        var tpTime: Double? = nil
        if let idx = hopTP.indices.max(by: { hopTP[$0] < hopTP[$1] }), hopTP[idx] > 0 {
            tpTime = (Double(idx) + 0.5) * hop
        }
        var ispOvers: [Double] = []
        for k in 0..<hops where hopTP[k] > 1.0 && hopSP[k] <= 1.0 {
            if ispOvers.count < 1000 { ispOvers.append((Double(k) + 0.5) * hop) }
        }

        // PSR (true peak within the 3 s window minus short-term loudness)
        var psr = [Float](repeating: .nan, count: hops)
        var psrMin = Double.infinity
        var psrMinTime: Double? = nil
        if hops >= 30 {
            for k in 29..<hops {
                let s = Double(shortTerm[k])
                guard s.isFinite, s > Gating.absoluteGate else { continue }
                var peak: Float = 0
                for j in (k - 29)...k where hopTP[j] > peak { peak = hopTP[j] }
                let v = Self.db(peak) - s
                psr[k] = Float(v)
                if v < psrMin { psrMin = v; psrMinTime = Double(k + 1) * hop }
            }
        }

        // stereo
        var correlation: Double? = nil
        if channelCount == 2, totLL > 1e-12, totRR > 1e-12 {
            correlation = totLR / (totLL * totRR).squareRoot()
        }
        let monoIntegrated = channelCount == 2 ? Gating.integrated(monoPowers) : nil
        var monoDrop: Double? = nil
        if let i = integrated, let m = monoIntegrated { monoDrop = i - m }

        let frames = max(totalFrames, 1)
        let dc = dcSum.map { $0 / Double(frames) }

        var plr: Double? = nil
        if let i = integrated, truePeakDB.isFinite { plr = truePeakDB - i }

        return LoudnessResult(
            sampleRate: sampleRate,
            channelCount: channelCount,
            frameCount: totalFrames,
            duration: Double(totalFrames) / sampleRate,
            hopDuration: hop,
            integrated: integrated,
            loudnessRange: range?.lra,
            lraLow: range?.low,
            lraHigh: range?.high,
            maxMomentary: maxM.isFinite ? maxM : nil,
            maxMomentaryTime: maxMTime,
            maxShortTerm: maxS.isFinite ? maxS : nil,
            maxShortTermTime: maxSTime,
            truePeak: truePeakDB,
            truePeakTime: tpTime,
            samplePeak: samplePeakDB,
            truePeakOversampling: oversampling,
            intersampleOverTimes: ispOvers,
            plr: plr,
            psrMin: psrMin.isFinite ? psrMin : nil,
            psrMinTime: psrMinTime,
            dcOffset: dc,
            correlation: correlation,
            monoIntegrated: monoIntegrated,
            monoDrop: monoDrop,
            clipEventCount: clipEvents,
            clipEventTimes: clipTimes,
            floatOverCount: floatOvers,
            momentary: momentary,
            shortTerm: shortTerm,
            integratedRunning: running,
            truePeakTimeline: tpTimeline,
            samplePeakTimeline: spTimeline,
            correlationTimeline: hopCorr,
            psrTimeline: psr,
            momentaryBlockPowers: mPowers,
            shortTermBlockPowers: sPowers,
            spectrum: spectrum?.result())
    }
}
