import Accelerate
import Foundation

/// Privacy-preserving, local per-keyboard acoustic keystroke classifier.
///
/// Architecture:
/// 1. Cuts an 83 ms audio slice around each click onset (`-20 ms` .. `+63 ms`).
/// 2. Three views of that slice (`views`) each compute a log-mel spectrogram with `Accelerate` (`vDSP`).
/// 3. Each view keeps incremental sufficient statistics (Gram matrix, per-key sums and weights) and solves
///    a within-class shrinkage LDA by Cholesky factorization. Their log-probabilities are averaged.
///
/// Raw audio and typed text are NEVER persisted; only aggregate model statistics and per-key sample
/// counts are saved to disk.
public final class KeystrokeClassifier: @unchecked Sendable {

    // MARK: - Constants

    /// The 36 canonical alphanumeric calibration targets (`a`–`z`, `0`–`9`).
    public static let targetKeys: [String] =
        (UnicodeScalar("a").value...UnicodeScalar("z").value).compactMap { UnicodeScalar($0).map(String.init) }
        + (0...9).map(String.init)

    /// Target clean samples per key to consider a key calibrated.
    public static let targetSamplesPerKey: Int = 20

    public static let sampleRate: Double = 48_000
    public static let fftSize: Int = 2048
    public static let hopSize: Int = 512 // 10.67 ms at 48 kHz

    /// One view of a click: which part of the slice it looks at and in which band.
    struct View {
        let name: String
        /// Samples before the onset.
        let prePeak: Int
        let length: Int
        let numMels: Int
        let minHz: Double
        let maxHz: Double
        var numFrames: Int { (length - KeystrokeClassifier.fftSize) / KeystrokeClassifier.hopSize + 1 }
        var dim: Int { numFrames * numMels }
    }

    /// Measured on 1,113 real MacBook clicks (5-fold, 3 seeds): the best single view scores 57.1%, these
    /// three averaged 60.2%, and adding three more views (six in all) 60.0%. They differ in how much of
    /// the click they see: more lead-in, more decay, and the low chassis resonances only.
    static let views: [View] = [
        View(name: "lead-in", prePeak: 960, length: 2640, numMels: 64, minHz: 60, maxHz: 18_000),
        View(name: "decay", prePeak: 576, length: 3584, numMels: 64, minHz: 60, maxHz: 18_000),
        View(name: "low band", prePeak: 576, length: 2640, numMels: 64, minHz: 60, maxHz: 6_000),
    ]

    /// The slice handed around covers every view: from the earliest lead-in to the latest decay.
    public static let slicePrePeakSamples: Int = views.map(\.prePeak).max() ?? 960 // 20 ms
    public static let sliceSamples: Int = slicePrePeakSamples + (views.map { $0.length - $0.prePeak }.max() ?? 3008) // 83 ms

    // MARK: - Public Types

    public struct Prediction: Sendable, Equatable {
        public let label: String
        public let confidence: Double
        public let margin: Double
    }

    public struct NoiseCheckResult: Sendable, Equatable {
        public let isClean: Bool
        public let preClickRMS: Float
        public let clickRMS: Float
        public let snrDB: Double
        /// Good enough to learn from: a click that is not faint, without loud sound (speech, music)
        /// before it. Unlike `isClean` it accepts a click that lands on the previous key's ringing, which
        /// is most clicks in fast typing. Measured on 840 real clicks: learning from these too gives
        /// +4 points in the first 250 keys and never less than learning from clean clicks only.
        public var isLearnable: Bool { preClickRMS <= 0.015 && clickRMS >= 0.0022 }
    }

    public struct DecodedClip: Sendable, Equatable {
        /// Reconstructed string from audio-only onsets (empty if no onsets or model untrained).
        public let decodedText: String
        /// Per-onset predicted labels and confidences.
        public let predictions: [Prediction]
        /// Character accuracy % against actual typed text (Levenshtein similarity, 0...100), nil if actual text is empty.
        public let characterAccuracyPercent: Double?
    }

    public struct Readiness: Sendable, Equatable {
        public let calibratedTargetKeys: Int
        public let totalTargetKeys: Int
        public let trainedKeyCount: Int
        public let totalSamples: Int

        /// True once enough keys are trained to meaningfully decode test clips.
        public var isUsable: Bool { trainedKeyCount >= 2 }

        /// True when most target keys have reached the per-key sample target.
        public var isFullyReady: Bool { calibratedTargetKeys >= max(1, totalTargetKeys - 4) }

        public var summaryText: String {
            if calibratedTargetKeys == 0 && trainedKeyCount == 0 {
                return "Not calibrated: 0/\(totalTargetKeys) keys"
            }
            if isFullyReady {
                return "Model ready: \(calibratedTargetKeys)/\(totalTargetKeys) keys calibrated"
            }
            return "Calibrating: \(calibratedTargetKeys)/\(totalTargetKeys) keys calibrated"
        }
    }

