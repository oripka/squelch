import CoreVideo
import Foundation

/// Scrubs 100/120 Hz AC indoor lighting flicker (video Electric Network Frequency, ENF) from webcam frames.
///
/// Forensic ENF tools (such as Chronos) average each horizontal CMOS scanline row `y` to extract faint
/// `2 * f_grid` (`100.00 ± 0.05 Hz` or `120.00 ± 0.05 Hz`) brightness waves, which alias to `~10 Hz` or slow
/// rolling-shutter vertical bands at 30 fps, and match their frequency drift against public power-grid logs.
///
/// Two stages, both purely achromatic (`dR == dG == dB`, zero Cb/Cr shift, so cardiac rPPG filters and detectors
/// are completely unaffected):
/// 1. Per-row-band temporal AC flicker damper on still pixels (`<= 8` LSB frame diff), clamped to `±1.6` LSB.
/// 2. Sub-LSB (`<= 0.64 / 255`) 8x8 Bayer-dithered wandering-frequency synthetic scanline phase mask covering
///    both 100 Hz and 120 Hz rolling-shutter bands so row averaging locks onto a random walk instead of the grid.
///
/// One instance per video stream. Call from the frame delivery queue.
public final class LightFlickerFilter {
    static let bands = 36
    static let samplesPerBand = 64
    static let stillLimit: Int32 = 8
    static let maxCancel: Float = 1.6
    static let slowForgetHz: Double = 0.35
    /// Typical CMOS active row readout fraction of a 30 fps frame period.
    static let readoutFraction: Double = 0.72

    private struct WanderOsc {
        let centerHz: Double
        let driftHz: Double
        let driftRate1: Double
        let driftRate2: Double
        let phase0: Double
        let p1: Double
        let p2: Double

        func value(at t: Double) -> Float {
            let w1 = (driftHz * 0.65 / driftRate1) * sin(2 * .pi * driftRate1 * t + p1)
            let w2 = (driftHz * 0.35 / driftRate2) * sin(2 * .pi * driftRate2 * t + p2)
            let phi = 2 * .pi * centerHz * t + 2 * .pi * (w1 + w2) + phase0
            return Float(sin(phi))
        }
    }

    private let osc100: WanderOsc
    private let osc120: WanderOsc
    private var previousLuma: [UInt8] = []
    private var acBand = [Float](repeating: 0, count: bands)
    private var size = (width: 0, height: 0)
    private var lastTime: CFAbsoluteTime?

    public init(seed: UInt64? = nil) {
        var state = seed ?? .random(in: .min ... .max)
        if state == 0 { state = 0x9E37_79B9_7F4A_7C15 }
        func unit() -> Double {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return Double((z ^ (z >> 31)) >> 11) * (1.0 / Double(1 << 53))
        }
        self.osc100 = WanderOsc(
            centerHz: 100.0 + (unit() - 0.5) * 0.08,
            driftHz: 0.09 + unit() * 0.05,
            driftRate1: 0.055 + unit() * 0.04,
            driftRate2: 0.13 + unit() * 0.06,
            phase0: unit() * 2 * .pi,
            p1: unit() * 2 * .pi,
            p2: unit() * 2 * .pi
        )
        self.osc120 = WanderOsc(
            centerHz: 120.0 + (unit() - 0.5) * 0.08,
            driftHz: 0.10 + unit() * 0.05,
            driftRate1: 0.06 + unit() * 0.04,
            driftRate2: 0.14 + unit() * 0.06,
            phase0: unit() * 2 * .pi,
            p1: unit() * 2 * .pi,
            p2: unit() * 2 * .pi
        )
    }

