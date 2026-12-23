import CoreVideo
import Foundation
import simd
@testable import SquelchCore
import XCTest

final class PulseFilterTests: XCTestCase {
    private let width = 160, height = 90, fps = 30.0

    private func makeBuffer() throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &pb)
        return try XCTUnwrap(pb)
    }

    /// Left half skin with a pulse and camera noise, right half a blue wall.
    private func fill(_ pb: CVPixelBuffer, pulse: Float, rng: inout SystemRandomNumberGenerator) {
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        let base = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(pb)
        let skin = SIMD3<Float>(190, 140, 112) + SIMD3(0.33, 0.77, 0.53) * pulse
        for y in 0..<height {
            for x in 0..<width {
                let p = base + y * stride + x * 4
                let bits = rng.next()
                func noise(_ shift: UInt64) -> Float { Float((bits >> shift) & 255) / 64 - 2 }
                if x < width / 2 {
                    p[0] = UInt8(skin.z + noise(0) + 0.5); p[1] = UInt8(skin.y + noise(8) + 0.5); p[2] = UInt8(skin.x + noise(16) + 0.5)
                } else { p[0] = 140; p[1] = 90; p[2] = 60 }
                p[3] = 255
            }
        }
    }

    private func skinMean(_ pb: CVPixelBuffer) -> SIMD3<Double> {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let base = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(pb)
        var sum = SIMD3<Double>.zero
        for y in 0..<height { for x in 0..<(width / 2 - 8) {
            let p = base + y * stride + x * 4
            sum += SIMD3(Double(p[2]), Double(p[1]), Double(p[0]))
        } }
        return sum / Double(height * (width / 2 - 8))
    }

    /// Share of the channels' power at the pulse, for one mix of the colours.
    private func strength(_ frames: [SIMD3<Double>], _ mix: SIMD3<Double>, hz: Double) -> Double {
        let x = frames.map { simd_dot($0, mix) }, mean = x.reduce(0, +) / Double(x.count)
        var c = 0.0, s = 0.0
        for (i, v) in x.enumerated() {
            let a = 2 * .pi * hz * Double(i) / fps, w = 0.5 - 0.5 * cos(2 * .pi * Double(i) / Double(x.count - 1))
            c += (v - mean) * w * cos(a); s += (v - mean) * w * sin(a)
        }
        return (c * c + s * s).squareRoot() * 4 / Double(x.count)
    }

    /// The mix in which the first version's two mask colours cancelled out showed the pulse unharmed.
    func testPulseIsTakenOutNotOnlyCovered() throws {
        let mix = simd_normalize(simd_cross(SIMD3<Double>(-0.22, 1.0, -0.45), SIMD3<Double>(0.55, -0.25, 0.40)))
        let filter = PulseFilter(mask: PulseScrubber(seed: 7)), pb = try makeBuffer(), hz = 1.4
        let quiet = PulseScrubber(seed: 7)
        var rng = SystemRandomNumberGenerator()
        var before: [SIMD3<Double>] = [], left: [SIMD3<Double>] = []
        for i in 0..<600 {
            let t = Double(i) / fps
            fill(pb, pulse: 0.8 * Float(sin(2 * .pi * hz * t)), rng: &rng)
            before.append(skinMean(pb))
            filter.process(pb, at: t + 1, mode: .broadbandMask)
            // What remains of the pulse once the mask, known here, is taken off again.
            left.append(skinMean(pb) - SIMD3<Double>(quiet.sampleDelta(at: t + 1, mode: .broadbandMask)) * 255)
        }
        for m in [mix, SIMD3(0, 1, 0)] {
            XCTAssertLessThan(strength(left, m, hz: hz), 0.25 * strength(before, m, hz: hz))
        }
    }

    func testNoColourMixCancelsTheMask() {
        let mask = PulseScrubber(seed: 3)
        let frames = (0..<900).map { SIMD3<Double>(mask.sampleDelta(at: Double($0) / fps, mode: .broadbandMask)) * 255 }
        var m = simd_double3x3(0)
        for f in frames { m = m + simd_double3x3(f * f.x, f * f.y, f * f.z) }
        m = m * (1 / Double(frames.count))
        // The weakest direction of the mask: the smallest eigenvalue, by inverse iteration.
        var v = simd_normalize(SIMD3<Double>(1, 0.7, 0.3))
        for _ in 0..<50 { v = simd_normalize(m.inverse * v) }
        XCTAssertGreaterThan(simd_dot(v, m * v).squareRoot(), 0.15, "8-bit steps")
    }

    func testOnlySkinChangesAndCorrectionStaysSmall() throws {
        let filter = PulseFilter(), pb = try makeBuffer()
        var rng = SystemRandomNumberGenerator()
        for i in 0..<200 {
            // A slow, strong light change must not build up.
            fill(pb, pulse: Float(i) * 0.1, rng: &rng)
            let before = skinMean(pb)
            filter.process(pb, at: Double(i) / fps + 1, mode: .broadbandMask)
            XCTAssertLessThan(simd_reduce_max(simd_abs(skinMean(pb) - before)), 6.5)
            CVPixelBufferLockBaseAddress(pb, .readOnly)
            let p = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self) + (width - 1) * 4
            XCTAssertEqual([p[0], p[1], p[2]], [140, 90, 60])
            CVPixelBufferUnlockBaseAddress(pb, .readOnly)
        }
    }
}