    // MARK: - Persistence Schema (No raw audio, no typed text)

    private struct StoredModel: Codable {
        let version: Int
        /// When the last sample was learned (seconds since 1970).
        var lastSampleAt: Double?
        /// Lifetime samples per key, shown to the user.
        let sampleCounts: [String: Int]
        let views: [StoredView]
    }

    private struct StoredView: Codable {
        let name: String
        let featureDim: Int
        let totalWeight: Double
        let globalSum: [Double]
        let globalSumSq: [Double]
        /// Row-major D×D float32 Gram matrix, base64-encoded.
        let gramFloat32Base64: String
        let classes: [String: StoredClass]
    }

    fileprivate struct StoredClass: Codable {
        /// Weight of this key's samples in the statistics; shrinks when a new sitting starts.
        var weight: Double
        var featureSum: [Double]
    }

    // MARK: - State

    private let lock = NSLock()
    private var members: [LDAMember] = KeystrokeClassifier.views.map(LDAMember.init)
    /// Lifetime samples per key (never shrunk).
    private var counts: [String: Int] = [:]
    private var lastSampleAt: Double?

    /// A keyboard sounds different from one sitting to the next (where the laptop stands, the lid, the
    /// room): measured on two recordings a day apart, a model from one scored 27% on the other against
    /// 65% within its own. So what was learned before a break counts only as much as `carriedSamples`
    /// keys, and the current sitting takes over quickly. Replaying the second recording key by key:
    /// 36% with the full old model, 46% with none, 47.5% with it shrunk like this.
    public static let sittingGapSeconds: Double = 30 * 60
    public static let carriedSamples: Double = 40

    /// On-device 2D CoordConv CNN trained asynchronously in the background once enough samples accumulate.
    public let cnn = Keystroke2DCNN()

    /// Live self-verifying gate: tracks decaying hit rate of LDA alone vs (LDA + CNN) on revealed keys.
    /// LDA starts slightly ahead so the async CNN only blends in once it provably beats LDA on this keyboard.
    private var ldaLiveScore: Double = 0.5
    private var ensLiveScore: Double = 0.0

    public var isCNNActive: Bool {
        lock.lock()
        let active = cnn.isReady && ensLiveScore > ldaLiveScore
        lock.unlock()
        return active
    }

    /// Scores LDA alone vs (LDA + CNN) on a newly revealed key so the CNN earns its place live.
    public func recordVerificationOutcome(trueLabel: String, slice: [Float]) {
        guard cnn.isReady else { return }
        let normLabel = trueLabel.lowercased()
        let lda = soundLogProbs(slice: slice, temperature: 4.0)
        guard !lda.isEmpty else { return }
        let ldaTop = lda.max { $0.1 < $1.1 }?.0
        var ensTop = ldaTop
        let w = cnn.ensembleWeight
        if w > 0, let cnnMap = cnn.predictLogProbs(forAudioSlice: slice) {
            ensTop = lda.max { a, b in
                (1.0 - w) * a.1 + w * (cnnMap[a.0] ?? -10.0) < (1.0 - w) * b.1 + w * (cnnMap[b.0] ?? -10.0)
            }?.0
        }
        lock.lock()
        ldaLiveScore = ldaLiveScore * 0.97 + (ldaTop == normLabel ? 1.0 : 0.0)
        ensLiveScore = ensLiveScore * 0.97 + (ensTop == normLabel ? 1.0 : 0.0)
        lock.unlock()
    }

    public init() {}

    // MARK: - Pre-Click Noise Gate & Peak Alignment

    /// Checks whether the 50 ms preceding a click peak is quiet enough (no speech/high background noise)
    /// and the click itself has sufficient transient SNR.
    public static func evaluateClickCleanliness(
        samples: [Float],
        peakIndex: Int,
        sampleRate: Double = sampleRate,
        maxPreClickRMS: Float = 0.015,
        minClickRMS: Float = 0.0022,
        minSNRDB: Double = 7.5
    ) -> NoiseCheckResult {
        let preStart = max(0, peakIndex - Int(0.055 * sampleRate))
        let preEnd = max(preStart + 1, peakIndex - Int(0.005 * sampleRate))
        let clickStart = max(0, peakIndex - Int(0.002 * sampleRate))
        let clickEnd = min(samples.count, peakIndex + Int(0.018 * sampleRate))

        guard preEnd <= samples.count, clickEnd > clickStart, preEnd > preStart else {
            return NoiseCheckResult(isClean: false, preClickRMS: 1.0, clickRMS: 0.0, snrDB: -100.0)
        }

        let preRMS = rms(samples, start: preStart, end: preEnd)
        let clkRMS = rms(samples, start: clickStart, end: clickEnd)
        let snr = 20.0 * log10(Double(max(clkRMS, 1e-7)) / Double(max(preRMS, 1e-7)))
        let clean = preRMS <= maxPreClickRMS && clkRMS >= minClickRMS && snr >= minSNRDB
        return NoiseCheckResult(isClean: clean, preClickRMS: preRMS, clickRMS: clkRMS, snrDB: snr)
    }

