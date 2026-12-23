import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import simd
@testable import SquelchCore
import XCTest

final class SquelchTests: XCTestCase {

    func testIdentitiesAreDisjointForCoexistence() {
        let s = SquelchIdentity.squelch
        let p = SquelchIdentity.podium
        XCTAssertNotEqual(s.appBundleID, p.appBundleID)
        XCTAssertNotEqual(s.cameraExtensionBundleID, p.cameraExtensionBundleID)
        XCTAssertNotEqual(s.cameraDeviceUUIDString, p.cameraDeviceUUIDString)
        XCTAssertNotEqual(s.micDeviceUID, p.micDeviceUID)
        XCTAssertNotEqual(s.micDriverBundleName, p.micDriverBundleName)
    }

    func testPulseScrubberHides118BPMAndSteersDecoy() {
        let scrubber = PulseScrubber(seed: 1337)
        let fps = 30.0
        let count = Int(fps * 20.0)
        let trueBPM = 118.0
        let trueHz = trueBPM / 60.0
        let baseRGB = SIMD3<Float>(0.76, 0.56, 0.44)
        let pulseHb = SIMD3<Float>(-0.15, 1.0, 0.25) * 0.0020

        var maskedGreen = [Double](repeating: 0, count: count)
        var maskedPOS = [Double](repeating: 0, count: count)
        var decoyGreen = [Double](repeating: 0, count: count)

        for i in 0..<count {
            let t = Double(i) / fps
            let orig = baseRGB + pulseHb * Float(sin(2.0 * .pi * trueHz * t))
            let w = PulseScrubber.skinWeight(r: orig.x, g: orig.y, b: orig.z)

            let m = orig + scrubber.sampleDelta(at: t, mode: .broadbandMask) * w
            maskedGreen[i] = Double(m.y)
            maskedPOS[i] = Double(m.y / baseRGB.y - m.z / baseRGB.z)

            let d = orig + scrubber.sampleDelta(at: t, mode: .steadyDecoy) * w
            decoyGreen[i] = Double(d.y)
        }

        XCTAssertGreaterThan(abs(dominantBPM(maskedGreen, fps: fps) - trueBPM), 5.0)
        XCTAssertGreaterThan(abs(dominantBPM(maskedPOS, fps: fps) - trueBPM), 5.0)
        XCTAssertEqual(dominantBPM(decoyGreen, fps: fps), 68.0, accuracy: 5.0)
    }

    func testMicDSPFilters16kHzAndGatesSilenceAndDucksKeystrokes() {
        let sr = 48_000.0

        // 1. Low-pass: 1 kHz passes, 16 kHz attenuated >24 dB.
        let lpf = MicPrivacyDSP(sampleRate: sr, keystrokeDucking: false, lowPass8kHz: true, hardNoiseGate: false)
        var s1k = (0..<4800).map { Float(0.5 * sin(2.0 * .pi * 1000.0 * Double($0) / sr)) }
        lpf.process(&s1k)
        let rms1k = sqrt(s1k.suffix(2400).reduce(0.0) { $0 + Double($1 * $1) } / 2400.0)
        XCTAssertGreaterThan(rms1k / (0.5 / sqrt(2.0)), 0.90)

        lpf.reset()
        var s16k = (0..<4800).map { Float(0.5 * sin(2.0 * .pi * 16_000.0 * Double($0) / sr)) }
        lpf.process(&s16k)
        let rms16k = sqrt(s16k.suffix(2400).reduce(0.0) { $0 + Double($1 * $1) } / 2400.0)
        XCTAssertLessThan(rms16k / (0.5 / sqrt(2.0)), 0.06)

        // 2. Hard noise gate: -55 dBFS quiet floor becomes exact 0.0.
        let gate = MicPrivacyDSP(sampleRate: sr, keystrokeDucking: false, lowPass8kHz: false, hardNoiseGate: true)
        var quiet = (0..<4800).map { Float(0.0018 * sin(2.0 * .pi * 400.0 * Double($0) / sr)) }
        gate.process(&quiet)
        XCTAssertTrue(quiet.suffix(2400).allSatisfy { $0 == 0.0 })

        // 3. Keystroke ducking: triggers clean exact silence during hold and recovers.
        let duck = MicPrivacyDSP(sampleRate: sr, keystrokeDucking: true, lowPass8kHz: false, hardNoiseGate: false)
        duck.triggerKeystroke()
        var voice = (0..<9600).map { Float(0.4 * sin(2.0 * .pi * 600.0 * Double($0) / sr)) }
        duck.process(&voice)
        let midHold = voice[1000..<2500]
        XCTAssertTrue(midHold.allSatisfy { $0 == 0.0 })
        XCTAssertFalse(voice.contains { $0.isNaN || $0.isInfinite })
    }

