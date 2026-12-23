import Accelerate
import AVFoundation
import Foundation

/// Honest, audio-only keystroke onset detector and scorer.
///
/// Detection operates strictly on PCM audio samples (never consulting logged key timestamps).
/// Scoring compares the audio-only detections against ground-truth logged key-down timestamps
/// purely for display and defense benchmarking.
public enum KeystrokeAudioAnalyzer {

    /// A single keystroke onset detected purely from audio.
    public struct DetectedOnset: Sendable, Equatable {
        /// Time offset in seconds from the start of the audio track.
        public let timeSeconds: Double
        /// Sample index of the refined onset peak in the PCM buffer.
        public let sampleIndex: Int
        /// Peak absolute amplitude in the high-passed signal around the onset.
        public let peakAmplitude: Float
        /// Estimated signal-to-local-floor ratio in dB.
        public let snrDB: Double

        public init(timeSeconds: Double, sampleIndex: Int, peakAmplitude: Float, snrDB: Double) {
            self.timeSeconds = timeSeconds
            self.sampleIndex = sampleIndex
            self.peakAmplitude = peakAmplitude
            self.snrDB = snrDB
        }
    }

    /// Ground-truth key-down event recorded in memory during a test run.
    /// Used only after audio-only detection to score detectability and accuracy.
    public struct LoggedKeyEvent: Sendable, Equatable {
        /// Time offset in seconds relative to the start of the audio track.
        public let timeSeconds: Double
        /// Normalized single-character label (e.g. "a", "1", " "), if printable.
        public let character: String?
        /// Hardware virtual key code.
        public let keyCode: UInt16

        public init(timeSeconds: Double, character: String? = nil, keyCode: UInt16 = 0) {
            self.timeSeconds = timeSeconds
            self.character = character
            self.keyCode = keyCode
        }
    }

    /// Result of scoring audio-only onsets against ground-truth logged key events.
    public struct DetectionScore: Sendable, Equatable {
        /// Total ground-truth keydowns logged during the clip.
        public let loggedKeystrokes: Int
        /// Total onsets detected purely from the audio track.
        public let detectedOnsets: Int
        /// Number of logged keydowns matched by a distinct audio-only onset.
        public let matchedKeystrokes: Int
        /// Mean absolute timing error (ms) across matched keystrokes, if any.
        public let meanTimingErrorMs: Double?
        /// Pairs of (loggedIndex, onsetIndex) produced by 1-to-1 matching.
        public let matchedPairs: [(loggedIndex: Int, onsetIndex: Int)]

        public static func == (lhs: DetectionScore, rhs: DetectionScore) -> Bool {
            lhs.loggedKeystrokes == rhs.loggedKeystrokes
                && lhs.detectedOnsets == rhs.detectedOnsets
                && lhs.matchedKeystrokes == rhs.matchedKeystrokes
                && lhs.meanTimingErrorMs == rhs.meanTimingErrorMs
                && lhs.matchedPairs.count == rhs.matchedPairs.count
                && zip(lhs.matchedPairs, rhs.matchedPairs).allSatisfy { $0.loggedIndex == $1.loggedIndex && $0.onsetIndex == $1.onsetIndex }
        }

        /// True when enough keystrokes are detectable to recover typing cadence/timing.
        public var timingRecoverable: Bool {
            guard loggedKeystrokes > 0 else { return false }
            if loggedKeystrokes == 1 { return matchedKeystrokes == 1 }
            return matchedKeystrokes >= 2
        }

        /// Concise user-facing summary string.
        public var summaryText: String {
            guard loggedKeystrokes > 0 else { return "None typed" }
            if timingRecoverable {
                return "\(matchedKeystrokes) of \(loggedKeystrokes) keystrokes detectable, timing recoverable"
            }
            return "\(matchedKeystrokes) of \(loggedKeystrokes) keystrokes detectable"
        }
    }

    // MARK: - Audio Track Extraction

    /// Reads the mono Float32 PCM audio track directly from a `.mov` (or audio) file on disk.
    public static func readMonoPCM(from url: URL, targetSampleRate: Double = 48_000) -> (samples: [Float], sampleRate: Double)? {
        let asset = AVURLAsset(url: url)
        let semaphore = DispatchSemaphore(value: 0)
        var loadedTrack: AVAssetTrack?
        Task {
            loadedTrack = try? await asset.loadTracks(withMediaType: .audio).first
            semaphore.signal()
        }
        semaphore.wait()

        guard let track = loadedTrack,
              let reader = try? AVAssetReader(asset: asset) else {
            return nil
        }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: targetSampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }

        var samples: [Float] = []
        samples.reserveCapacity(Int(targetSampleRate * 11.0))