    /// Finds the exact sample index of the strongest high-frequency click impact within a search range.
    public static func refineClickPeak(
        in samples: [Float],
        searchStart: Int,
        searchEnd: Int,
        sampleRate: Double = sampleRate
    ) -> Int {
        let lo = max(0, searchStart)
        let hi = min(samples.count, searchEnd)
        guard hi > lo + 16 else { return lo }
        // Filter from a little earlier so the onset search below can look back before `lo`.
        let back = Int(0.012 * sampleRate)
        let lead = Int(0.004 * sampleRate)
        let segStart = max(0, lo - back - lead)
        let segment = Array(samples[segStart..<hi])
        let hp = KeystrokeAudioAnalyzer.highPassFilter(segment, sampleRate: sampleRate, cutoffHz: 1_500.0)
        var bestRel = lo - segStart
        var bestAbs: Float = 0
        for i in (lo - segStart)..<hp.count {
            let a = abs(hp[i])
            if a > bestAbs {
                bestAbs = a
                bestRel = i
            }
        }
        // Align on the click's ONSET, not its loudest sample: the loudest sample hops between the lobes
        // of a click from press to press, the rising edge does not. Measured on 840 real clicks: +2 to
        // +3 points. The onset is the first point in the 12 ms before the peak where the 1 ms envelope
        // reaches a quarter of its maximum there.
        let envLen = max(1, Int(0.001 * sampleRate))
        let from = max(0, bestRel - back)
        guard bestRel > from else { return segStart + bestRel }
        var env = [Float](repeating: 0, count: bestRel - from + 1)
        var run: Float = 0
        var envMax: Float = 0
        let half = envLen / 2
        var left = from - half
        var right = from - half
        for i in from...bestRel {
            let wantRight = min(hp.count, i + half + 1)
            while right < wantRight { if right >= 0 { run += abs(hp[right]) }; right += 1 }
            let wantLeft = i - half
            while left < wantLeft { if left >= 0 { run -= abs(hp[left]) }; left += 1 }
            env[i - from] = run
            if run > envMax { envMax = run }
        }
        let threshold = 0.25 * envMax
        var onset = bestRel
        for i in 0..<env.count where env[i] >= threshold {
            onset = from + i
            break
        }
        return segStart + onset
    }

    /// Extracts the fixed 83 ms slice `[onset - 20 ms, onset + 63 ms]` (zero-padded at boundaries).
    public static func extractSlice(from samples: [Float], around peakIndex: Int) -> [Float] {
        var out = [Float](repeating: 0, count: sliceSamples)
        let srcStart = peakIndex - slicePrePeakSamples
        for i in 0..<sliceSamples {
            let idx = srcStart + i
            if idx >= 0 && idx < samples.count {
                out[i] = samples[idx]
            }
        }
        return out
    }

    // MARK: - Incremental Training

    /// Adds a keydown sample (with ±2 ms in-memory time-shift augmentation for onset-jitter robustness)
    /// and updates the sufficient statistics of every view. Never retains raw audio.
    ///
    /// - Parameters:
    ///   - label: Normalized key label (e.g. `"a"`, `"5"`, `" "`).
    ///   - samples: Temporary in-memory PCM buffer containing the click.
    ///   - peakIndex: Sample index of the click onset in `samples` (from `refineClickPeak`).
    ///   - refitImmediately: Whether to re-solve the classifier weights right away.
    public func addSample(
        label: String,
        from samples: [Float],
        peakIndex: Int,
        refitImmediately: Bool = true
    ) {
        let normLabel = label.lowercased()
        // In-memory time-shift augmentation: -2 ms, 0 ms, +2 ms (±96 samples at 48 kHz)
        let slices = [-96, 0, 96].map { Self.extractSlice(from: samples, around: peakIndex + $0) }

        lock.lock()
        let now = Date().timeIntervalSince1970
        if let last = lastSampleAt, now - last > Self.sittingGapSeconds { startNewSittingLocked() }
        lastSampleAt = now
        counts[normLabel, default: 0] += 1
        for m in members {
            for slice in slices { m.add(label: normLabel, feature: m.features(slice: slice)) }
            if refitImmediately { m.refit() }
        }
        lock.unlock()

        // Also feed the orderless 2D spectrogram bank for background on-device 2D CNN training.
        cnn.addSample(label: normLabel, from: samples, peakIndex: peakIndex, triggerTrain: refitImmediately)
    }

    /// Re-solves the regularized Shrinkage LDA weights from the accumulated sufficient statistics.
    public func refit() {
        lock.lock()
        defer { lock.unlock() }
        for m in members { m.refit() }
    }

