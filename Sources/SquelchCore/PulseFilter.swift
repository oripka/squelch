import CoreVideo
import Foundation
import simd

/// Takes the pulse out of webcam frames, then covers what is left with `PulseScrubber`'s mask.
///
/// A mask alone does not hold: whoever knows its colour axes can mix the channels so that it cancels
/// out, and a pulse is one steady tone that stands out of any mask weak enough to stay invisible.
/// So the colour change of the skin is measured from frame to frame and subtracted from the same
/// frame, without delay. It is measured per tile, because the pulse differs across a face, and only on
/// pixels that changed little, because larger changes are movement.
///
/// One instance per video stream. Not thread-safe: call it from the queue that delivers the frames.
public final class PulseFilter {
    static let columns = 16, rows = 9
    /// Largest correction per channel, in 8-bit steps. A pulse is about 0.3 to 1.
    static let maxCorrection: Float = 3
    /// How fast the measured change is forgotten: slow light changes pass, a pulse does not.
    static let forgetHz = 0.04
    /// Larger differences between two frames are movement (8-bit steps).
    static let stillLimit: Int32 = 12

    private let mask: PulseScrubber
    private var previous: [UInt8] = []
    private var size = (width: 0, height: 0)
    private var lastTime: CFAbsoluteTime?
    private var change = [SIMD3<Float>](repeating: .zero, count: columns * rows)

    public init(mask: PulseScrubber = .shared) { self.mask = mask }

    /// Changes a `kCVPixelFormatType_32BGRA` frame in place.
    public func process(_ pixelBuffer: CVPixelBuffer, at time: CFAbsoluteTime, mode: PulseScrubber.Mode) {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(pixelBuffer, []) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let address = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        let w = CVPixelBufferGetWidth(pixelBuffer), h = CVPixelBufferGetHeight(pixelBuffer)
        guard w >= Self.columns * 2, h >= Self.rows * 2 else { return }
        let base = address.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(pixelBuffer)

        measure(base, w, h, stride, time)
        let cover = mask.sampleDelta(at: time, mode: mode) * 255
        apply(base, w, h, stride, change.map { cover - $0 })
    }

    /// Adds this frame's colour change to every tile.
    private func measure(_ base: UnsafeMutablePointer<UInt8>, _ w: Int, _ h: Int, _ stride: Int, _ time: CFAbsoluteTime) {
        // About 100,000 samples a frame are plenty, whatever the size.
        let step = max(1, Int((Double(w * h) / 100_000).squareRoot().rounded(.up)))
        let sw = w / step, sh = h / step
        let elapsed = lastTime.map { time - $0 } ?? 0
        let fresh = size != (w, h) || elapsed <= 0 || elapsed > 0.5
        lastTime = time
        if fresh {
            size = (w, h)
            previous = [UInt8](repeating: 0, count: sw * sh * 3)
            change = [SIMD3<Float>](repeating: .zero, count: Self.columns * Self.rows)
        }
        var sums = [SIMD4<Int32>](repeating: .zero, count: Self.columns * Self.rows)
        previous.withUnsafeMutableBufferPointer { old in
            for sy in 0..<sh {
                let row = base + sy * step * stride
                let tileRow = sy * Self.rows / sh * Self.columns
                for sx in 0..<sw {
                    let p = row + sx * step * 4, o = (sy * sw + sx) * 3
                    let b = Int32(p[0]), g = Int32(p[1]), r = Int32(p[2])
                    let db = b - Int32(old[o]), dg = g - Int32(old[o + 1]), dr = r - Int32(old[o + 2])
                    old[o] = p[0]; old[o + 1] = p[1]; old[o + 2] = p[2]
                    if abs(db) <= Self.stillLimit, abs(dg) <= Self.stillLimit, abs(dr) <= Self.stillLimit,
                       PulseScrubber.skinWeight16(r: Int(r), g: Int(g), b: Int(b)) > 0 {
                        sums[tileRow + sx * Self.columns / sw] &+= SIMD4(dr, dg, db, 1)
                    }
                }
            }
        }
        if fresh { return }

        // The face as a whole, for tiles with little skin: they lean on it.
        let all = sums.reduce(SIMD4<Int32>.zero, &+)
        guard all.w > 50 else { change = change.map { $0 * 0.9 }; return }
        let whole = SIMD3<Float>(Float(all.x), Float(all.y), Float(all.z)) / Float(all.w)
        let keep = Float(exp(-2 * .pi * Self.forgetHz * elapsed)), lean: Float = 60
        for i in sums.indices {
            let s = sums[i]
            let step = (SIMD3<Float>(Float(s.x), Float(s.y), Float(s.z)) + whole * lean) / (Float(s.w) + lean)
            change[i] = simd_clamp(change[i] * keep + step, SIMD3(repeating: -Self.maxCorrection), SIMD3(repeating: Self.maxCorrection))
        }
    }

