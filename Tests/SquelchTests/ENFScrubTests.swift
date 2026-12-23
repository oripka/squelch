import CoreVideo
import Foundation
@testable import SquelchCore
import XCTest

final class ENFScrubTests: XCTestCase {
    /// Verifies that 50 Hz (49.987 Hz + 100/200 Hz harmonics) and 60 Hz (60.02 Hz + 120/240 Hz harmonics)
    /// mains hum under continuous speech is detected in raw audio and wiped by `MicPrivacyDSP`, while voice passes.
    func testAudioENFScrubRemoves50And60HzHarmonicsWhilePreservingVoice() throws {
        let sr = 48_000.0
        let seconds = 8.0
        let count = Int(sr * seconds)

        for gridHz in [49.9875, 60.018] {
            var state: UInt64 = gridHz < 55 ? 0x1234_5678 : 0x8765_4321
            func noise() -> Float {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return Float(Double(state >> 33) / Double(UInt32.max >> 1) - 1.0)
            }

            var raw = [Float](repeating: 0, count: count)
            for i in 0..<count {
                let t = Double(i) / sr
                // Speech-band carrier (above gate threshold) + room noise + realistic 1f/2f/4f mains hum
                let voice = 0.06 * sin(2 * .pi * 235.0 * t) + 0.04 * sin(2 * .pi * 610.0 * t)
                let hum = 0.0025 * sin(2 * .pi * gridHz * t)
                    + 0.0040 * sin(2 * .pi * (2 * gridHz) * t + 0.7)
                    + 0.0055 * sin(2 * .pi * (4 * gridHz) * t + 1.3)
                raw[i] = Float(voice + hum) + noise() * 0.0018
            }

            let rawENF = ENFAnalyzer.analyzeAudio(samples: raw, sampleRate: sr)
            XCTAssertTrue(rawENF.detected, "Expected raw ENF to be detected for \(gridHz) Hz")
            let measuredGrid = try XCTUnwrap(rawENF.gridHz)
            XCTAssertEqual(measuredGrid, gridHz, accuracy: 0.05)

            // Noise gate disabled so the ENF scrubber itself must remove the hum under continuous speech
            let dsp = MicPrivacyDSP(
                sampleRate: sr,
                keystrokeDucking: false,
                lowPass8kHz: true,
                hardNoiseGate: false,
                enfScrub: true
            )
            var protected = raw
            dsp.process(&protected, channels: 1)

            // Skip the initial 1.5s high-Q notch settle transient, as in steady-state streaming
            let steady = Array(protected.dropFirst(Int(sr * 1.5)))
            let protENF = ENFAnalyzer.analyzeAudio(samples: steady, sampleRate: sr)
            XCTAssertFalse(protENF.detected, "Protected audio still leaked ENF (\(protENF.snrDB) dB) for \(gridHz) Hz")
            XCTAssertLessThan(protENF.snrDB, rawENF.snrDB - 30.0)

            // Verify voice energy at 235 Hz & 610 Hz survives intact
            let rawRMS = (raw.suffix(count / 2).reduce(0.0) { $0 + Double($1 * $1) } / Double(count / 2)).squareRoot()
            let protRMS = (steady.suffix(steady.count / 2).reduce(0.0) { $0 + Double($1 * $1) } / Double(steady.count / 2)).squareRoot()
            XCTAssertGreaterThan(protRMS, rawRMS * 0.85, "Speech carrier should pass unharmed")
        }
    }

    /// Even on an un-notched 7th harmonic (350 Hz), the sub-millisecond clock-wander breaks correlation
    /// against the true second-by-second power-grid drift curve.
    func testDopplerWanderScramblesHigherHarmonicGridDrift() {
        let sr = 48_000.0
        let seconds = 24.0
        let count = Int(sr * seconds)
        var phase = 0.0
        var raw = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let t = Double(i) / sr
            // Realistic ±25 mHz grid drift around 50 Hz -> ±175 mHz at 7th harmonic (350 Hz)
            let instGrid = 50.0 + 0.025 * sin(2 * .pi * 0.07 * t + 0.4)
            phase += 2 * .pi * (7.0 * instGrid) / sr
            raw[i] = Float(0.03 * sin(phase) + 0.05 * sin(2 * .pi * 520.0 * t))
        }