    /// Shrinks everything learned so far to the weight of `carriedSamples` keys. The per-key sample
    /// counts shown to the user are a lifetime count and stay.
    private func startNewSittingLocked() {
        for m in members { m.shrink(toSamples: Self.carriedSamples) }
    }

    // MARK: - Inference & Decoding

    /// Predicts the most likely key for a click audio slice.
    public func predict(slice: [Float]) -> Prediction? {
        let cands = candidates(slice: slice, k: 2, temperature: 4.0)
        guard let best = cands.first else { return nil }
        let second = cands.count > 1 ? cands[1].logp : best.logp - 1.0
        return Prediction(label: best.label, confidence: exp(best.logp), margin: best.logp - second)
    }

    /// Log-probability of every known key from the sound alone: the views' log-softmax, averaged and
    /// renormalized. Empty until two keys are known.
    private func soundLogProbs(slice: [Float], temperature: Double) -> [(String, Double)] {
        lock.lock()
        let snapshot = members.map { ($0, $0.solved) }
        lock.unlock()
        var sum: [String: Double] = [:]
        var used = 0
        for (m, solved) in snapshot {
            guard let solved else { continue }
            let lp = solved.logProbs(feature: m.features(slice: slice), temperature: temperature)
            if used == 0 {
                sum = lp
            } else {
                // Views are fed the same samples, so they know the same keys.
                for (k, v) in lp { if let cur = sum[k] { sum[k] = cur + v } }
                for k in sum.keys where lp[k] == nil { sum[k] = nil }
            }
            used += 1
        }
        guard used > 0, !sum.isEmpty else { return [] }
        var out = sum.map { ($0.key, $0.value / Double(used)) }
        let mx = out.map(\.1).max() ?? 0
        let logSum = mx + log(out.reduce(0.0) { $0 + exp($1.1 - mx) })
        for i in out.indices { out[i].1 -= logSum }
        return out
    }

    /// The `k` most likely keys for a slice with natural-log probabilities, blending the LDA views
    /// with the on-device 2D CoordConv CNN once the CNN has proved itself on revealed keys.
    public func candidates(slice: [Float], k: Int = 6, temperature: Double = 4.0) -> [KeystrokeLanguageModel.Candidate] {
        let lda = soundLogProbs(slice: slice, temperature: temperature)
        guard !lda.isEmpty else { return [] }

        let cnnWeight = isCNNActive ? cnn.ensembleWeight : 0.0
        let cnnLP = cnnWeight > 0 ? cnn.predictLogProbs(forAudioSlice: slice) : nil

        var combined: [(String, Double)] = lda.map { (lbl, lp) in
            if let cnnMap = cnnLP, let lpCNN = cnnMap[lbl] {
                return (lbl, (1.0 - cnnWeight) * lp + cnnWeight * lpCNN)
            }
            return (lbl, lp)
        }
        combined.sort { $0.1 > $1.1 }
        let maxC = combined[0].1
        let logSumC = maxC + log(combined.reduce(0.0) { $0 + exp($1.1 - maxC) })
        return combined.prefix(k).map { KeystrokeLanguageModel.Candidate(label: $0.0, logp: $0.1 - logSumC) }
    }

    /// Runs audio-only onset decoding on a PCM buffer using previously detected audio-only onsets,
    /// optionally rescoring the Top-5 acoustic candidate lattice with macOS multilingual spellcheck +
    /// on-device Apple FoundationModels, and computes character accuracy against actual in-memory typed text.
    public func decode(
        samples: [Float],
        onsets: [KeystrokeAudioAnalyzer.DetectedOnset],
        actualText: String? = nil,
        useLLMRescoring: Bool = true
    ) -> DecodedClip {
        guard readiness().isUsable else {
            return DecodedClip(decodedText: "", predictions: [], characterAccuracyPercent: nil)
        }
        var preds: [Prediction] = []
        preds.reserveCapacity(onsets.count)
        var onsetCands: [[KeystrokeLanguageModel.Candidate]] = []
        onsetCands.reserveCapacity(onsets.count)
        var rawText = ""
        for onset in onsets {
            let slice = Self.extractSlice(from: samples, around: onset.sampleIndex)
            let cands = candidates(slice: slice, k: 5, temperature: 4.0)
            if let best = cands.first {
                let second = cands.count > 1 ? cands[1].logp : best.logp - 1.0
                preds.append(Prediction(label: best.label, confidence: exp(best.logp), margin: best.logp - second))
                onsetCands.append(cands)
                rawText.append(best.label)
            }
        }

        let text: String
        if useLLMRescoring && !onsetCands.isEmpty {
            text = KeystrokeLLMRescorer.rescore(onsetCandidates: onsetCands, useOnDeviceLLM: true)
        } else {
            text = rawText
        }

        let acc: Double?
        if let actual = actualText, !actual.isEmpty {
            acc = Self.characterAccuracyPercent(actual: actual, decoded: text)
        } else {
            acc = nil
        }
        return DecodedClip(decodedText: text, predictions: preds, characterAccuracyPercent: acc)
    }