    /// Adds the tiles' deltas (8-bit steps), blended between tiles, to skin pixels. Whole numbers with
    /// running sums along each row: this touches every pixel of every frame.
    private func apply(_ base: UnsafeMutablePointer<UInt8>, _ w: Int, _ h: Int, _ stride: Int, _ delta: [SIMD3<Float>]) {
        let columns = Self.columns, rows = Self.rows
        // Between two tile centres the delta runs in a straight line; outside the last centres it is flat.
        let centres = (0..<columns).map { (2 * $0 + 1) * w / (2 * columns) }
        let edges = [0] + centres + [w]
        let frame = UnsafeSendable(base)
        // Bands of rows run on several cores.
        DispatchQueue.concurrentPerform(iterations: 4) { band in
            Self.dither.withUnsafeBufferPointer { dither in
                var tiles = [SIMD3<Float>](repeating: .zero, count: columns)
                for y in (band * h / 4)..<((band + 1) * h / 4) {
                    let f = max(0, min(Float(rows - 1), (Float(y) + 0.5) * Float(rows) / Float(h) - 0.5))
                    let j = min(rows - 2, Int(f)), v = f - Float(j)
                    // 10 bits for the fraction, 10 more for the running sum.
                    for i in 0..<columns { tiles[i] = (delta[j * columns + i] * (1 - v) + delta[(j + 1) * columns + i] * v) * 1_048_576 }
                    let row = frame.value + y * stride, dots = dither.baseAddress! + (y & 7) * 8
                    for part in 0...columns {
                        let from = edges[part], to = edges[part + 1]
                        if to <= from { continue }
                        let a = tiles[max(0, part - 1)], slope = (tiles[min(columns - 1, part)] - a) / Float(to - from)
                        var dr = Int(a.x), dg = Int(a.y), db = Int(a.z)
                        let sr = Int(slope.x), sg = Int(slope.y), sb = Int(slope.z)
                        for x in from..<to {
                            let p = row + x * 4
                            let b = Int(p[0]), g = Int(p[1]), r = Int(p[2])
                            let weight = PulseScrubber.skinWeight16(r: r, g: g, b: b)
                            if weight > 0 {
                                let dot = dots[x & 7]
                                p[0] = UInt8(truncatingIfNeeded: max(0, min(255, b + ((db >> 10) * weight + dot) >> 14)))
                                p[1] = UInt8(truncatingIfNeeded: max(0, min(255, g + ((dg >> 10) * weight + dot) >> 14)))
                                p[2] = UInt8(truncatingIfNeeded: max(0, min(255, r + ((dr >> 10) * weight + dot) >> 14)))
                            }
                            dr &+= sr; dg &+= sg; db &+= sb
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

    /// 8×8 ordered dither, so that changes far below one 8-bit step survive in the average.
    private static let dither: [Int] = (0..<64).map { i in
        let x = i & 7, y = i >> 3
        var v = 0
        for bit in 0..<3 {
            let a = (x >> bit) & 1, b = (y >> bit) & 1
            v |= ((a ^ b) << 1 | b) << (2 * (2 - bit))
        }
        return v * 256 + 128
    }
}