        let rawTrace = ENFAnalyzer.trackAudioFrequency(samples: raw, sampleRate: sr, nominalHarmonicHz: 350.0)
        let dsp = MicPrivacyDSP(sampleRate: sr, keystrokeDucking: false, lowPass8kHz: false, hardNoiseGate: false, enfScrub: true)
        var scrubbed = raw
        dsp.process(&scrubbed, channels: 1)
        let scrubbedTrace = ENFAnalyzer.trackAudioFrequency(samples: scrubbed, sampleRate: sr, nominalHarmonicHz: 350.0)

        XCTAssertEqual(rawTrace.count, scrubbedTrace.count)
        let maxDeviation = zip(rawTrace, scrubbedTrace).map { abs($0 - $1) }.max() ?? 0
        XCTAssertGreaterThan(maxDeviation, 0.04, "Clock wander should warp un-notched 350 Hz harmonic by >40 mHz")
    }

    /// Verifies that 100 Hz rolling-shutter AC light flicker is dampened/masked by `LightFlickerFilter`
    /// while remaining strictly achromatic (`dR == dG == dB`) so skin chrominance rPPG is untouched.
    func testVideoLightFlickerFilterSuppresses100HzRollingShutterAndStaysAchromatic() throws {
        let w = 160, h = 90, fps = 30.0, nf = 240
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, nil, &pb)
        let buf = try XCTUnwrap(pb)

        let filter = LightFlickerFilter(seed: 42)
        var rawProfiles: [[Double]] = []
        var protProfiles: [[Double]] = []
        var times: [Double] = []
        let bands = 36

        func rowProfile(_ buffer: CVPixelBuffer) -> [Double] {
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
            let bpr = CVPixelBufferGetBytesPerRow(buffer)
            return (0..<bands).map { b in
                let y = (2 * b + 1) * h / (2 * bands)
                let row = base + y * bpr
                var s = 0
                for x in 0..<w {
                    let p = row + x * 4
                    s += (29 * Int(p[0]) + 150 * Int(p[1]) + 77 * Int(p[2])) >> 8
                }
                return Double(s) / Double(w)
            }
        }

        for f in 0..<nf {
            let t = Double(f) / fps
            times.append(t)
            CVPixelBufferLockBaseAddress(buf, [])
            let base = CVPixelBufferGetBaseAddress(buf)!.assumingMemoryBound(to: UInt8.self)
            let bpr = CVPixelBufferGetBytesPerRow(buf)
            for y in 0..<h {
                let tRow = t + 0.72 * (1.0 / fps) * (Double(y) / Double(h))
                // 99.98 Hz (2 * 49.99 Hz) indoor lamp rolling-shutter wave of ±1.1 gray levels
                let wave = 1.1 * sin(2 * .pi * 99.98 * tRow)
                let row = base + y * bpr
                for x in 0..<w {
                    let p = row + x * 4
                    let dither = Double(((x * 17 + y * 31 + f * 7) & 15)) / 16.0 - 0.5
                    let delta = Int((wave + dither).rounded())
                    p[0] = UInt8(clamping: 150 + delta)
                    p[1] = UInt8(clamping: 175 + delta)
                    p[2] = UInt8(clamping: 195 + delta)
                    p[3] = 255
                }
            }
            CVPixelBufferUnlockBaseAddress(buf, [])

            rawProfiles.append(rowProfile(buf))
            filter.process(buf, at: t + 1.0)
            protProfiles.append(rowProfile(buf))

            if f == 120 {
                // Strictly achromatic check: R - G and G - B differences must equal the original (20 and 25) everywhere
                CVPixelBufferLockBaseAddress(buf, .readOnly)
                let checkBase = CVPixelBufferGetBaseAddress(buf)!.assumingMemoryBound(to: UInt8.self)
                for y in [5, 30, 60, 85] {
                    for x in [10, 80, 145] {
                        let p = checkBase + y * bpr + x * 4
                        XCTAssertEqual(Int(p[2]) - Int(p[1]), 20)
                        XCTAssertEqual(Int(p[1]) - Int(p[0]), 25)
                    }
                }
                CVPixelBufferUnlockBaseAddress(buf, .readOnly)
            }
        }

        let rawRes = ENFAnalyzer.analyzeRowProfiles(frames: rawProfiles, times: times)
        let protRes = ENFAnalyzer.analyzeRowProfiles(frames: protProfiles, times: times)
        XCTAssertTrue(rawRes.detected, "Expected raw 100 Hz rolling-shutter flicker to be detected (\(rawRes.snrDB) dB)")
        XCTAssertLessThan(protRes.snrDB, rawRes.snrDB - 8.0, "LightFlickerFilter must drop coherent narrowband ENF SNR")
    }
}