    /// Normalized Levenshtein character accuracy in `[0, 100]`.
    public static func characterAccuracyPercent(actual: String, decoded: String) -> Double {
        let a = Array(actual.lowercased())
        let b = Array(decoded.lowercased())
        guard !a.isEmpty else { return 0.0 }
        if b.isEmpty { return 0.0 }

        var prev = Array(0...b.count)
        var curr = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            curr[0] = i
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                curr[j] = min(
                    prev[j] + 1,       // deletion
                    curr[j - 1] + 1,   // insertion
                    prev[j - 1] + cost // substitution
                )
            }
            swap(&prev, &curr)
        }
        let dist = prev[b.count]
        return max(0.0, (1.0 - Double(dist) / Double(a.count)) * 100.0)
    }

    // MARK: - Introspection & Reset

    public func sampleCounts() -> [String: Int] {
        lock.lock()
        defer { lock.unlock() }
        return counts
    }

    public func readiness() -> Readiness {
        lock.lock()
        defer { lock.unlock() }
        let calibrated = Self.targetKeys.filter { (counts[$0] ?? 0) >= Self.targetSamplesPerKey }.count
        return Readiness(
            calibratedTargetKeys: calibrated,
            totalTargetKeys: Self.targetKeys.count,
            trainedKeyCount: counts.count,
            totalSamples: counts.values.reduce(0, +)
        )
    }

    /// Returns target keys that still have fewer than `targetSamplesPerKey` samples, sorted by fewest samples first.
    public func underCalibratedKeys() -> [String] {
        let counts = sampleCounts()
        return Self.targetKeys
            .filter { (counts[$0] ?? 0) < Self.targetSamplesPerKey }
            .sorted { (counts[$0] ?? 0) < (counts[$1] ?? 0) }
    }

    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        members = Self.views.map(LDAMember.init)
        counts = [:]
        lastSampleAt = nil
        ldaLiveScore = 0.5
        ensLiveScore = 0.0
        cnn.reset()
    }

    // MARK: - Persistence (Model + Per-Key Counts Only)

    public static var defaultModelURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Squelch", isDirectory: true)
            .appendingPathComponent("keystroke-model.json")
    }

    private static let storedVersion = 4

    public func save(to url: URL = KeystrokeClassifier.defaultModelURL) throws {
        lock.lock()
        let stored = StoredModel(
            version: Self.storedVersion,
            lastSampleAt: lastSampleAt,
            sampleCounts: counts,
            views: members.map { m in
                let floatGram = m.gram.map(Float.init)
                return StoredView(
                    name: m.view.name,
                    featureDim: m.d,
                    totalWeight: m.totalWeight,
                    globalSum: m.globalSum,
                    globalSumSq: m.globalSumSq,
                    gramFloat32Base64: floatGram.withUnsafeBufferPointer { Data(buffer: $0) }.base64EncodedString(),
                    classes: m.classes
                )
            }
        )
        lock.unlock()

        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(stored)
        try data.write(to: url, options: .atomic)
        let cnnURL = url.deletingLastPathComponent().appendingPathComponent("keystroke-cnn.json")
        try? cnn.save(to: cnnURL)
    }

    @discardableResult
    public func load(from url: URL = KeystrokeClassifier.defaultModelURL) -> Bool {
        guard let data = try? Data(contentsOf: url),
              let stored = try? JSONDecoder().decode(StoredModel.self, from: data),
              stored.version == Self.storedVersion,
              stored.views.count == Self.views.count else {
            return false
        }
        var loaded: [LDAMember] = []
        for (view, sv) in zip(Self.views, stored.views) {
            let m = LDAMember(view)
            guard sv.name == view.name, sv.featureDim == m.d,
                  sv.globalSum.count == m.d, sv.globalSumSq.count == m.d,
                  sv.classes.values.allSatisfy({ $0.featureSum.count == m.d }),
                  let gramData = Data(base64Encoded: sv.gramFloat32Base64),
                  gramData.count == m.d * m.d * MemoryLayout<Float>.size else {
                return false
            }
            gramData.withUnsafeBytes { raw in
                let floats = raw.bindMemory(to: Float.self)
                for i in 0..<m.gram.count { m.gram[i] = Double(floats[i]) }
            }
            m.totalWeight = sv.totalWeight
            m.globalSum = sv.globalSum
            m.globalSumSq = sv.globalSumSq
            m.classes = sv.classes
            loaded.append(m)
        }

        lock.lock()
        members = loaded
        counts = stored.sampleCounts
        // A model from an earlier sitting starts this one shrunk.
        let learnedAt = stored.lastSampleAt ?? 0
        lastSampleAt = learnedAt
        if Date().timeIntervalSince1970 - learnedAt > Self.sittingGapSeconds {
            startNewSittingLocked()
        }
        for m in members { m.refit() }
        lock.unlock()
        let cnnURL = url.deletingLastPathComponent().appendingPathComponent("keystroke-cnn.json")
        _ = cnn.load(from: cnnURL)
        return true
    }

    // MARK: - Helpers

    private static func rms(_ samples: [Float], start: Int, end: Int) -> Float {
        let count = end - start
        guard count > 0 else { return 0 }
        var meanSq: Float = 0
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            vDSP_measqv(base.advanced(by: start), 1, &meanSq, vDSP_Length(count))
        }
        return sqrt(meanSq)
    }
}