    /// The real-world order: the click is captured first, the key event arrives a block later.
    func testKeystrokeClickBeforeItsEventIsSilenced() {
        let sr = 48_000.0
        let block = 512
        let dsp = MicPrivacyDSP(sampleRate: sr, keystrokeDucking: true, lowPass8kHz: false, hardNoiseGate: false)
        // Quiet speech-like tone with a loud 15 ms click at 250 ms.
        let clickStart = Int(0.250 * sr), clickLen = Int(0.015 * sr)
        var input = (0..<Int(sr)).map { Float(0.05 * sin(2.0 * .pi * 300.0 * Double($0) / sr)) }
        for i in clickStart..<(clickStart + clickLen) { input[i] += 0.8 * (i % 2 == 0 ? 1 : -1) }
        var output: [Float] = []
        var fired = false
        var pos = 0
        while pos + block <= input.count {
            // The event reaches the app 20 ms after the click started.
            if !fired, pos >= clickStart + Int(0.020 * sr) { dsp.triggerKeystroke(); fired = true }
            var chunk = Array(input[pos..<(pos + block)])
            dsp.process(&chunk)
            output += chunk
            pos += block
        }
        XCTAssertTrue(fired)
        XCTAssertLessThan(output.map { abs($0) }.max() ?? 1, 0.06, "the click must not survive anywhere in the output")
        // Speech well away from the keystroke still passes.
        XCTAssertGreaterThan(output[30_000..<40_000].map { abs($0) }.max() ?? 0, 0.04)
    }

    /// Password entry: no key event ever arrives, and the mute lands 35 ms after the first click.
    func testPasswordEntryIsSilentAndForgetsTheDelayLine() {
        let sr = 48_000.0, block = 512
        let dsp = MicPrivacyDSP(sampleRate: sr, keystrokeDucking: true, lowPass8kHz: false, hardNoiseGate: false)
        // A faint tone throughout, loud clicks from 0.5 s to 1.5 s.
        var input = (0..<Int(3 * sr)).map { Float(0.05 * sin(2.0 * .pi * 300.0 * Double($0) / sr)) }
        for click in stride(from: 0.5, through: 1.5, by: 0.2) {
            let at = Int(click * sr)
            for i in at..<(at + 720) { input[i] += 0.8 * (i % 2 == 0 ? 1 : -1) }
        }
        var output: [Float] = [], pos = 0
        while pos + block <= input.count {
            dsp.passwordEntry = pos >= Int(0.535 * sr) && pos < Int(1.52 * sr)
            var chunk = Array(input[pos..<(pos + block)])
            dsp.process(&chunk)
            output += chunk
            pos += block
        }
        XCTAssertLessThan(output.map { abs($0) }.max() ?? 1, 0.06, "no click may survive, not even from the delay line")
        XCTAssertTrue(output[Int(0.56 * sr)..<Int(1.76 * sr)].allSatisfy { $0 == 0 }, "silent during entry and the tail")
        XCTAssertGreaterThan(output[Int(2.0 * sr)...].map { abs($0) }.max() ?? 0, 0.04, "speech comes back afterwards")
    }

    func testKeyDelayMeterCountsDelayAndAudioLead() {
        let m = KeyDelayMeter(url: nil)
        m.audioBlock(startingAt: 9) // no key pending: counts nothing
        m.keyPressed(at: 10, now: 10.012)
        m.keyPressed(at: 10.02, now: 10.031) // same block: the earlier key decides
        m.audioBlock(startingAt: 10.043)
        m.keyPressed(at: 20, now: 25)
        m.audioBlock(startingAt: 19.99) // audio from before the key: no lead
        XCTAssertEqual(m.eventDelayCounts[2], 2)
        XCTAssertEqual(m.eventDelayCounts.last, 1)
        XCTAssertEqual(m.audioLeadCounts[8], 1)
        XCTAssertEqual(m.audioLeadCounts[0], 1)
        XCTAssertEqual(m.audioLeadCounts.reduce(0, +), 2)
    }