        while reader.status == .reading {
            guard let sb = output.copyNextSampleBuffer() else { break }
            guard let block = CMSampleBufferGetDataBuffer(sb) else { continue }
            var totalLen = 0
            var dataPtr: UnsafeMutablePointer<Int8>?
            guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &totalLen, dataPointerOut: &dataPtr) == kCMBlockBufferNoErr,
                  let dataPtr, totalLen >= MemoryLayout<Float>.size else { continue }
            let count = totalLen / MemoryLayout<Float>.size
            let oldCount = samples.count
            samples.append(contentsOf: repeatElement(Float(0), count: count))
            samples.withUnsafeMutableBufferPointer { dst in
                guard let base = dst.baseAddress else { return }
                memcpy(base.advanced(by: oldCount), dataPtr, count * MemoryLayout<Float>.size)
            }
        }

        guard reader.status == .completed || !samples.isEmpty else { return nil }
        return (samples, targetSampleRate)
    }

    // MARK: - Audio-Only Onset Detection

    /// Detects percussive keystroke onsets purely from the PCM audio waveform.
    ///
    /// Pipeline:
    /// 1. 2nd-order Butterworth high-pass at 1.5 kHz to strip room hum and speech fundamentals
    ///    while retaining broadband keycap impact transients.
    /// 2. 2 ms hop / 4 ms window short-time energy envelope.
    /// 3. Adaptive local noise floor (median over ±150 ms excluding immediate ±16 ms) +
    ///    causal pre-click jump ratio (over preceding 10–44 ms) + absolute silence floor.
    /// 4. Non-maximum suppression with a 65 ms refractory period and exact sample-level peak refinement.
    public static func detectOnsets(
        samples: [Float],
        sampleRate: Double = 48_000,
        minAbsRMS: Float = 0.0018,
        minFloorRatioDB: Double = 10.5,
        minAttackJumpDB: Double = 7.5,
        refractorySeconds: Double = 0.065
    ) -> [DetectedOnset] {
        guard samples.count >= Int(sampleRate * 0.02), sampleRate >= 8_000 else { return [] }

        // 1. 2nd-order Butterworth high-pass at 1500 Hz
        let hp = highPassFilter(samples, sampleRate: sampleRate, cutoffHz: 1_500.0)

        // 2. Short-time energy envelope: 2 ms hop, 4 ms window
        let hop = max(1, Int((0.002 * sampleRate).rounded()))
        let win = max(hop * 2, Int((0.004 * sampleRate).rounded()))
        let numFrames = (hp.count - win) / hop + 1
        guard numFrames > 10 else { return [] }

        var frameEnergy = [Double](repeating: 0, count: numFrames)
        var framePeak = [Float](repeating: 0, count: numFrames)

        hp.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for f in 0..<numFrames {
                let start = f * hop
                var meanSq: Float = 0
                vDSP_measqv(base.advanced(by: start), 1, &meanSq, vDSP_Length(win))
                frameEnergy[f] = Double(meanSq)

                var maxAbs: Float = 0
                vDSP_maxmgv(base.advanced(by: start), 1, &maxAbs, vDSP_Length(win))
                framePeak[f] = maxAbs
            }
        }

        let minAbsEnergy = Double(minAbsRMS) * Double(minAbsRMS)
        let minFloorRatio = pow(10.0, minFloorRatioDB / 10.0)
        let minAttackJump = pow(10.0, minAttackJumpDB / 10.0)

        // Window radii in frames (1 frame = 2 ms)
        let floorRadius = 75   // ±150 ms
        let excludeRadius = 8  // ±16 ms around candidate
        let preStartOffset = 22 // -44 ms
        let preEndOffset = 5    // -10 ms

        var scratch: [Double] = []
        scratch.reserveCapacity(floorRadius * 2)

        struct Candidate {
            let frame: Int
            let energy: Double
            let snrDB: Double
        }

        var candidates: [Candidate] = []
        for f in 1..<(numFrames - 1) {
            let e = frameEnergy[f]
            // Must exceed absolute silence floor and be a local frame peak
            guard e >= minAbsEnergy,
                  e >= frameEnergy[f - 1],
                  e >= frameEnergy[f + 1] else { continue }

            // Causal pre-attack median energy (10..44 ms before frame)
            let pLo = max(0, f - preStartOffset)
            let pHi = max(pLo, f - preEndOffset)
            scratch.removeAll(keepingCapacity: true)
            if pHi > pLo {
                for i in pLo..<pHi { scratch.append(frameEnergy[i]) }
                scratch.sort()
                let preFloor = max(scratch[scratch.count / 2], minAbsEnergy * 0.25)
                if e / preFloor < minAttackJump { continue }
            }

            // Surrounding local floor (±150 ms excluding ±16 ms)
            let lo = max(0, f - floorRadius)
            let hi = min(numFrames, f + floorRadius + 1)
            scratch.removeAll(keepingCapacity: true)
            for i in lo..<hi {
                if abs(i - f) > excludeRadius {
                    scratch.append(frameEnergy[i])
                }
            }
            guard !scratch.isEmpty else { continue }
            scratch.sort()
            // Use 35th percentile so neighboring clicks don't inflate the noise floor
            let localFloor = max(scratch[(scratch.count * 35) / 100], minAbsEnergy * 0.25)
            let ratio = e / localFloor
            guard ratio >= minFloorRatio else { continue }

            let snrDB = 10.0 * log10(ratio)
            candidates.append(Candidate(frame: f, energy: e, snrDB: snrDB))
        }

        guard !candidates.isEmpty else { return [] }

        // 4. Greedy non-maximum suppression by energy with refractory window
        let refractoryFrames = max(1, Int((refractorySeconds * sampleRate / Double(hop)).rounded()))
        let sortedByStrength = candidates.sorted { $0.energy > $1.energy }
        var kept: [Candidate] = []
        for cand in sortedByStrength {
            if kept.allSatisfy({ abs($0.frame - cand.frame) >= refractoryFrames }) {
                kept.append(cand)
            }
        }
        kept.sort { $0.frame < $1.frame }

        // Refine each onset to exact sample index of peak transient amplitude within its window
        return kept.map { cand in
            let searchStart = max(0, cand.frame * hop)
            let searchEnd = min(hp.count, searchStart + win + hop)
            var bestIdx = searchStart
            var bestVal: Float = 0
            for i in searchStart..<searchEnd {
                let a = abs(hp[i])
                if a > bestVal {
                    bestVal = a
                    bestIdx = i
                }
            }
            return DetectedOnset(
                timeSeconds: Double(bestIdx) / sampleRate,
                sampleIndex: bestIdx,
                peakAmplitude: bestVal,
                snrDB: cand.snrDB
            )
        }
    }

    /// Convenience helper: reads the `.mov` audio track and runs audio-only onset detection.
    public static func detectOnsets(inMovieAt url: URL) -> [DetectedOnset] {
        guard let pcm = readMonoPCM(from: url) else { return [] }
        return detectOnsets(samples: pcm.samples, sampleRate: pcm.sampleRate)
    }

    // MARK: - Scoring (Display Only)

    /// Matches audio-only detected onsets 1-to-1 against ground-truth logged key events.
    ///
    /// Because the physical click often precedes macOS's `.keyDown` event delivery by ~5–30 ms
    /// (and audio capture buffers add ~10–25 ms jitter), a generous symmetric/asymmetric window
    /// of `toleranceSeconds` (default 90 ms) is used.
    public static func score(
        detected: [DetectedOnset],
        against logged: [LoggedKeyEvent],
        toleranceSeconds: Double = 0.090
    ) -> DetectionScore {
        guard !logged.isEmpty else {
            return DetectionScore(
                loggedKeystrokes: 0,
                detectedOnsets: detected.count,
                matchedKeystrokes: 0,
                meanTimingErrorMs: nil,
                matchedPairs: []
            )
        }

        // Build all candidate (logged, onset) pairs within tolerance, sorted by closeness
        var edges: [(loggedIndex: Int, onsetIndex: Int, absErr: Double)] = []
        for (li, key) in logged.enumerated() {
            for (oi, onset) in detected.enumerated() {
                let err = abs(onset.timeSeconds - key.timeSeconds)
                if err <= toleranceSeconds {
                    edges.append((li, oi, err))
                }
            }
        }
        edges.sort { $0.absErr < $1.absErr }

        var usedLogged = Set<Int>()
        var usedOnset = Set<Int>()
        var pairs: [(loggedIndex: Int, onsetIndex: Int)] = []
        var totalErr = 0.0

        for edge in edges {
            if usedLogged.contains(edge.loggedIndex) || usedOnset.contains(edge.onsetIndex) { continue }
            usedLogged.insert(edge.loggedIndex)
            usedOnset.insert(edge.onsetIndex)
            pairs.append((edge.loggedIndex, edge.onsetIndex))
            totalErr += edge.absErr
        }

        pairs.sort { $0.loggedIndex < $1.loggedIndex }
        let meanMs = pairs.isEmpty ? nil : (totalErr / Double(pairs.count)) * 1000.0
        return DetectionScore(
            loggedKeystrokes: logged.count,
            detectedOnsets: detected.count,
            matchedKeystrokes: pairs.count,
            meanTimingErrorMs: meanMs,
            matchedPairs: pairs
        )
    }

    // MARK: - DSP Primitives

    /// 2nd-order Butterworth high-pass biquad (Direct Form II Transposed).
    static func highPassFilter(_ input: [Float], sampleRate: Double, cutoffHz: Double) -> [Float] {
        let fc = min(cutoffHz, sampleRate * 0.45)
        let w0 = 2.0 * Double.pi * fc / sampleRate
        let cosw = cos(w0)
        let sinw = sin(w0)
        let q = 0.7071067811865476 // 1/sqrt(2) Butterworth
        let alpha = sinw / (2.0 * q)

        let a0 = 1.0 + alpha
        let b0 = ((1.0 + cosw) * 0.5) / a0
        let b1 = -(1.0 + cosw) / a0
        let b2 = b0
        let a1 = (-2.0 * cosw) / a0
        let a2 = (1.0 - alpha) / a0

        var out = [Float](repeating: 0, count: input.count)
        var z1 = 0.0
        var z2 = 0.0
        for i in 0..<input.count {
            let x = Double(input[i])
            let y = b0 * x + z1
            z1 = b1 * x - a1 * y + z2
            z2 = b2 * x - a2 * y
            out[i] = Float(y)
        }
        return out
    }
}