// MARK: - One view's within-class shrinkage LDA

/// Sufficient statistics and solved weights of one view. Not thread-safe: the classifier's lock guards it.
/// `solved` is an immutable snapshot, safe to use outside the lock.
private final class LDAMember {
    struct Solved {
        let mean: [Double]
        let invStd: [Double]
        let weights: [String: [Double]]
        let biases: [String: Double]

        func logProbs(feature: [Double], temperature: Double) -> [String: Double] {
            let d = mean.count
            var z = [Double](repeating: 0, count: d)
            for i in 0..<d { z[i] = (feature[i] - mean[i]) * invStd[i] }
            var raw: [(String, Double)] = []
            raw.reserveCapacity(weights.count)
            for (label, w) in weights {
                var dot = 0.0
                vDSP_dotprD(w, 1, z, 1, &dot, vDSP_Length(d))
                raw.append((label, (dot + (biases[label] ?? 0)) / temperature))
            }
            let mx = raw.map(\.1).max() ?? 0
            let logSum = mx + log(raw.reduce(0.0) { $0 + exp($1.1 - mx) })
            return Dictionary(uniqueKeysWithValues: raw.map { ($0.0, $0.1 - logSum) })
        }
    }

    let view: KeystrokeClassifier.View
    let d: Int
    private let extractor: MelSpectrogramExtractor
    var totalWeight: Double = 0
    var globalSum: [Double]
    var globalSumSq: [Double]
    /// Row-major D×D sum of outer products `sum(x * x^T)`.
    var gram: [Double]
    var classes: [String: KeystrokeClassifier.StoredClass] = [:]
    private(set) var solved: Solved?

    init(_ view: KeystrokeClassifier.View) {
        self.view = view
        d = view.dim
        extractor = MelSpectrogramExtractor(
            sampleRate: KeystrokeClassifier.sampleRate,
            fftSize: KeystrokeClassifier.fftSize,
            hopSize: KeystrokeClassifier.hopSize,
            numFrames: view.numFrames,
            numMels: view.numMels,
            minHz: view.minHz,
            maxHz: view.maxHz
        )
        globalSum = [Double](repeating: 0, count: d)
        globalSumSq = [Double](repeating: 0, count: d)
        gram = [Double](repeating: 0, count: d * d)
    }

    /// This view's part of the shared slice, as a normalized log-mel feature vector.
    func features(slice: [Float]) -> [Double] {
        let start = KeystrokeClassifier.slicePrePeakSamples - view.prePeak
        var part = [Float](repeating: 0, count: view.length)
        for i in 0..<view.length where start + i < slice.count { part[i] = slice[start + i] }
        return extractor.extract(slice: part)
    }

    func add(label: String, feature feat: [Double]) {
        var cls = classes[label] ?? KeystrokeClassifier.StoredClass(weight: 0, featureSum: [Double](repeating: 0, count: d))
        totalWeight += 1
        cls.weight += 1
        vDSP_vaddD(globalSum, 1, feat, 1, &globalSum, 1, vDSP_Length(d))
        vDSP_vaddD(cls.featureSum, 1, feat, 1, &cls.featureSum, 1, vDSP_Length(d))
        for i in 0..<d { globalSumSq[i] += feat[i] * feat[i] }
        // Full symmetric outer product, one row at a time.
        gram.withUnsafeMutableBufferPointer { g in
            for i in 0..<d {
                var vi = feat[i]
                vDSP_vsmaD(feat, 1, &vi, g.baseAddress! + i * d, 1, g.baseAddress! + i * d, 1, vDSP_Length(d))
            }
        }
        classes[label] = cls
    }

    func shrink(toSamples keep: Double) {
        let raw = totalWeight / 3 // three time-shifted copies per sample
        guard raw > keep else { return }
        var f = keep / raw
        vDSP_vsmulD(globalSum, 1, &f, &globalSum, 1, vDSP_Length(globalSum.count))
        vDSP_vsmulD(globalSumSq, 1, &f, &globalSumSq, 1, vDSP_Length(globalSumSq.count))
        vDSP_vsmulD(gram, 1, &f, &gram, 1, vDSP_Length(gram.count))
        for key in classes.keys {
            guard var c = classes[key] else { continue }
            c.weight *= f
            vDSP_vsmulD(c.featureSum, 1, &f, &c.featureSum, 1, vDSP_Length(c.featureSum.count))
            classes[key] = c
        }
        totalWeight *= f
    }

