import Foundation

/// Transposed direct-form II biquad, double precision state.
struct Biquad {
    var b0: Double, b1: Double, b2: Double
    var a1: Double, a2: Double
    var z1: Double = 0
    var z2: Double = 0

    init(b0: Double, b1: Double, b2: Double, a1: Double, a2: Double) {
        self.b0 = b0; self.b1 = b1; self.b2 = b2
        self.a1 = a1; self.a2 = a2
    }

    @inline(__always)
    mutating func process(_ x: Double) -> Double {
        let y = b0 * x + z1
        z1 = b1 * x - a1 * y + z2
        z2 = b2 * x - a2 * y
        return y
    }
}

/// ITU-R BS.1770-4 K-weighting (high-shelf "head" filter + RLB high-pass),
/// with coefficients derived for any sample rate (same derivation as libebur128).
/// At 48 kHz this reproduces the coefficients printed in the recommendation.
struct KWeightingFilter {
    var shelf: Biquad
    var highpass: Biquad

    init(sampleRate fs: Double) {
        // Stage 1 – high shelf
        var f0 = 1681.974450955533
        let gain = 3.999843853973347
        var q = 0.7071752369554196
        var k = tan(Double.pi * f0 / fs)
        let vh = pow(10.0, gain / 20.0)
        let vb = pow(vh, 0.4996667741545416)
        var a0 = 1.0 + k / q + k * k
        shelf = Biquad(
            b0: (vh + vb * k / q + k * k) / a0,
            b1: 2.0 * (k * k - vh) / a0,
            b2: (vh - vb * k / q + k * k) / a0,
            a1: 2.0 * (k * k - 1.0) / a0,
            a2: (1.0 - k / q + k * k) / a0)

        // Stage 2 – RLB high-pass
        f0 = 38.13547087602444
        q = 0.5003270373238773
        k = tan(Double.pi * f0 / fs)
        a0 = 1.0 + k / q + k * k
        highpass = Biquad(
            b0: 1.0, b1: -2.0, b2: 1.0,
            a1: 2.0 * (k * k - 1.0) / a0,
            a2: (1.0 - k / q + k * k) / a0)
    }

    @inline(__always)
    mutating func process(_ x: Double) -> Double {
        highpass.process(shelf.process(x))
    }
}
