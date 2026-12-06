import Foundation

/// Simple iterative radix-2 FFT (kept dependency-free so the core is portable).
final class FFT {
    let size: Int
    private let re: UnsafeMutablePointer<Double>
    private let im: UnsafeMutablePointer<Double>
    private let cosTable: UnsafeMutablePointer<Double>
    private let sinTable: UnsafeMutablePointer<Double>
    private let bitReverse: UnsafeMutablePointer<Int>

    init(size: Int) {
        precondition(size >= 2 && size & (size - 1) == 0, "FFT size must be a power of two")
        self.size = size
        re = .allocate(capacity: size)
        im = .allocate(capacity: size)
        cosTable = .allocate(capacity: size / 2)
        sinTable = .allocate(capacity: size / 2)
        bitReverse = .allocate(capacity: size)
        re.initialize(repeating: 0, count: size)
        im.initialize(repeating: 0, count: size)
        for k in 0..<(size / 2) {
            let a = 2.0 * Double.pi * Double(k) / Double(size)
            (cosTable + k).initialize(to: cos(a))
            (sinTable + k).initialize(to: sin(a))
        }
        var bits = 0
        while (1 << bits) < size { bits += 1 }
        for i in 0..<size {
            var r = 0
            var v = i
            for _ in 0..<bits { r = (r << 1) | (v & 1); v >>= 1 }
            (bitReverse + i).initialize(to: r)
        }
    }

    deinit {
        re.deallocate(); im.deallocate()
        cosTable.deallocate(); sinTable.deallocate()
        bitReverse.deallocate()
    }

    /// Windowed FFT of `input` (size samples); adds |X[k]|^2 for k in 0...size/2 into `power`.
    func accumulatePower(_ input: UnsafePointer<Float>, window: UnsafePointer<Double>, into power: UnsafeMutablePointer<Double>) {
        let n = size
        for i in 0..<n {
            let j = bitReverse[i]
            re[i] = Double(input[j]) * window[j]
            im[i] = 0
        }
        var len = 2
        while len <= n {
            let half = len / 2
            let step = n / len
            var start = 0
            while start < n {
                for j in 0..<half {
                    let t = j * step
                    let wr = cosTable[t]
                    let wi = -sinTable[t]
                    let a = start + j
                    let b = a + half
                    let tr = wr * re[b] - wi * im[b]
                    let ti = wr * im[b] + wi * re[b]
                    re[b] = re[a] - tr
                    im[b] = im[a] - ti
                    re[a] += tr
                    im[a] += ti
                }
                start += len
            }
            len <<= 1
        }
        for k in 0...(n / 2) {
            power[k] += re[k] * re[k] + im[k] * im[k]
        }
    }
}

/// Long-term average spectrum in 1/6-octave bands (Hann window, 50 % overlap).
final class SpectrumAccumulator {
    let sampleRate: Double
    let size: Int
    let hop: Int
    private let frameStride: Int
    private let fft: FFT
    private let window: UnsafeMutablePointer<Double>
    private let buffer: UnsafeMutablePointer<Float>
    private let power: UnsafeMutablePointer<Double>
    private var fill = 0
    private var frameCounter = 0
    private var framesUsed = 0
    private let windowSum: Double

    init(sampleRate: Double, expectedFrames: Int?) {
        let n = sampleRate > 100_000 ? 32_768 : 16_384
        let h = n / 2
        var stride = 1
        if let expected = expectedFrames, expected > 0 {
            // cap the work at ~1500 analysed frames for very long files
            stride = max(1, expected / h / 1500)
        }
        let win = UnsafeMutablePointer<Double>.allocate(capacity: n)
        let buf = UnsafeMutablePointer<Float>.allocate(capacity: n)
        let pow2 = UnsafeMutablePointer<Double>.allocate(capacity: n / 2 + 1)
        buf.initialize(repeating: 0, count: n)
        pow2.initialize(repeating: 0, count: n / 2 + 1)
        var sum = 0.0
        for i in 0..<n {
            let w = 0.5 - 0.5 * cos(2.0 * Double.pi * Double(i) / Double(n))
            (win + i).initialize(to: w)
            sum += w
        }
        self.sampleRate = sampleRate
        self.size = n
        self.hop = h
        self.frameStride = stride
        self.fft = FFT(size: n)
        self.window = win
        self.buffer = buf
        self.power = pow2
        self.windowSum = sum
    }

    deinit {
        window.deallocate(); buffer.deallocate(); power.deallocate()
    }

    func feed(_ x: UnsafePointer<Float>, count: Int) {
        var i = 0
        while i < count {
            let take = min(size - fill, count - i)
            (buffer + fill).update(from: x + i, count: take)
            fill += take
            i += take
            if fill == size {
                if frameCounter % frameStride == 0 {
                    fft.accumulatePower(buffer, window: window, into: power)
                    framesUsed += 1
                }
                frameCounter += 1
                memmove(buffer, buffer + hop, (size - hop) * MemoryLayout<Float>.stride)
                fill = size - hop
            }
        }
    }

    func result() -> Spectrum? {
        guard framesUsed > 0 else { return nil }
        let binHz = sampleRate / Double(size)
        // scale so that a sine of amplitude A yields A^2/2 (mean square) in its band
        let norm = 2.0 / (windowSum * windowSum) / Double(framesUsed)
        let upper = min(20_000.0, sampleRate / 2.0 * 0.96)
        var freqs: [Double] = []
        var levels: [Double] = []
        var i = 0
        let edge = pow(2.0, 1.0 / 12.0)
        let lastBin = size / 2
        while true {
            let fc = 20.0 * pow(2.0, Double(i) / 6.0)
            if fc > upper { break }
            let lo = fc / edge
            let hi = fc * edge
            let kLo = max(1, Int((lo / binHz).rounded(.up)))
            let kHi = min(lastBin, Int((hi / binHz).rounded(.down)))
            var p = 0.0
            if kHi >= kLo {
                for k in kLo...kHi { p += power[k] }
            } else {
                let k = min(lastBin, max(1, Int((fc / binHz).rounded())))
                p = power[k] * (hi - lo) / binHz
            }
            freqs.append(fc)
            levels.append(10.0 * log10(max(p * norm, 1e-20)))
            i += 1
        }
        return Spectrum(frequencies: freqs, levels: levels)
    }
}