    func refit() {
        guard totalWeight >= 2, classes.count >= 2 else {
            solved = nil
            return
        }

        let n = totalWeight
        var mu = [Double](repeating: 0, count: d)
        var invStd = [Double](repeating: 1, count: d)
        for i in 0..<d {
            let m = globalSum[i] / n
            let varVal = max(1e-6, (globalSumSq[i] / n) - m * m)
            mu[i] = m
            invStd[i] = 1.0 / sqrt(varVal)
        }

        // Standardized class means, for the exact WITHIN-CLASS covariance:
        // S_W = S_total - S_between = (1/N) Z^T Z - sum_c (N_c / N) * zbar_c * zbar_c^T
        var stdMeans: [String: (mean: [Double], weight: Double)] = [:]
        stdMeans.reserveCapacity(classes.count)
        for (label, cls) in classes where cls.weight > 0 {
            var sm = [Double](repeating: 0, count: d)
            for i in 0..<d {
                sm[i] = ((cls.featureSum[i] / cls.weight) - mu[i]) * invStd[i]
            }
            stdMeans[label] = (sm, cls.weight / n)
        }

        var cov = [Double](repeating: 0, count: d * d)
        for i in 0..<d {
            let mui = mu[i]
            let si = invStd[i]
            let iRow = i * d
            for j in i..<d {
                let rawCov = (gram[iRow + j] / n) - mui * mu[j]
                cov[iRow + j] = rawCov * si * invStd[j]
            }
        }
        for (_, entry) in stdMeans {
            let sm = entry.mean
            let w = entry.weight
            for i in 0..<d {
                let wi = w * sm[i]
                let iRow = i * d
                for j in i..<d {
                    cov[iRow + j] -= wi * sm[j]
                }
            }
        }

        // Adaptive shrinkage toward avgDiag * I: stronger early on, sharper as the samples' weight grows
        // (their weight, not the lifetime count: after a new sitting little of it is left).
        let lambda = min(0.45, max(0.12, 120.0 / (totalWeight / 3 + 120)))
        var diagSum = 0.0
        for i in 0..<d { diagSum += max(0.0, cov[i * d + i]) }
        let avgDiag = max(1e-4, diagSum / Double(d))
        for i in 0..<d {
            let iRow = i * d
            for j in i..<d {
                var val = cov[iRow + j] * (1.0 - lambda)
                if i == j { val = max(0.0, val) + lambda * avgDiag }
                cov[iRow + j] = val
                cov[j * d + i] = val
            }
        }

        // Cholesky factorization C = L * L^T (row-major, SPD because lambda > 0)
        var lower = [Double](repeating: 0, count: d * d)
        var choleskyOK = true
        lower.withUnsafeMutableBufferPointer { l in
            let base = l.baseAddress!
            for i in 0..<d {
                for j in 0...i {
                    var dot = 0.0
                    if j > 0 { vDSP_dotprD(base + i * d, 1, base + j * d, 1, &dot, vDSP_Length(j)) }
                    let sum = cov[i * d + j] - dot
                    if i == j {
                        if sum <= 1e-12 { choleskyOK = false; return }
                        l[i * d + j] = sqrt(sum)
                    } else {
                        l[i * d + j] = sum / l[j * d + j]
                    }
                }
            }
        }

        var newWeights: [String: [Double]] = [:]
        var newBiases: [String: Double] = [:]
        for (label, entry) in stdMeans {
            let stdMean = entry.mean
            var w = stdMean
            if choleskyOK {
                // Forward substitution: L * y = stdMean
                var y = [Double](repeating: 0, count: d)
                for i in 0..<d {
                    var sum = stdMean[i]
                    let iRow = i * d
                    for k in 0..<i { sum -= lower[iRow + k] * y[k] }
                    y[i] = sum / lower[iRow + i]
                }
                // Back substitution: L^T * w = y
                for i in stride(from: d - 1, through: 0, by: -1) {
                    var sum = y[i]
                    for k in (i + 1)..<d { sum -= lower[k * d + i] * w[k] }
                    w[i] = sum / lower[i * d + i]
                }
            }
            var dot = 0.0
            vDSP_dotprD(w, 1, stdMean, 1, &dot, vDSP_Length(d))
            newWeights[label] = w
            newBiases[label] = -0.5 * dot
        }
        solved = Solved(mean: mu, invStd: invStd, weights: newWeights, biases: newBiases)
    }
}

// MARK: - vDSP Mel-Spectrogram Extractor