    /// Scrubs horizontal scanline flicker in place on a `kCVPixelFormatType_32BGRA` pixel buffer.
    public func process(_ pixelBuffer: CVPixelBuffer, at time: CFAbsoluteTime) {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(pixelBuffer, []) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let rawAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        let w = CVPixelBufferGetWidth(pixelBuffer), h = CVPixelBufferGetHeight(pixelBuffer)
        guard w >= Self.samplesPerBand, h >= Self.bands else { return }
        let base = rawAddress.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(pixelBuffer)

        let elapsed = lastTime.map { time - $0 } ?? 0
        let fresh = size != (w, h) || elapsed <= 0 || elapsed > 0.5
        lastTime = time
        if fresh {
            size = (w, h)
            previousLuma = [UInt8](repeating: 0, count: Self.bands * Self.samplesPerBand)
            acBand = [Float](repeating: 0, count: Self.bands)
        }

        // 1. Measure frame-to-frame luminance change per horizontal band on still pixels only.
        let xStep = max(1, w / Self.samplesPerBand)
        var bandDiff = [Float](repeating: 0, count: Self.bands)
        var bandValid = [Int](repeating: 0, count: Self.bands)
        previousLuma.withUnsafeMutableBufferPointer { prev in
            for b in 0..<Self.bands {
                let y = (2 * b + 1) * h / (2 * Self.bands)
                let row = base + y * stride
                var sum: Int32 = 0, cnt = 0
                for sx in 0..<Self.samplesPerBand {
                    let p = row + min(w - 1, sx * xStep) * 4
                    let luma = UInt8(truncatingIfNeeded: (29 * Int(p[0]) + 150 * Int(p[1]) + 77 * Int(p[2])) >> 8)
                    let idx = b * Self.samplesPerBand + sx
                    let dl = Int32(luma) - Int32(prev[idx])
                    prev[idx] = luma
                    if abs(dl) <= Self.stillLimit {
                        sum += dl
                        cnt += 1
                    }
                }
                if cnt >= Self.samplesPerBand / 4 {
                    bandDiff[b] = Float(sum) / Float(cnt)
                    bandValid[b] = cnt
                }
            }
        }

        if !fresh {
            let keep = Float(exp(-2 * .pi * Self.slowForgetHz * elapsed))
            for b in 0..<Self.bands {
                if bandValid[b] > 0 {
                    acBand[b] = max(-Self.maxCancel, min(Self.maxCancel, acBand[b] * keep + bandDiff[b]))
                } else {
                    acBand[b] *= 0.85
                }
            }
        }

        // 2. Build per-row achromatic delta = wandering scanline mask - measured AC row flicker (in 1/256 LSB units).
        let framePeriod = (elapsed > 0.008 && elapsed < 0.1) ? elapsed : (1.0 / 30.0)
        let rowDelta256 = (0..<h).map { y -> Int in
            let fb = max(0, min(Float(Self.bands - 1), (Float(y) + 0.5) * Float(Self.bands) / Float(h) - 0.5))
            let b0 = min(Self.bands - 2, Int(fb))
            let frac = fb - Float(b0)
            let cancel = acBand[b0] * (1 - frac) + acBand[b0 + 1] * frac
            let tRow = time + Self.readoutFraction * framePeriod * (Double(y) / Double(h))
            let mask = 0.32 * (osc100.value(at: tRow) + osc120.value(at: tRow))
            return Int(((mask - cancel) * 256.0).rounded())
        }

        // 3. Apply achromatically (dR == dG == dB) with 8x8 ordered Bayer dither across 4 parallel row strips.
        let frame = UnsafeSendable(base)
        DispatchQueue.concurrentPerform(iterations: 4) { strip in
            Self.dither.withUnsafeBufferPointer { dither in
                rowDelta256.withUnsafeBufferPointer { deltas in
                    let y0 = strip * h / 4, y1 = (strip + 1) * h / 4
                    for y in y0..<y1 {
                        let d256 = deltas[y]
                        if d256 == 0 { continue }
                        let row = frame.value + y * stride
                        let dots = dither.baseAddress! + (y & 7) * 8
                        for x in 0..<w {
                            let step = (d256 + dots[x & 7]) >> 8
                            if step != 0 {
                                let p = row + x * 4
                                p[0] = UInt8(clamping: Int(p[0]) + step)
                                p[1] = UInt8(clamping: Int(p[1]) + step)
                                p[2] = UInt8(clamping: Int(p[2]) + step)
                            }
                        }
                    }
                }
            }
        }
    }

    private struct UnsafeSendable: @unchecked Sendable {
        let value: UnsafeMutablePointer<UInt8>
        init(_ value: UnsafeMutablePointer<UInt8>) { self.value = value }
    }

    /// 8x8 Bayer matrix scaled to `0..<256` for exact sub-LSB row-mean preservation.
    private static let dither: [Int] = (0..<64).map { i in
        let x = i & 7, y = i >> 3
        var v = 0
        for bit in 0..<3 {
            let a = (x >> bit) & 1, b = (y >> bit) & 1
            v |= ((a ^ b) << 1 | b) << (2 * (2 - bit))
        }
        return v * 4 + 2
    }
}
