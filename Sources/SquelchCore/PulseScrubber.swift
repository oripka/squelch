import CoreVideo
import Foundation
import simd

/// Anti-rPPG (optical pulse) scrubber for outgoing webcam frames.
///
/// Remote photoplethysmography (rPPG) methods (GREEN, CHROM, POS, and neural video extractors)
/// read tiny (~0.1%–0.4%) periodic skin-reflectance fluctuations in the cardiac band (0.7–3.5 Hz,
/// 42–210 BPM) averaged over skin regions of interest.
///
/// `PulseScrubber` covers this with a spatially coherent, skin-weighted colour change along three
/// independent directions. On its own it is not enough: use `PulseFilter`, which first takes the pulse out.
/// - Amplitude is capped to ~2.3 / 255 (<1% full scale), imperceptible to human viewers on live
///   video yet 3–6× stronger than the physiological rPPG signal.
/// - Spatial coherence across skin tones ensures forehead/cheek ROI averaging cannot cancel it.
/// - Three independent directions leave no mix of the colour channels in which the mask cancels out.
public final class PulseScrubber: @unchecked Sendable {
    public static let shared = PulseScrubber()

    public enum Mode: String, CaseIterable, Identifiable, Sendable {
        case broadbandMask
        case steadyDecoy

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .broadbandMask:
                "Broadband mask (hides pulse across 45–190 BPM)"
            case .steadyDecoy:
                "Calm decoy (~68 BPM baseline)"
            }
        }
    }

    private struct Oscillator {
        let baseFreqHz: Double
        let driftHz: Double
        let driftRateHz: Double
        let phase: Double
        let amplitude: Double
    }

    private let primaryBank: [Oscillator]
    /// The mask: one bank for each of three colour directions.
    private let maskBanks: [[Oscillator]]
    /// Three directions, not two: with two, one mix of the colour channels cancels the mask and shows the pulse.
    private static let maskAxes: [SIMD3<Float>] = [
        SIMD3(-0.22, 1.00, -0.45), SIMD3(0.75, -0.25, 0.55), SIMD3(0.40, 0.35, 0.75),
    ]
    private let decoyPhase: Double

    /// Maximum per-channel normalized delta (~2.3 / 255 ≈ 0.009) so output never shows visible flicker.
    public static let maxChannelDelta: Float = 2.3 / 255.0

    public init(seed: UInt64? = nil) {
        var rng = SplitMix64(seed: seed ?? UInt64(Date().timeIntervalSinceReferenceDate.bitPattern))
        let primaryFreqs: [Double] = [0.79, 1.18, 1.63, 2.31, 2.94]
        self.primaryBank = primaryFreqs.map { f in
            Oscillator(
                baseFreqHz: f,
                driftHz: 0.018,
                driftRateHz: 0.05 + rng.nextUnit() * 0.04,
                phase: rng.nextUnit() * 2.0 * .pi,
                amplitude: 0.90 + rng.nextUnit() * 0.20
            )
        }
        // Frequencies are spread over the pulse range but drawn anew at every start, and they wander, so
        // that nobody can filter them out by number.
        self.maskBanks = Self.maskAxes.map { _ in
            (0..<5).map { i in
                Oscillator(
                    baseFreqHz: 0.75 + (Double(i) + rng.nextUnit()) * 0.49,
                    driftHz: 0.10 + rng.nextUnit() * 0.08,
                    driftRateHz: 0.05 + rng.nextUnit() * 0.08,
                    phase: rng.nextUnit() * 2.0 * .pi,
                    amplitude: 0.90 + rng.nextUnit() * 0.20
                )
            }
        }
        self.decoyPhase = rng.nextUnit() * 2.0 * .pi
    }

    /// Computes the normalized RGB delta `[-maxChannelDelta, +maxChannelDelta]` for `time` (seconds).
    public func sampleDelta(at time: CFAbsoluteTime, mode: Mode) -> SIMD3<Float> {
        let raw: SIMD3<Float>
        switch mode {
        case .broadbandMask:
            var sum = SIMD3<Float>.zero
            for (axis, bank) in zip(Self.maskAxes, maskBanks) {
                var s = 0.0
                for osc in bank {
                    let phase = 2.0 * .pi * osc.baseFreqHz * time
                        + (osc.driftHz / osc.driftRateHz) * sin(2.0 * .pi * osc.driftRateHz * time)
                        + osc.phase
                    s += osc.amplitude * sin(phase)
                }
                sum += axis * Float(s / 2.6)
            }
            raw = sum * (1.95 / 255.0)
        case .steadyDecoy:
            let baseHz = 68.0 / 60.0
            let rsaDepthHz = 2.2 / 60.0
            let rsaRateHz = 0.21
            let phi = 2.0 * .pi * baseHz * time
                + (rsaDepthHz / rsaRateHz) * sin(2.0 * .pi * rsaRateHz * time)
                + decoyPhase
            let decoyWave = Float(0.82 * sin(phi) + 0.22 * sin(2.0 * phi - 0.6))

            var maskSum = 0.0
            for osc in primaryBank {
                let p = 2.0 * .pi * osc.baseFreqHz * time + osc.phase
                maskSum += osc.amplitude * sin(p)
            }
            let floor = Float(maskSum / 4.2) * 0.35

            let hbAxis = SIMD3<Float>(-0.20, 1.00, -0.40)
            let scale: Float = 1.95 / 255.0
            raw = hbAxis * ((decoyWave + floor) * scale)
        }

        return simd_clamp(raw, SIMD3<Float>(repeating: -Self.maxChannelDelta), SIMD3<Float>(repeating: Self.maxChannelDelta))
    }

    /// Smooth `[0, 1]` YCbCr skin-tone likelihood weight for normalized sRGB `[0, 1]`.
    @inline(__always)
    public static func skinWeight(r: Float, g: Float, b: Float) -> Float {
        let y  =  0.299 * r + 0.587 * g + 0.114 * b
        let cb =  0.5   - 0.168736 * r - 0.331264 * g + 0.5 * b
        let cr =  0.5   + 0.5 * r - 0.418688 * g - 0.081312 * b
        let wY  = smoothstep(0.10, 0.18, y) * (1.0 - smoothstep(0.92, 0.98, y))
        let wCb = smoothstep(0.27, 0.32, cb) * (1.0 - smoothstep(0.49, 0.53, cb))
        let wCr = smoothstep(0.50, 0.54, cr) * (1.0 - smoothstep(0.68, 0.73, cr))
        return wY * wCb * wCr
    }

    @inline(__always)
    private static func smoothstep(_ edge0: Float, _ edge1: Float, _ x: Float) -> Float {
        let t = max(0.0, min(1.0, (x - edge0) / (edge1 - edge0)))
        return t * t * (3.0 - 2.0 * t)
    }

    /// The same bounds for 8-bit values, 0 to 16. Reaches 16 a few steps inside the skin range, so that
    /// hardly any skin keeps part of its pulse.
    @inline(__always)
    static func skinWeight16(r: Int, g: Int, b: Int) -> Int {
        let y = (77 * r + 150 * g + 29 * b) >> 8
        if y < 28 || y > 248 { return 0 }
        let cb = 128 + ((-43 * r - 85 * g + 128 * b) >> 8)
        if cb < 72 || cb > 134 { return 0 }
        let cr = 128 + ((128 * r - 107 * g - 21 * b) >> 8)
        if cr < 129 || cr > 184 { return 0 }
        let edge = min(min(y - 28, 248 - y), min(min(cb - 72, 134 - cb), min(cr - 129, 184 - cr)))
        return min(16, 4 * edge + 4)
    }

    /// Applies the skin-weighted pulse scrub delta in-place to a `kCVPixelFormatType_32BGRA` buffer.
    /// Uses integer YCbCr skin bounds + 2×2 ordered Bayer dithering so fractional LSB deltas
    /// preserve exact spatial ROI means without banding.
    public static func applyToBGRA(_ pixelBuffer: CVPixelBuffer, deltaRGB: SIMD3<Float>) {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else { return }
        let dRf = deltaRGB.x * 255.0
        let dGf = deltaRGB.y * 255.0
        let dBf = deltaRGB.z * 255.0
        if abs(dRf) < 1e-4 && abs(dGf) < 1e-4 && abs(dBf) < 1e-4 { return }

        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        guard w > 0, h > 0,
              CVPixelBufferLockBaseAddress(pixelBuffer, []) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let rawBase = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        let base = rawBase.assumingMemoryBound(to: UInt8.self)
        let bpr = CVPixelBufferGetBytesPerRow(pixelBuffer)

        let dR256 = Int((dRf * 256.0).rounded())
        let dG256 = Int((dGf * 256.0).rounded())
        let dB256 = Int((dBf * 256.0).rounded())
        let bayer: (Int, Int, Int, Int) = (32, 160, 224, 96)

        for y in 0..<h {
            let row = base.advanced(by: y * bpr)
            let yBit = (y & 1) << 1
            var off = 0
            for x in 0..<w {
                let b = Int(row[off])
                let g = Int(row[off + 1])
                let r = Int(row[off + 2])

                let yVal = (77 * r + 150 * g + 29 * b) >> 8
                if yVal >= 28 && yVal <= 248 {
                    let cb = 128 + ((-43 * r - 85 * g + 128 * b) >> 8)
                    if cb >= 72 && cb <= 134 {
                        let cr = 128 + ((128 * r - 107 * g - 21 * b) >> 8)
                        if cr >= 129 && cr <= 184 {
                            let eCb = min(cb - 72, 134 - cb)
                            let eCr = min(cr - 129, 184 - cr)
                            let eY  = min(yVal - 28, 248 - yVal)
                            let w16 = min(16, min(eY, min(eCb, eCr)))

                            let idx = yBit | (x & 1)
                            let thresh: Int
                            switch idx {
                            case 0: thresh = bayer.0
                            case 1: thresh = bayer.1
                            case 2: thresh = bayer.2
                            default: thresh = bayer.3
                            }

                            let sb = (dB256 * w16) >> 4
                            let sg = (dG256 * w16) >> 4
                            let sr = (dR256 * w16) >> 4

                            let nb = b + ((sb + thresh) >> 8)
                            let ng = g + ((sg + thresh) >> 8)
                            let nr = r + ((sr + thresh) >> 8)

                            row[off]     = UInt8(clamping: nb)
                            row[off + 1] = UInt8(clamping: ng)
                            row[off + 2] = UInt8(clamping: nr)
                        }
                    }
                }
                off += 4
            }
        }
    }

    private struct SplitMix64 {
        private var state: UInt64
        init(seed: UInt64) { self.state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func nextUnit() -> Double {
            Double(next() >> 11) * (1.0 / Double(1 << 53))
        }
    }
}