    func testAudioOnlyOnsetDetectionRawVsProtectedMov() throws {
        let sr = 48_000.0
        let duration = 4.0
        let totalSamples = Int(sr * duration)
        let keyTimes = [0.50, 0.95, 1.38, 1.92, 2.40, 3.10]

        // Deterministic room noise + low-frequency voice + sharp broadband keycap clicks
        var rngState: UInt64 = 0x1234_5678_9ABC_DEF0
        func nextRand() -> Float {
            rngState = rngState &* 6364136223846793005 &+ 1442695040888963407
            let u = Double((rngState >> 33) & 0xFFFF_FFFF) / Double(0xFFFF_FFFF)
            return Float(u * 2.0 - 1.0)
        }

        var rawSamples = [Float](repeating: 0, count: totalSamples)
        for i in 0..<totalSamples {
            let t = Double(i) / sr
            let room = 0.0015 * nextRand()
            let voice = Float(0.03 * sin(2.0 * .pi * 220.0 * t) + 0.015 * sin(2.0 * .pi * 440.0 * t))
            rawSamples[i] = room + voice
        }

        for kt in keyTimes {
            let start = Int(kt * sr)
            let clickLen = Int(0.012 * sr) // 12 ms damped broadband transient
            for j in 0..<clickLen where start + j < totalSamples {
                let env = Float(exp(-Double(j) / (0.003 * sr)))
                let hi = Float(sin(2.0 * .pi * 4_200.0 * Double(j) / sr) + 0.6 * sin(2.0 * .pi * 8_900.0 * Double(j) / sr))
                rawSamples[start + j] += 0.25 * env * (0.5 * hi + 0.5 * nextRand())
            }
        }

        // Process identical stream through MicPrivacyDSP with realistic 20 ms key-event arrival lag
        let dsp = MicPrivacyDSP(sampleRate: sr, keystrokeDucking: true, lowPass8kHz: true, hardNoiseGate: true)
        let block = 512
        var protectedSamples: [Float] = []
        protectedSamples.reserveCapacity(totalSamples)
        var nextKeyIdx = 0
        var pos = 0
        while pos + block <= totalSamples {
            while nextKeyIdx < keyTimes.count && Double(pos) / sr >= keyTimes[nextKeyIdx] + 0.020 {
                dsp.triggerKeystroke()
                nextKeyIdx += 1
            }
            var chunk = Array(rawSamples[pos..<(pos + block)])
            dsp.process(&chunk)
            protectedSamples.append(contentsOf: chunk)
            pos += block
        }

        // Write both tracks to real .mov files on disk and run honest audio-only detection on the .mov files
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("squelch-stage1-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let rawURL = tmpDir.appendingPathComponent("raw-unprotected.mov")
        let protURL = tmpDir.appendingPathComponent("squelch-protected.mov")
        try writeMonoAudioMov(samples: rawSamples, sampleRate: sr, to: rawURL)
        try writeMonoAudioMov(samples: protectedSamples, sampleRate: sr, to: protURL)

        let rawOnsets = KeystrokeAudioAnalyzer.detectOnsets(inMovieAt: rawURL)
        let protOnsets = KeystrokeAudioAnalyzer.detectOnsets(inMovieAt: protURL)

        // Score against ground-truth logged events (simulating +15 ms OS event delivery offset)
        let logged = keyTimes.map { KeystrokeAudioAnalyzer.LoggedKeyEvent(timeSeconds: $0 + 0.015, character: "a", keyCode: 0) }
        let rawScore = KeystrokeAudioAnalyzer.score(detected: rawOnsets, against: logged)
        let protScore = KeystrokeAudioAnalyzer.score(detected: protOnsets, against: logged)

        XCTAssertEqual(rawScore.matchedKeystrokes, keyTimes.count, "All raw keystrokes should be detected from audio alone")
        XCTAssertTrue(rawScore.timingRecoverable)
        XCTAssertEqual(rawScore.summaryText, "6 of 6 keystrokes detectable, timing recoverable")
        XCTAssertEqual(protScore.matchedKeystrokes, 0, "Protected clip should hide all ducked keystrokes")
        XCTAssertFalse(protScore.timingRecoverable)
    }

    func testPreClickNoiseFilterRejectsSpeechBeforeClick() {
        let sr = 48_000.0
        let n = Int(0.250 * sr)
        let peakIdx = Int(0.100 * sr)

        // Clean buffer: tiny room noise + crisp click at peakIdx
        var clean = [Float](repeating: 0, count: n)
        for i in 0..<n { clean[i] = 0.0005 * sin(Float(i) * 0.03) }
        for j in 0..<Int(0.012 * sr) {
            let env = Float(exp(-Double(j) / (0.003 * sr)))
            clean[peakIdx + j] += 0.20 * env * Float(sin(2.0 * .pi * 3_500.0 * Double(j) / sr))
        }
        let cleanCheck = KeystrokeClassifier.evaluateClickCleanliness(samples: clean, peakIndex: peakIdx)
        XCTAssertTrue(cleanCheck.isClean, "Clean click should be accepted")

        // Noisy buffer: active speech (0.05 RMS) in the 50 ms before the click
        var noisy = clean
        let speechStart = peakIdx - Int(0.055 * sr)
        let speechEnd = peakIdx - Int(0.005 * sr)
        for i in speechStart..<speechEnd {
            noisy[i] += 0.07 * Float(sin(2.0 * .pi * 260.0 * Double(i) / sr))
        }
        let noisyCheck = KeystrokeClassifier.evaluateClickCleanliness(samples: noisy, peakIndex: peakIdx)
        XCTAssertFalse(noisyCheck.isClean, "Click with speech in the preceding 50 ms must be skipped")
    }

    func testLocalKeystrokeClassifierTrainsPersistsAndDecodesRawVsProtected() throws {
        let sr = 48_000.0
        // 6 distinct key spectral signatures (chassis thud + keycap resonance)
        let keySpecs: [(label: String, f1: Double, f2: Double, f3: Double, decayMs: Double)] = [
            ("a", 420, 2_200, 5_800, 3.0),
            ("s", 560, 2_900, 7_100, 3.4),
            ("d", 710, 3_600, 8_400, 2.7),
            ("f", 880, 4_300, 9_700, 3.8),
            ("1", 340, 5_100, 11_200, 2.5),
            ("9", 1_050, 6_000, 12_800, 4.1),
        ]

        var rngState: UInt64 = 0xCAFE_BABE_1234_5678
        func nextRand() -> Float {
            rngState = rngState &* 6364136223846793005 &+ 1442695040888963407
            let u = Double((rngState >> 33) & 0xFFFF_FFFF) / Double(0xFFFF_FFFF)
            return Float(u * 2.0 - 1.0)
        }

        func addKeyClick(to buf: inout [Float], at start: Int, spec: (label: String, f1: Double, f2: Double, f3: Double, decayMs: Double)) {
            let clickLen = Int(0.025 * sr)
            let tau = (spec.decayMs / 1000.0) * sr
            for j in 0..<clickLen where start + j < buf.count {
                let env = Float(exp(-Double(j) / tau))
                let t = Double(j) / sr
                let sig = 0.55 * sin(2.0 * .pi * spec.f1 * t)
                    + 0.45 * sin(2.0 * .pi * spec.f2 * t)
                    + 0.35 * sin(2.0 * .pi * spec.f3 * t)
                buf[start + j] += 0.22 * env * (Float(sig) + 0.12 * nextRand())
            }
        }

        // 1. Train classifier with 20 clean samples per key
        let trainer = KeystrokeClassifier()
        for spec in keySpecs {
            for _ in 0..<20 {
                var buf = (0..<Int(0.200 * sr)).map { _ in 0.0012 * nextRand() }
                let jitter = Int(nextRand() * 48.0) // ±1 ms natural variation
                let clickPos = Int(0.080 * sr) + jitter
                addKeyClick(to: &buf, at: clickPos, spec: spec)
                let peak = KeystrokeClassifier.refineClickPeak(in: buf, searchStart: clickPos - 120, searchEnd: clickPos + 600)
                trainer.addSample(label: spec.label, from: buf, peakIndex: peak, refitImmediately: false)
            }
        }
        trainer.refit()

        let readiness = trainer.readiness()
        XCTAssertEqual(readiness.calibratedTargetKeys, 6)
        XCTAssertEqual(readiness.totalSamples, 120)
        XCTAssertTrue(readiness.isUsable)

        // 2. Persist model to disk and reload into a fresh instance (no raw audio or text saved)
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("squelch-stage2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let modelURL = tmpDir.appendingPathComponent("keystroke-model.json")
        try trainer.save(to: modelURL)

        let reloaded = KeystrokeClassifier()
        XCTAssertTrue(reloaded.load(from: modelURL))
        XCTAssertEqual(reloaded.readiness(), readiness)

        // 3. Generate a fresh test clip typing "a1sdf9" -> raw-unprotected.mov vs squelch-protected.mov
        let sequence = ["a", "1", "s", "d", "f", "9"]
        let keyTimes = [0.45, 0.95, 1.45, 1.95, 2.45, 2.95]
        let totalSamples = Int(4.0 * sr)
        var rawSamples = (0..<totalSamples).map { _ in 0.0012 * nextRand() }
        for (label, kt) in zip(sequence, keyTimes) {
            let spec = keySpecs.first { $0.label == label }!
            addKeyClick(to: &rawSamples, at: Int(kt * sr), spec: spec)
        }

        let dsp = MicPrivacyDSP(sampleRate: sr, keystrokeDucking: true, lowPass8kHz: true, hardNoiseGate: true)
        let block = 512
        var protSamples: [Float] = []
        protSamples.reserveCapacity(totalSamples)
        var nextKeyIdx = 0
        var pos = 0
        while pos + block <= totalSamples {
            while nextKeyIdx < keyTimes.count && Double(pos) / sr >= keyTimes[nextKeyIdx] + 0.020 {
                dsp.triggerKeystroke()
                nextKeyIdx += 1
            }
            var chunk = Array(rawSamples[pos..<(pos + block)])
            dsp.process(&chunk)
            protSamples.append(contentsOf: chunk)
            pos += block
        }

        let rawURL = tmpDir.appendingPathComponent("raw-unprotected.mov")
        let protURL = tmpDir.appendingPathComponent("squelch-protected.mov")
        try writeMonoAudioMov(samples: rawSamples, sampleRate: sr, to: rawURL)
        try writeMonoAudioMov(samples: protSamples, sampleRate: sr, to: protURL)

        let rawPCM = try XCTUnwrap(KeystrokeAudioAnalyzer.readMonoPCM(from: rawURL))
        let protPCM = try XCTUnwrap(KeystrokeAudioAnalyzer.readMonoPCM(from: protURL))
        let rawOnsets = KeystrokeAudioAnalyzer.detectOnsets(samples: rawPCM.samples, sampleRate: rawPCM.sampleRate)
        let protOnsets = KeystrokeAudioAnalyzer.detectOnsets(samples: protPCM.samples, sampleRate: protPCM.sampleRate)

        let actualText = sequence.joined()
        let rawDecoded = reloaded.decode(samples: rawPCM.samples, onsets: rawOnsets, actualText: actualText)
        let protDecoded = reloaded.decode(samples: protPCM.samples, onsets: protOnsets, actualText: actualText)

        XCTAssertEqual(rawDecoded.decodedText, actualText, "Raw clip should decode typed text accurately")
        XCTAssertEqual(rawDecoded.characterAccuracyPercent ?? 0, 100.0, accuracy: 0.1)
        XCTAssertEqual(protDecoded.decodedText, "", "Protected clip should decode nothing")
        XCTAssertEqual(protDecoded.characterAccuracyPercent ?? 100, 0.0, accuracy: 0.1)
    }

    func testLLMRescorerFixesMultilingualWordsWithoutHallucinatingRepeats() {
        typealias C = KeystrokeLanguageModel.Candidate
        // 1. Noisy "sinooe worss" -> "simple words"
        let simpleWords: [[C]] = [
            [C(label: "s", logp: -0.4), C(label: "d", logp: -1.6)],
            [C(label: "i", logp: -0.5), C(label: "l", logp: -1.4)],
            [C(label: "n", logp: -0.8), C(label: "m", logp: -0.9)],
            [C(label: "o", logp: -0.8), C(label: "p", logp: -0.95)],
            [C(label: "o", logp: -0.85), C(label: "l", logp: -0.95)],
            [C(label: "e", logp: -0.4), C(label: "r", logp: -1.8)],
            [C(label: " ", logp: -0.2), C(label: "c", logp: -2.5)],
            [C(label: "w", logp: -0.5), C(label: "e", logp: -1.7)],
            [C(label: "o", logp: -0.6), C(label: "i", logp: -1.6)],
            [C(label: "r", logp: -0.5), C(label: "t", logp: -1.6)],
            [C(label: "s", logp: -0.8), C(label: "d", logp: -0.9)],
            [C(label: "s", logp: -0.4), C(label: "a", logp: -1.7)],
        ]
        XCTAssertEqual(KeystrokeLLMRescorer.rescore(onsetCandidates: simpleWords, useOnDeviceLLM: true), "simple words")

        // 2. Repeated "ddddd" must stay "ddddd" (zero hallucination)
        let ddddd = Array(repeating: [C(label: "d", logp: -0.3), C(label: "s", logp: -1.8), C(label: "f", logp: -2.2)], count: 5)
        XCTAssertEqual(KeystrokeLLMRescorer.rescore(onsetCandidates: ddddd, useOnDeviceLLM: true), "ddddd")
    }

    func testSelfLearnedLanguageModelUsesContextWithoutInventingText() {
        typealias C = KeystrokeLanguageModel.Candidate
        let lm = KeystrokeLanguageModel(inMemory: true)
        for _ in 0..<40 { for ch in "the cat sat " { lm.observe(String(ch)) } }
        // "t?e" where the sound slightly prefers "j" over "h", and "h" is far down the list.
        let clicks: [[C]] = [
            [C(label: "t", logp: -0.2), C(label: "r", logp: -2.0)],
            [C(label: "j", logp: -0.9), C(label: "n", logp: -1.2), C(label: "b", logp: -2.0), C(label: "g", logp: -2.2),
             C(label: "y", logp: -2.4), C(label: "u", logp: -2.6), C(label: "h", logp: -2.8)],
            [C(label: "e", logp: -0.2), C(label: "w", logp: -2.0)],
            [C(label: " ", logp: -0.1), C(label: "c", logp: -3.0)],
        ]
        XCTAssertEqual(lm.decode(clicks, letterWeight: 0.8, temperature: 1.5, beamWidth: 40).joined(), "the ")
        // A confident repeated key the model has never seen in a row stays what was heard.
        let ddddd = Array(repeating: [C(label: "d", logp: -0.01), C(label: "s", logp: -5.5), C(label: "e", logp: -6.5)], count: 5)
        XCTAssertEqual(lm.decode(ddddd, letterWeight: 0.8, temperature: 1.5, beamWidth: 40).joined(), "ddddd")
        // A blank model changes nothing.
        let blank = KeystrokeLanguageModel(inMemory: true)
        XCTAssertEqual(blank.decode(clicks, letterWeight: 0.8, temperature: 1.5, beamWidth: 40).joined(), "tje ")
    }

    /// Development benchmark on the labelled clicks from `--collect-clicks` (skipped when the file is absent):
    /// 5-fold accuracy of the shipped sound model, aligned on the loudest sample (before) and with the shipped
    /// onset alignment. Prints the numbers; asserts only that onset alignment is not worse.
    func testRecordedClickBenchmark() throws {
        let url = KeystrokeClassifier.defaultModelURL.deletingLastPathComponent().appendingPathComponent("dev-clicks.bin")
        guard let data = try? Data(contentsOf: url) else { throw XCTSkip("no dev-clicks.bin") }
        let win = 12_480, rec = 5 + win * 2
        let n = data.count / rec
        guard n >= 200 else { throw XCTSkip("too few clicks") }
        var labels: [String] = []
        var windows: [[Float]] = []
        data.withUnsafeBytes { raw in
            for i in 0..<n {
                let base = i * rec
                labels.append(String(UnicodeScalar(raw[base])))
                var w = [Float](repeating: 0, count: win)
                for j in 0..<win {
                    let lo = UInt16(raw[base + 5 + 2 * j]), hi = UInt16(raw[base + 6 + 2 * j])
                    w[j] = Float(Int16(bitPattern: lo | (hi << 8))) / 32767
                }
                windows.append(w)
            }
        }
        let sr = KeystrokeClassifier.sampleRate
        let keyDown = win - Int(0.115 * sr)
        let lo = keyDown - Int(0.022 * sr), hi = keyDown + Int(0.025 * sr)
        func loudest(_ w: [Float]) -> Int {
            let hp = KeystrokeAudioAnalyzer.highPassFilter(Array(w[lo..<hi]), sampleRate: sr, cutoffHz: 1_500)
            return lo + (hp.indices.max { abs(hp[$0]) < abs(hp[$1]) } ?? 0)
        }
        var seen: [String: Int] = [:]
        let fold = labels.map { l -> Int in seen[l, default: 0] += 1; return seen[l]! % 5 }
        func run(_ peaks: [Int]) -> (all: Double, clean: Double, top3: Double) {
            var hit = 0, hit3 = 0, cleanHit = 0, cleanN = 0
            for k in 0..<5 {
                let c = KeystrokeClassifier()
                for i in 0..<n where fold[i] != k {
                    guard KeystrokeClassifier.evaluateClickCleanliness(samples: windows[i], peakIndex: peaks[i]).isClean else { continue }
                    c.addSample(label: labels[i], from: windows[i], peakIndex: peaks[i], refitImmediately: false)
                }
                c.refit()
                for i in 0..<n where fold[i] == k {
                    let cands = c.candidates(slice: KeystrokeClassifier.extractSlice(from: windows[i], around: peaks[i]), k: 3, temperature: 1)
                    let ok = cands.first?.label == labels[i]
                    if ok { hit += 1 }
                    if cands.contains(where: { $0.label == labels[i] }) { hit3 += 1 }
                    if KeystrokeClassifier.evaluateClickCleanliness(samples: windows[i], peakIndex: peaks[i]).isClean {
                        cleanN += 1
                        if ok { cleanHit += 1 }
                    }
                }
            }
            return (100 * Double(hit) / Double(n), 100 * Double(cleanHit) / Double(max(1, cleanN)), 100 * Double(hit3) / Double(n))
        }
        let before = run(windows.map(loudest))
        let after = run(windows.map { KeystrokeClassifier.refineClickPeak(in: $0, searchStart: lo, searchEnd: hi) })
        print(String(format: "BENCH %d clicks  loudest-sample: all %.1f%% clean %.1f%% top3 %.1f%%  |  onset: all %.1f%% clean %.1f%% top3 %.1f%%",
                     n, before.all, before.clean, before.top3, after.all, after.clean, after.top3))
        XCTAssertGreaterThanOrEqual(after.all, before.all - 1.0)
    }

    /// A saved model from an earlier sitting keeps working when loaded, but counts for little, so a key
    /// that sounds different today is relearned from a few presses.
    func testModelFromEarlierSittingIsShrunkOnLoad() throws {
        let sr = KeystrokeClassifier.sampleRate
        var seed: UInt64 = 7
        func rnd() -> Float { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Float(Int64(bitPattern: seed >> 33) % 2001 - 1000) / 1000 }
        func click(_ hz: [Double]) -> (buf: [Float], peak: Int) {
            var buf = (0..<Int(0.2 * sr)).map { _ in 0.0008 * rnd() }
            let at = Int(0.08 * sr)
            for i in 0..<Int(0.03 * sr) {
                let t = Double(i) / sr
                let env = exp(-t / 0.006) * Double(1 + 0.15 * rnd())
                buf[at + i] += Float(hz.reduce(0) { $0 + sin(2 * .pi * $1 * t) } * env * 0.05)
            }
            return (buf, KeystrokeClassifier.refineClickPeak(in: buf, searchStart: at - 200, searchEnd: at + 600))
        }
        func top(_ c: KeystrokeClassifier, _ hz: [Double]) -> String? {
            let k = click(hz)
            return c.predict(slice: KeystrokeClassifier.extractSlice(from: k.buf, around: k.peak))?.label
        }
        let a: [Double] = [900, 3200], b: [Double] = [1700, 5200], aToday: [Double] = [2400, 7000]
        let old = KeystrokeClassifier()
        for _ in 0..<60 {
            let ka = click(a); old.addSample(label: "a", from: ka.buf, peakIndex: ka.peak, refitImmediately: false)
            let kb = click(b); old.addSample(label: "b", from: kb.buf, peakIndex: kb.peak, refitImmediately: false)
        }
        old.refit()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("squelch-sitting-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try old.save(to: url)
        // Make the file look a day old.
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        json["lastSampleAt"] = Date().timeIntervalSince1970 - 86_400
        try JSONSerialization.data(withJSONObject: json).write(to: url)

        let today = KeystrokeClassifier()
        XCTAssertTrue(today.load(from: url))
        XCTAssertEqual(today.readiness().totalSamples, 120, "lifetime counts stay")
        XCTAssertEqual(top(today, a), "a", "the old model still works after shrinking")
        XCTAssertEqual(top(today, b), "b")
        for _ in 0..<12 {
            let k = click(aToday); today.addSample(label: "a", from: k.buf, peakIndex: k.peak, refitImmediately: false)
            let kb = click(b); today.addSample(label: "b", from: kb.buf, peakIndex: kb.peak, refitImmediately: false)
        }
        today.refit()
        XCTAssertEqual(top(today, aToday), "a", "twelve presses of today's sound outweigh sixty of yesterday's")
        XCTAssertEqual(top(today, b), "b")
    }

    func testWordDecoderReadsWordsAndCarefulKeepsWhatIsNotAWord() {
        typealias C = KeystrokeLanguageModel.Candidate
        /// Every letter, the space and a digit as candidates, spread like a real click the sound model gets
        /// right (measured: first to second choice 3.9 nats at the median, fifth choice at -6.5).
        func click(_ heard: String, _ also: String = "") -> [C] {
            var c: [C] = []
            for ch in "abcdefghijklmnopqrstuvwxyz 1" {
                let l = String(ch)
                c.append(C(label: l, logp: l == heard ? -0.1 : (l == also ? -2.5 : -7.0)))
            }
            return c.sorted { $0.logp > $1.logp }
        }
        let d = KeystrokeWordDecoder.shared
        // Heard "sinple worss ", with the right letters second: becomes "simple words ".
        let line = [click("s"), click("i"), click("n", "m"), click("p"), click("l"), click("e"), click(" "),
                    click("w"), click("o"), click("r"), click("s", "d"), click("s"), click(" ")]
        XCTAssertEqual(d.decode(line, strength: .strong).joined(), "simple words ")
        XCTAssertEqual(d.decode(line, strength: .careful).joined(), "simple words ")
        // Not words: the careful setting keeps what was heard.
        XCTAssertEqual(d.decode(Array(repeating: click("d"), count: 6), strength: .careful).joined(), "dddddd")
        XCTAssertEqual(d.decode(Array(repeating: click("1"), count: 6), strength: .careful).joined(), "111111")
        XCTAssertEqual(d.decode([click("x"), click("q"), click("z"), click("k"), click(" ")], strength: .careful).joined(), "xqzk ")
        // An unfinished last word is read as the beginning of a word: "simpl" from "sinpl".
        XCTAssertEqual(d.decode([click(" "), click("s"), click("i"), click("n", "m"), click("p"), click("l")], strength: .strong).joined(), " simpl")
        // A click without candidates keeps its place.
        XCTAssertEqual(d.decode([click("t"), click("h"), click("e"), [], click("a")]).count, 5)
    }

    private func writeMonoAudioMov(samples: [Float], sampleRate: Double, to url: URL) throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)

        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var fmt: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &fmt)
        guard let fmt else { XCTFail("Could not create audio format description"); return }

        let chunkSize = 4096
        var offset = 0
        while offset < samples.count {
            while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.002) }
            let n = min(chunkSize, samples.count - offset)
            let slice = Array(samples[offset..<(offset + n)])
            let byteLen = n * MemoryLayout<Float>.size
            var block: CMBlockBuffer?
            CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: byteLen, blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0, dataLength: byteLen, flags: 0, blockBufferOut: &block)
            slice.withUnsafeBytes { raw in
                _ = CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block!, offsetIntoDestination: 0, dataLength: byteLen)
            }
            var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate)), presentationTimeStamp: CMTime(value: CMTimeValue(offset), timescale: CMTimeScale(sampleRate)), decodeTimeStamp: .invalid)
            var sb: CMSampleBuffer?
            CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: block, dataReady: true, makeDataReadyCallback: nil, refcon: nil, formatDescription: fmt, sampleCount: n, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sb)
            if let sb { input.append(sb) }
            offset += n
        }

        input.markAsFinished()
        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting { sem.signal() }
        sem.wait()
    }

    private func dominantBPM(_ signal: [Double], fps: Double) -> Double {
        let n = signal.count
        let mean = signal.reduce(0, +) / Double(n)
        let centered = signal.map { $0 - mean }
        var bestBPM = 0.0
        var bestPower = -1.0
        for bpmInt in 45...195 {
            let freq = Double(bpmInt) / 60.0
            var re = 0.0, im = 0.0
            for i in 0..<n {
                let w = 0.5 * (1.0 - cos(2.0 * .pi * Double(i) / Double(n - 1)))
                let x = centered[i] * w
                let a = 2.0 * .pi * freq * Double(i) / fps
                re += x * cos(a); im -= x * sin(a)
            }
            let p = re * re + im * im
            if p > bestPower { bestPower = p; bestBPM = Double(bpmInt) }
        }
        return bestBPM
    }

    func testMouseClickDuckingSilencesMechanicalClickAndSparesSilentTrackpadSpeech() {
        let sr = 48_000.0
        let blockSize = 512
        let totalSamples = Int(sr * 1.0)
        let clickAt = Int(sr * 0.40)
        let eventAt = clickAt + Int(sr * 0.015) // HID mouse event arrives 15 ms after physical snap

        func makeSpeechWithClick(includeMechanicalSnap: Bool) -> [Float] {
            (0..<totalSamples).map { i in
                let t = Double(i) / sr
                let speech = 0.09 * sin(2 * .pi * 215 * t)
                    + 0.05 * sin(2 * .pi * 530 * t + 0.4)
                    + 0.02 * sin(2 * .pi * 1_180 * t + 1.1)
                var snap = 0.0
                if includeMechanicalSnap, i >= clickAt, i < clickAt + Int(0.004 * sr) {
                    let dt = Double(i - clickAt) / sr
                    snap = 0.06 * exp(-dt / 0.0009) * (sin(2 * .pi * 4_600 * dt) + 0.7 * sin(2 * .pi * 7_100 * dt))
                }
                return Float(speech + snap)
            }
        }

        func runDSP(_ input: [Float], fireMouse: Bool) -> [Float] {
            let dsp = MicPrivacyDSP(
                sampleRate: sr,
                keystrokeDucking: false,
                mouseClickDucking: true,
                lowPass8kHz: true,
                hardNoiseGate: false,
                enfScrub: false
            )
            var out: [Float] = []
            var pos = 0
            var fired = false
            while pos < input.count {
                let end = min(input.count, pos + blockSize)
                if fireMouse, !fired, end >= eventAt {
                    dsp.triggerMouseClick()
                    fired = true
                }
                var chunk = Array(input[pos..<end])
                dsp.process(&chunk, channels: 1)
                out.append(contentsOf: chunk)
                pos = end
            }
            return out
        }

        let delay = Int(MicPrivacyDSP.lookAheadSeconds * sr)

        // 1. Silent trackpad tap during continuous speech: must NOT cut a hole in speech.
        let speechOnly = makeSpeechWithClick(includeMechanicalSnap: false)
        let baselineOut = runDSP(speechOnly, fireMouse: false)
        let trackpadOut = runDSP(speechOnly, fireMouse: true)
        let maxVoiceDiff = zip(baselineOut, trackpadOut).map { abs($0 - $1) }.max() ?? 1.0
        XCTAssertEqual(maxVoiceDiff, 0.0, accuracy: 1e-6, "Silent trackpad click during speech must not duck voice")

        // 2. Mechanical mouse click during speech: sharp transient must be ducked inside look-ahead window.
        let speechWithClick = makeSpeechWithClick(includeMechanicalSnap: true)
        let duckedOut = runDSP(speechWithClick, fireMouse: true)
        let outClickIdx = clickAt + delay
        let clickWindow = duckedOut[outClickIdx..<(outClickIdx + Int(0.004 * sr))]
        let peakAtClick = clickWindow.map { abs($0) }.max() ?? 1.0
        XCTAssertEqual(peakAtClick, 0.0, accuracy: 1e-5, "Mechanical mouse click transient should be ducked to silence")
    }
}
