import Foundation

/// Polyphase interpolation filter for true-peak estimation (ITU-R BS.1770-4, Annex 2).
/// Kaiser-windowed sinc prototype, 16 input taps per phase.
final class TruePeakFilter {
    let factor: Int
    /// Padded number of taps per phase.
    let tapsPerPhase: Int
    /// Coefficients for phases 1..<factor (phase 0 is the original sample), phase-major.
    let coefficients: [Float]

    static func oversamplingFactor(for sampleRate: Double) -> Int {
        if sampleRate < 96_000 { return 4 }
        if sampleRate < 192_000 { return 2 }
        return 1
    }

    init(factor requested: Int, halfLength: Int = 8) {
        let factor = max(1, requested)
        let span = 2 * halfLength
        let n = factor * span + 1
        let centre = Double(n - 1) / 2.0
        let beta = 8.0
        let i0Beta = TruePeakFilter.besselI0(beta)

        var proto = [Double](repeating: 0, count: n)
        for i in 0..<n {
            let x = (Double(i) - centre) / Double(factor)
            let sinc = x == 0 ? 1.0 : sin(Double.pi * x) / (Double.pi * x)
            let r = 2.0 * Double(i) / Double(n - 1) - 1.0
            let w = TruePeakFilter.besselI0(beta * max(0.0, 1.0 - r * r).squareRoot()) / i0Beta
            proto[i] = sinc * w
        }

        let taps = span + 1
        var coeffs: [Float] = []
        if factor > 1 {
            coeffs.reserveCapacity((factor - 1) * taps)
            for p in 1..<factor {
                var phase = [Double](repeating: 0, count: taps)
                for k in 0..<taps {
                    let idx = k * factor + p
                    if idx < n { phase[k] = proto[idx] }
                }
                let sum = phase.reduce(0, +)
                for k in 0..<taps { coeffs.append(Float(phase[k] / sum)) }
            }
        }
        self.factor = factor
        self.tapsPerPhase = taps
        self.coefficients = coeffs
    }

    static func besselI0(_ x: Double) -> Double {
        var sum = 1.0
        var term = 1.0
        let q = x * x / 4.0
        for k in 1..<60 {
            term *= q / Double(k * k)
            sum += term
            if term < sum * 1e-14 { break }
        }
        return sum
    }
}

/// Streaming true-peak detector for one channel.
final class TruePeakChannel {
    private let filter: TruePeakFilter
    private let history: Int
    private var buffer: UnsafeMutablePointer<Float>
    private var capacity: Int

    init(filter: TruePeakFilter) {
        let h = filter.factor > 1 ? filter.tapsPerPhase - 1 : 0
        let cap = h + 16_384
        let buf = UnsafeMutablePointer<Float>.allocate(capacity: cap)
        buf.initialize(repeating: 0, count: cap)
        self.filter = filter
        self.history = h
        self.capacity = cap
        self.buffer = buf
    }

    deinit { buffer.deallocate() }

    /// Maximum absolute value of the oversampled signal (original samples included), linear.
    func process(_ x: UnsafePointer<Float>, count n: Int) -> Float {
        guard n > 0 else { return 0 }
        var peak: Float = 0
        let phases = filter.factor - 1
        if phases == 0 {
            for i in 0..<n {
                let a = abs(x[i])
                if a > peak { peak = a }
            }
            return peak
        }

        if history + n > capacity {
            let newCapacity = history + n
            let grown = UnsafeMutablePointer<Float>.allocate(capacity: newCapacity)
            grown.initialize(repeating: 0, count: newCapacity)
            grown.update(from: buffer, count: history)
            buffer.deallocate()
            buffer = grown
            capacity = newCapacity
        }
        (buffer + history).update(from: x, count: n)

        let taps = filter.tapsPerPhase
        let base = buffer + history
        filter.coefficients.withUnsafeBufferPointer { coeffs in
            guard let c0 = coeffs.baseAddress else { return }
            for i in 0..<n {
                let current = base + i
                let s = abs(current[0])
                if s > peak { peak = s }
                for p in 0..<phases {
                    let c = c0 + p * taps
                    var acc: Float = 0
                    for k in 0..<taps {
                        acc += c[k] * current[-k]
                    }
                    let a = abs(acc)
                    if a > peak { peak = a }
                }
            }
        }

        // keep the last `history` samples for the next call
        memmove(buffer, buffer + n, history * MemoryLayout<Float>.stride)
        return peak
    }
}