private final class MelSpectrogramExtractor: @unchecked Sendable {
    let sampleRate: Double
    let fftSize: Int
    let halfFFT: Int
    let hopSize: Int
    let numFrames: Int
    let numMels: Int
    let hannWindow: [Float]
    let melFilterbank: [[Float]] // [numMels][halfFFT + 1]
    let log2n: vDSP_Length

    init(
        sampleRate: Double,
        fftSize: Int,
        hopSize: Int,
        numFrames: Int,
        numMels: Int,
        minHz: Double,
        maxHz: Double
    ) {
        self.sampleRate = sampleRate
        self.fftSize = fftSize
        self.halfFFT = fftSize / 2
        self.hopSize = hopSize
        self.numFrames = numFrames
        self.numMels = numMels
        self.log2n = vDSP_Length(log2(Double(fftSize)))

        var win = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&win, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))
        self.hannWindow = win

        // Build triangular mel filterbank
        func hzToMel(_ hz: Double) -> Double { 2595.0 * log10(1.0 + hz / 700.0) }
        func melToHz(_ mel: Double) -> Double { 700.0 * (pow(10.0, mel / 2595.0) - 1.0) }

        let minMel = hzToMel(minHz)
        let maxMel = hzToMel(min(maxHz, sampleRate * 0.49))
        let melPoints = (0...(numMels + 1)).map { i -> Double in
            minMel + (maxMel - minMel) * Double(i) / Double(numMels + 1)
        }
        let binPoints = melPoints.map { mel -> Int in
            let hz = melToHz(mel)
            return min(fftSize / 2, max(0, Int(floor((Double(fftSize) + 1.0) * hz / sampleRate))))
        }

        var bank = [[Float]](repeating: [Float](repeating: 0, count: fftSize / 2 + 1), count: numMels)
        for m in 0..<numMels {
            let left = binPoints[m]
            let center = max(left + 1, binPoints[m + 1])
            let right = max(center + 1, binPoints[m + 2])
            for k in left..<center where k <= fftSize / 2 {
                bank[m][k] = Float(k - left) / Float(center - left)
            }
            for k in center..<right where k <= fftSize / 2 {
                bank[m][k] = Float(right - k) / Float(right - center)
            }
        }
        self.melFilterbank = bank
    }

    func extract(slice: [Float]) -> [Double] {
        // 1. Pre-emphasis (0.95) + RMS normalization
        var x = [Float](repeating: 0, count: max(slice.count, fftSize))
        var prev: Float = 0
        var sumSq: Float = 0
        for i in 0..<slice.count {
            let v = slice[i] - 0.95 * prev
            prev = slice[i]
            x[i] = v
            sumSq += v * v
        }
        let rms = sqrt(sumSq / Float(max(1, slice.count)))
        if rms > 1e-6 {
            var inv = 1.0 / rms
            vDSP_vsmul(x, 1, &inv, &x, 1, vDSP_Length(x.count))
        }

        guard let fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
            return [Double](repeating: 0, count: numFrames * numMels)
        }
        defer { vDSP_destroy_fftsetup(fftSetup) }

        var windowed = [Float](repeating: 0, count: fftSize)
        var realp = [Float](repeating: 0, count: halfFFT)
        var imagp = [Float](repeating: 0, count: halfFFT)
        var powerSpec = [Float](repeating: 0, count: halfFFT + 1)

        var features = [Double](repeating: 0, count: numFrames * numMels)

        for f in 0..<numFrames {
            let start = f * hopSize
            for i in 0..<fftSize {
                let idx = start + i
                windowed[i] = (idx < x.count ? x[idx] : 0) * hannWindow[i]
            }

            // Pack real samples into split complex even/odd
            for i in 0..<halfFFT {
                realp[i] = windowed[2 * i]
                imagp[i] = windowed[2 * i + 1]
            }

            realp.withUnsafeMutableBufferPointer { rBuf in
                imagp.withUnsafeMutableBufferPointer { iBuf in
                    var split = DSPSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                    vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                    // DC & Nyquist
                    powerSpec[0] = rBuf[0] * rBuf[0]
                    powerSpec[halfFFT] = iBuf[0] * iBuf[0]
                    for k in 1..<halfFFT {
                        powerSpec[k] = rBuf[k] * rBuf[k] + iBuf[k] * iBuf[k]
                    }
                }
            }

            // Project onto mel bands + log compression
            let baseIdx = f * numMels
            for m in 0..<numMels {
                var energy: Float = 0
                vDSP_dotpr(powerSpec, 1, melFilterbank[m], 1, &energy, vDSP_Length(halfFFT + 1))
                features[baseIdx + m] = log(Double(energy) + 1e-6)
            }
        }

        // Per-slice mean/std normalization so global mic gain doesn't shift features
        let mean = features.reduce(0, +) / Double(features.count)
        let variance = features.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(features.count)
        let invStd = 1.0 / max(sqrt(variance), 1e-4)
        for i in 0..<features.count {
            features[i] = (features[i] - mean) * invStd
        }

        return features
    }
}
