import Accelerate
import Foundation

/// Lightweight, zero-dependency, Apple-Silicon AMX-accelerated 2D CoordConv CNN trained on-device.
///
/// Architecture:
///   Input: [2, H=32, W=16] (channel 0 = normalized 50.7 ms log-mel spectrogram, channel 1 = frequency coord y in [-1, 1])
///   Conv1(2 -> 16, 3x3, pad=1) -> ReLU -> MaxPool(2x2) -> [16, 16, 8]
///   Conv2(16 -> 32, 3x3, pad=1) -> ReLU -> MaxPool(2x2) -> [32, 8, 4] (1024)
///   Dropout(0.30) -> Linear(1024 -> K) -> Softmax Cross-Entropy (label smoothing 0.05) + AdamW + SpecAugment
///
/// Privacy: stores only a capped, shuffled, orderless per-key bank of 32x16 spectrogram tensors
/// (never raw audio, never timestamps, never typed text or key sequence).
public final class Keystroke2DCNN: @unchecked Sendable {

    public static let H: Int = 32
    public static let W: Int = 16
    public static let fftSize: Int = 512
    public static let hopSize: Int = 128
    public static let sliceSamples: Int = fftSize + (W - 1) * hopSize // 2432 samples (~50.7 ms)
    public static let prePeakSamples: Int = 480 // 10 ms at 48 kHz
    public static let maxSamplesPerKey: Int = 40
    /// Minimum total clean samples before the CNN activates (requires ~25+ samples/key to beat LDA).
    public static let minSamplesToTrain: Int = 650

    private static let c1 = 16
    private static let c2 = 32
    private static let h1 = H / 2 // 16
    private static let w1 = W / 2 // 8
    private static let h2 = h1 / 2 // 8
    private static let w2 = w1 / 2 // 4
    private static let flatDim = c2 * h2 * w2 // 1024

    private struct Weights: Codable, Sendable {
        let labels: [String]
        let w1: [Float]
        let b1: [Float]
        let w2: [Float]
        let b2: [Float]
        let w3: [Float]
        let b3: [Float]
        let trainedSamples: Int
    }

    private struct StoredBundle: Codable {
        let version: Int
        let weights: Weights?
        /// Shuffled, orderless per-key 32x16 log-mel spectrograms (channel 0 only, float32 base64).
        let replayBank: [String: [String]]
    }

    private let lock = NSLock()
    private let trainQueue = DispatchQueue(label: "tech.ripka.squelch.cnn.train", qos: .utility)
    private var isTraining = false
    private var pendingRetrain = false
    private var samplesSinceLastTrain = 0
    private var trainedWeights: Weights?
    /// Orderless per-key spectrogram replay bank (channel 0 only: H * W floats per sample).
    private var replayBank: [String: [[Float]]] = [:]

    private static let extractor = Spec2DExtractor(
        sampleRate: 48_000,
        fftSize: fftSize,
        hopSize: hopSize,
        numMels: H,
        numFrames: W,
        minHz: 60,
        maxHz: 18_000
    )

    public init() {}

    public var isReady: Bool {
        lock.lock()
        defer { lock.unlock() }
        return trainedWeights != nil
    }

    /// Adaptive blend weight for the CNN in the (CNN + LDA) ensemble.
    /// Ramps smoothly from 0.25 at 200 samples up to 0.60 once ~25+ samples/key (~750+ samples) are collected.
    public var ensembleWeight: Double {
        lock.lock()
        let n = trainedWeights?.trainedSamples ?? 0
        lock.unlock()
        guard n >= Self.minSamplesToTrain else { return 0.0 }
        let t = min(1.0, max(0.0, Double(n - Self.minSamplesToTrain) / 550.0))
        return 0.25 + 0.35 * t
    }

    public static var defaultURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Squelch", isDirectory: true)
            .appendingPathComponent("keystroke-cnn.json")
    }

    // MARK: - Data Ingestion & Background Training

    /// Adds a clean click's 32x16 mel-spectrogram to the orderless per-key replay bank
    /// and schedules background on-device CNN training once enough samples are accumulated.
    public func addSample(label: String, from samples: [Float], peakIndex: Int, triggerTrain: Bool = true) {
        let normLabel = label.lowercased()
        let ch0 = Self.extractSpecCh0(from: samples, around: peakIndex)

        lock.lock()
        var list = replayBank[normLabel] ?? []
        if list.count < Self.maxSamplesPerKey {
            list.append(ch0)
        } else {
            // Reservoir-style replacement at random slot so order is never preserved
            let slot = Int.random(in: 0..<list.count)
            list[slot] = ch0
        }
        // Keep shuffled so insertion order is never retained
        if list.count > 1 {
            let swapIdx = Int.random(in: 0..<list.count)
            list.swapAt(list.count - 1, swapIdx)
        }
        replayBank[normLabel] = list
        samplesSinceLastTrain += 1
        let total = replayBank.values.reduce(0) { $0 + $1.count }
        let shouldTrain = triggerTrain
            && total >= Self.minSamplesToTrain
            && replayBank.count >= 12
            && (trainedWeights == nil || samplesSinceLastTrain >= 150)
        if shouldTrain { samplesSinceLastTrain = 0 }
        lock.unlock()

        if shouldTrain {
            scheduleBackgroundTrain()
        }
    }

    /// Triggers an asynchronous background training pass if enough samples are present.
    public func scheduleBackgroundTrain() {
        lock.lock()
        if isTraining {
            pendingRetrain = true
            lock.unlock()
            return
        }
        let snapshot = replayBank
        let total = snapshot.values.reduce(0) { $0 + $1.count }
        guard total >= Self.minSamplesToTrain, snapshot.count >= 2 else {
            lock.unlock()
            return
        }
        isTraining = true
        pendingRetrain = false
        lock.unlock()

        trainQueue.async { [weak self] in
            guard let self else { return }
            let newWeights = Self.trainOnBank(snapshot, epochs: 32)
            self.lock.lock()
            self.trainedWeights = newWeights
            self.isTraining = false
            let runAgain = self.pendingRetrain
            self.pendingRetrain = false
            self.lock.unlock()

            try? self.save()
            if runAgain {
                self.scheduleBackgroundTrain()
            }
        }
    }

    /// Synchronous training helper (for unit tests and offline evaluation).
    public func trainSynchronously(epochs: Int = 32) {
        lock.lock()
        let snapshot = replayBank
        lock.unlock()
        guard snapshot.count >= 2, snapshot.values.reduce(0, { $0 + $1.count }) >= 4 else { return }
        let w = Self.trainOnBank(snapshot, epochs: epochs)
        lock.lock()
        trainedWeights = w
        lock.unlock()
    }

    public func reset() {
        lock.lock()
        trainedWeights = nil
        replayBank = [:]
        samplesSinceLastTrain = 0
        pendingRetrain = false
        lock.unlock()
        try? FileManager.default.removeItem(at: Self.defaultURL)
    }

    // MARK: - Inference

    /// Returns natural-log probabilities over all CNN-known classes for a raw audio slice.
    /// `slice` should be extracted with `KeystrokeClassifier.extractSlice` (55 ms, 12 ms pre-peak).
    public func predictLogProbs(forAudioSlice slice: [Float], prePeakSamples: Int = KeystrokeClassifier.slicePrePeakSamples) -> [String: Double]? {
        lock.lock()
        guard let w = trainedWeights else {
            lock.unlock()
            return nil
        }
        lock.unlock()

        let ch0 = Self.extractSpecCh0(from: slice, around: prePeakSamples)
        let x = Self.attachCoordChannel(ch0)
        let logits = Self.forwardInference(x, weights: w)
        let temp: Float = 2.5
        let scaled = logits.map { $0 / temp }
        guard let maxL = scaled.max() else { return nil }
        var sumExp: Float = 0
        for l in scaled { sumExp += exp(l - maxL) }
        let logZ = maxL + log(max(sumExp, 1e-8))
        var out: [String: Double] = [:]
        out.reserveCapacity(w.labels.count)
        for (i, lbl) in w.labels.enumerated() {
            out[lbl] = Double(scaled[i] - logZ)
        }
        return out
    }

    // MARK: - Persistence

    public func save(to url: URL = Keystroke2DCNN.defaultURL) throws {
        lock.lock()
        let w = trainedWeights
        var encodedBank: [String: [String]] = [:]
        for (k, list) in replayBank {
            encodedBank[k] = list.shuffled().map { arr in
                arr.withUnsafeBufferPointer { Data(buffer: $0).base64EncodedString() }
            }
        }
        lock.unlock()

        let bundle = StoredBundle(version: 1, weights: w, replayBank: encodedBank)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(bundle)
        try data.write(to: url, options: .atomic)
    }

    @discardableResult
    public func load(from url: URL = Keystroke2DCNN.defaultURL) -> Bool {
        guard let data = try? Data(contentsOf: url),
              let bundle = try? JSONDecoder().decode(StoredBundle.self, from: data),
              bundle.version == 1 else {
            return false
        }
        let expectedBytes = Self.H * Self.W * MemoryLayout<Float>.size
        var decodedBank: [String: [[Float]]] = [:]
        for (k, b64List) in bundle.replayBank {
            var list: [[Float]] = []
            for b64 in b64List {
                guard let raw = Data(base64Encoded: b64), raw.count == expectedBytes else { continue }
                var arr = [Float](repeating: 0, count: Self.H * Self.W)
                raw.withUnsafeBytes { ptr in
                    let f = ptr.bindMemory(to: Float.self)
                    for i in 0..<arr.count { arr[i] = f[i] }
                }
                list.append(arr)
            }
            if !list.isEmpty { decodedBank[k] = list }
        }
        lock.lock()
        trainedWeights = bundle.weights
        replayBank = decodedBank
        let total = decodedBank.values.reduce(0) { $0 + $1.count }
        let needsInitialTrain = trainedWeights == nil && total >= Self.minSamplesToTrain && decodedBank.count >= 2
        lock.unlock()
        if needsInitialTrain {
            scheduleBackgroundTrain()
        }
        return true
    }

    // MARK: - Spectrogram Helpers

    private static func extractSpecCh0(from samples: [Float], around peakIndex: Int) -> [Float] {
        var slice = [Float](repeating: 0, count: sliceSamples)
        let st = peakIndex - prePeakSamples
        for i in 0..<sliceSamples {
            let idx = st + i
            if idx >= 0 && idx < samples.count { slice[i] = samples[idx] }
        }
        return extractor.extractCh0(slice)
    }

    private static func attachCoordChannel(_ ch0: [Float]) -> [Float] {
        var out = [Float](repeating: 0, count: 2 * H * W)
        for m in 0..<H {
            let yCoord = Float(m) / Float(H - 1) * 2.0 - 1.0
            let row = m * W
            for t in 0..<W {
                out[row + t] = ch0[row + t]
                out[H * W + row + t] = yCoord
            }
        }
        return out
    }

    /// Light 1-frame time shift augmentation on a 32x16 spectrogram tensor (channel 0).
    private static func shiftTime(_ ch0: [Float], shift: Int) -> [Float] {
        if shift == 0 { return ch0 }
        var out = [Float](repeating: 0, count: H * W)
        for m in 0..<H {
            let row = m * W
            for t in 0..<W {
                let src = min(W - 1, max(0, t - shift))
                out[row + t] = ch0[row + src]
            }
        }
        return out
    }

    // MARK: - Core 2D Conv / Pool / Backprop (Accelerate BLAS)

    private static func im2col(_ input: [Float], C: Int, H: Int, W: Int) -> [Float] {
        let HW = H * W
        var col = [Float](repeating: 0, count: C * 9 * HW)
        for c in 0..<C {
            let cIn = c * HW
            for ky in 0..<3 {
                let dy = ky - 1
                for kx in 0..<3 {
                    let dx = kx - 1
                    let colRow = (c * 9 + ky * 3 + kx) * HW
                    for y in 0..<H {
                        let iy = y + dy
                        if iy < 0 || iy >= H { continue }
                        let inRow = cIn + iy * W
                        let outRow = colRow + y * W
                        for x in 0..<W {
                            let ix = x + dx
                            if ix >= 0 && ix < W { col[outRow + x] = input[inRow + ix] }
                        }
                    }
                }
            }
        }
        return col
    }

    private static func col2im(_ col: [Float], C: Int, H: Int, W: Int) -> [Float] {
        let HW = H * W
        var img = [Float](repeating: 0, count: C * HW)
        for c in 0..<C {
            let cOut = c * HW
            for ky in 0..<3 {
                let dy = ky - 1
                for kx in 0..<3 {
                    let dx = kx - 1
                    let colRow = (c * 9 + ky * 3 + kx) * HW
                    for y in 0..<H {
                        let iy = y + dy
                        if iy < 0 || iy >= H { continue }
                        let imgRow = cOut + iy * W
                        let cRow = colRow + y * W
                        for x in 0..<W {
                            let ix = x + dx
                            if ix >= 0 && ix < W { img[imgRow + ix] += col[cRow + x] }
                        }
                    }
                }
            }
        }
        return img
    }

    private static func forwardInference(_ x: [Float], weights w: Weights) -> [Float] {
        let HW = H * W
        let col1 = im2col(x, C: 2, H: H, W: W)
        var z1 = [Float](repeating: 0, count: c1 * HW)
        vDSP_mmul(w.w1, 1, col1, 1, &z1, 1, vDSP_Length(c1), vDSP_Length(HW), vDSP_Length(18))
        for c in 0..<c1 {
            let bc = w.b1[c]; let off = c * HW
            for i in 0..<HW { let v = z1[off + i] + bc; z1[off + i] = v > 0 ? v : 0 }
        }
        var p1 = [Float](repeating: 0, count: c1 * h1 * w1)
        for c in 0..<c1 {
            let inOff = c * HW; let outOff = c * h1 * w1
            for y in 0..<h1 {
                for x0 in 0..<w1 {
                    let i0 = inOff + (2 * y) * W + (2 * x0)
                    p1[outOff + y * w1 + x0] = max(max(z1[i0], z1[i0 + 1]), max(z1[i0 + W], z1[i0 + W + 1]))
                }
            }
        }
        let HW1 = h1 * w1
        let col2 = im2col(p1, C: c1, H: h1, W: w1)
        var z2 = [Float](repeating: 0, count: c2 * HW1)
        vDSP_mmul(w.w2, 1, col2, 1, &z2, 1, vDSP_Length(c2), vDSP_Length(HW1), vDSP_Length(c1 * 9))
        for c in 0..<c2 {
            let bc = w.b2[c]; let off = c * HW1
            for i in 0..<HW1 { let v = z2[off + i] + bc; z2[off + i] = v > 0 ? v : 0 }
        }
        var p2 = [Float](repeating: 0, count: flatDim)
        for c in 0..<c2 {
            let inOff = c * HW1; let outOff = c * h2 * w2
            for y in 0..<h2 {
                for x0 in 0..<w2 {
                    let i0 = inOff + (2 * y) * w1 + (2 * x0)
                    p2[outOff + y * w2 + x0] = max(max(z2[i0], z2[i0 + 1]), max(z2[i0 + w1], z2[i0 + w1 + 1]))
                }
            }
        }
        let k = w.labels.count
        var logits = [Float](repeating: 0, count: k)
        vDSP_mmul(w.w3, 1, p2, 1, &logits, 1, vDSP_Length(k), 1, vDSP_Length(flatDim))
        for c in 0..<k { logits[c] += w.b3[c] }
        return logits
    }

    private static func trainOnBank(_ bank: [String: [[Float]]], epochs: Int) -> Weights {
        let labels = bank.keys.sorted()
        let k = labels.count
        var xs: [[Float]] = []
        var ys: [Int] = []
        var classCounts = [Int](repeating: 0, count: k)
        var totalRaw = 0
        for (ci, lbl) in labels.enumerated() {
            guard let list = bank[lbl] else { continue }
            totalRaw += list.count
            classCounts[ci] = list.count
            for ch0 in list {
                xs.append(attachCoordChannel(ch0))
                ys.append(ci)
            }
        }
        // Inverse-frequency class weights (capped at 3x) so frequent keys like space/e/t never drown out rare keys.
        let avgCount = Float(max(1, totalRaw)) / Float(max(1, k))
        let rawClassWeights: [Float] = classCounts.map { c in
            min(3.0, max(0.4, avgCount / Float(max(1, c))))
        }
        let meanCW = rawClassWeights.reduce(0, +) / Float(max(1, k))
        let classWeights = rawClassWeights.map { $0 / max(meanCW, 1e-4) }

        var rng: UInt64 = 0x5EED_CAFE_1234_5678
        func randU() -> Float {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            return Float((rng >> 33) & 0xFFFF_FFFF) / Float(0xFFFF_FFFF)
        }
        func randN() -> Float {
            sqrt(-2.0 * log(max(1e-7, randU()))) * cos(2.0 * .pi * randU())
        }

        var W1 = (0..<(c1 * 18)).map { _ in randN() * sqrt(2.0 / 18.0) }
        var b1 = [Float](repeating: 0, count: c1)
        var W2 = (0..<(c2 * c1 * 9)).map { _ in randN() * sqrt(2.0 / Float(c1 * 9)) }
        var b2 = [Float](repeating: 0, count: c2)
        var W3 = (0..<(k * flatDim)).map { _ in randN() * sqrt(1.0 / Float(flatDim)) }
        var b3 = [Float](repeating: 0, count: k)

        var mW1 = [Float](repeating: 0, count: W1.count), vW1 = mW1
        var mb1 = [Float](repeating: 0, count: b1.count), vb1 = mb1
        var mW2 = [Float](repeating: 0, count: W2.count), vW2 = mW2
        var mb2 = [Float](repeating: 0, count: b2.count), vb2 = mb2
        var mW3 = [Float](repeating: 0, count: W3.count), vW3 = mW3
        var mb3 = [Float](repeating: 0, count: b3.count), vb3 = mb3

        let HW = H * W, HW1 = h1 * w1
        let n = xs.count
        var order = Array(0..<n)
        let batchSize = 16
        let baseLR: Float = 0.0025
        let wd: Float = 0.015
        var step = 0

        for ep in 0..<epochs {
            let curLR = baseLR * 0.5 * (1.0 + cos(Float.pi * Float(ep) / Float(epochs)))
            for i in stride(from: n - 1, through: 1, by: -1) {
                let j = Int(randU() * Float(i + 1)) % (i + 1)
                order.swapAt(i, j)
            }

            var bStart = 0
            while bStart < n {
                let bEnd = min(n, bStart + batchSize)
                let bs = Float(bEnd - bStart)

                var gW1 = [Float](repeating: 0, count: W1.count)
                var gb1 = [Float](repeating: 0, count: b1.count)
                var gW2 = [Float](repeating: 0, count: W2.count)
                var gb2 = [Float](repeating: 0, count: b2.count)
                var gW3 = [Float](repeating: 0, count: W3.count)
                var gb3 = [Float](repeating: 0, count: b3.count)

                for bi in bStart..<bEnd {
                    let idx = order[bi]
                    var x = xs[idx]
                    let yTrue = ys[idx]

                    // Random ±1 frame time shift + light SpecAugment on channel 0
                    let rShift = randU()
                    if rShift < 0.25 || rShift > 0.75 {
                        let sh = rShift < 0.25 ? -1 : 1
                        let shifted = shiftTime(Array(x[0..<HW]), shift: sh)
                        for i in 0..<HW { x[i] = shifted[i] }
                    }
                    if randU() < 0.45 {
                        let f0 = Int(randU() * Float(H - 3))
                        for y in f0..<min(H, f0 + 3) {
                            for t in 0..<W { x[y * W + t] = 0 }
                        }
                    }
                    if randU() < 0.45 {
                        let t0 = Int(randU() * Float(W - 2))
                        for y in 0..<H {
                            for t in t0..<min(W, t0 + 2) { x[y * W + t] = 0 }
                        }
                    }

                    // Forward
                    let col1 = im2col(x, C: 2, H: H, W: W)
                    var z1 = [Float](repeating: 0, count: c1 * HW)
                    vDSP_mmul(W1, 1, col1, 1, &z1, 1, vDSP_Length(c1), vDSP_Length(HW), vDSP_Length(18))
                    for c in 0..<c1 {
                        let bc = b1[c]; let off = c * HW
                        for i in 0..<HW { let v = z1[off + i] + bc; z1[off + i] = v > 0 ? v : 0 }
                    }
                    var p1 = [Float](repeating: 0, count: c1 * HW1)
                    var p1Idx = [Int](repeating: 0, count: c1 * HW1)
                    for c in 0..<c1 {
                        let inOff = c * HW; let outOff = c * HW1
                        for y in 0..<h1 {
                            for x0 in 0..<w1 {
                                let i0 = inOff + (2 * y) * W + (2 * x0)
                                let i1 = i0 + 1, i2 = i0 + W, i3 = i2 + 1
                                var bestI = i0, bestV = z1[i0]
                                if z1[i1] > bestV { bestV = z1[i1]; bestI = i1 }
                                if z1[i2] > bestV { bestV = z1[i2]; bestI = i2 }
                                if z1[i3] > bestV { bestV = z1[i3]; bestI = i3 }
                                let o = outOff + y * w1 + x0
                                p1[o] = bestV; p1Idx[o] = bestI
                            }
                        }
                    }

                    let col2 = im2col(p1, C: c1, H: h1, W: w1)
                    var z2 = [Float](repeating: 0, count: c2 * HW1)
                    vDSP_mmul(W2, 1, col2, 1, &z2, 1, vDSP_Length(c2), vDSP_Length(HW1), vDSP_Length(c1 * 9))
                    for c in 0..<c2 {
                        let bc = b2[c]; let off = c * HW1
                        for i in 0..<HW1 { let v = z2[off + i] + bc; z2[off + i] = v > 0 ? v : 0 }
                    }
                    var p2 = [Float](repeating: 0, count: flatDim)
                    var p2Idx = [Int](repeating: 0, count: flatDim)
                    for c in 0..<c2 {
                        let inOff = c * HW1; let outOff = c * h2 * w2
                        for y in 0..<h2 {
                            for x0 in 0..<w2 {
                                let i0 = inOff + (2 * y) * w1 + (2 * x0)
                                let i1 = i0 + 1, i2 = i0 + w1, i3 = i2 + 1
                                var bestI = i0, bestV = z2[i0]
                                if z2[i1] > bestV { bestV = z2[i1]; bestI = i1 }
                                if z2[i2] > bestV { bestV = z2[i2]; bestI = i2 }
                                if z2[i3] > bestV { bestV = z2[i3]; bestI = i3 }
                                let o = outOff + y * w2 + x0
                                p2[o] = bestV; p2Idx[o] = bestI
                            }
                        }
                    }

                    var dropMask = [Float](repeating: 1.0, count: flatDim)
                    let keepProb: Float = 0.70, scale: Float = 1.0 / keepProb
                    for i in 0..<flatDim {
                        if randU() > keepProb { dropMask[i] = 0; p2[i] = 0 }
                        else { dropMask[i] = scale; p2[i] *= scale }
                    }

                    var logits = [Float](repeating: 0, count: k)
                    vDSP_mmul(W3, 1, p2, 1, &logits, 1, vDSP_Length(k), 1, vDSP_Length(flatDim))
                    for c in 0..<k { logits[c] += b3[c] }

                    // Backward
                    let maxL = logits.max() ?? 0
                    let probs = logits.map { exp($0 - maxL) }
                    let sumP = probs.reduce(0, +)
                    let smooth: Float = 0.05
                    let sampleWeight = classWeights[yTrue]
                    var dLogits = [Float](repeating: 0, count: k)
                    for c in 0..<k {
                        let target = (c == yTrue) ? (1.0 - smooth) : (smooth / Float(max(1, k - 1)))
                        dLogits[c] = (probs[c] / sumP - target) * sampleWeight / bs
                        gb3[c] += dLogits[c]
                    }
                    // gW3 += dLogits * p2^T
                    for c in 0..<k {
                        var dl = dLogits[c]
                        gW3.withUnsafeMutableBufferPointer { dst in
                            vDSP_vsma(p2, 1, &dl, dst.baseAddress!.advanced(by: c * flatDim), 1, dst.baseAddress!.advanced(by: c * flatDim), 1, vDSP_Length(flatDim))
                        }
                    }
                    // dp2 = W3^T * dLogits * dropMask
                    var dp2 = [Float](repeating: 0, count: flatDim)
                    for c in 0..<k {
                        var dl = dLogits[c]
                        W3.withUnsafeBufferPointer { wPtr in
                            vDSP_vsma(wPtr.baseAddress!.advanced(by: c * flatDim), 1, &dl, dp2, 1, &dp2, 1, vDSP_Length(flatDim))
                        }
                    }
                    vDSP_vmul(dp2, 1, dropMask, 1, &dp2, 1, vDSP_Length(flatDim))

                    var dz2 = [Float](repeating: 0, count: c2 * HW1)
                    for i in 0..<flatDim {
                        let src = p2Idx[i]
                        if z2[src] > 0 { dz2[src] += dp2[i] }
                    }
                    for c in 0..<c2 {
                        var s: Float = 0
                        dz2.withUnsafeBufferPointer { vDSP_sve($0.baseAddress!.advanced(by: c * HW1), 1, &s, vDSP_Length(HW1)) }
                        gb2[c] += s
                    }
                    // gW2 += dz2 * col2^T
                    var col2T = [Float](repeating: 0, count: col2.count)
                    vDSP_mtrans(col2, 1, &col2T, 1, vDSP_Length(HW1), vDSP_Length(c1 * 9))
                    var tmpGW2 = [Float](repeating: 0, count: gW2.count)
                    vDSP_mmul(dz2, 1, col2T, 1, &tmpGW2, 1, vDSP_Length(c2), vDSP_Length(c1 * 9), vDSP_Length(HW1))
                    vDSP_vadd(gW2, 1, tmpGW2, 1, &gW2, 1, vDSP_Length(gW2.count))

                    // dcol2 = W2^T * dz2
                    var W2T = [Float](repeating: 0, count: W2.count)
                    vDSP_mtrans(W2, 1, &W2T, 1, vDSP_Length(c1 * 9), vDSP_Length(c2))
                    var dcol2 = [Float](repeating: 0, count: c1 * 9 * HW1)
                    vDSP_mmul(W2T, 1, dz2, 1, &dcol2, 1, vDSP_Length(c1 * 9), vDSP_Length(HW1), vDSP_Length(c2))
                    let dp1 = col2im(dcol2, C: c1, H: h1, W: w1)

                    var dz1 = [Float](repeating: 0, count: c1 * HW)
                    for i in 0..<dp1.count {
                        let src = p1Idx[i]
                        if z1[src] > 0 { dz1[src] += dp1[i] }
                    }
                    for c in 0..<c1 {
                        var s: Float = 0
                        dz1.withUnsafeBufferPointer { vDSP_sve($0.baseAddress!.advanced(by: c * HW), 1, &s, vDSP_Length(HW)) }
                        gb1[c] += s
                    }
                    var col1T = [Float](repeating: 0, count: col1.count)
                    vDSP_mtrans(col1, 1, &col1T, 1, vDSP_Length(HW), vDSP_Length(18))
                    var tmpGW1 = [Float](repeating: 0, count: gW1.count)
                    vDSP_mmul(dz1, 1, col1T, 1, &tmpGW1, 1, vDSP_Length(c1), vDSP_Length(18), vDSP_Length(HW))
                    vDSP_vadd(gW1, 1, tmpGW1, 1, &gW1, 1, vDSP_Length(gW1.count))
                }

                step += 1
                let b1t = 1.0 - pow(Float(0.9), Float(step))
                let b2t = 1.0 - pow(Float(0.999), Float(step))
                func adamW(_ w: inout [Float], _ m: inout [Float], _ v: inout [Float], _ g: [Float], decay: Float) {
                    for i in 0..<w.count {
                        let gi = g[i]
                        m[i] = 0.9 * m[i] + 0.1 * gi
                        v[i] = 0.999 * v[i] + 0.001 * gi * gi
                        w[i] = w[i] * (1.0 - curLR * decay) - curLR * (m[i] / b1t) / (sqrt(v[i] / b2t) + 1e-8)
                    }
                }
                adamW(&W1, &mW1, &vW1, gW1, decay: wd)
                adamW(&b1, &mb1, &vb1, gb1, decay: 0)
                adamW(&W2, &mW2, &vW2, gW2, decay: wd)
                adamW(&b2, &mb2, &vb2, gb2, decay: 0)
                adamW(&W3, &mW3, &vW3, gW3, decay: wd)
                adamW(&b3, &mb3, &vb3, gb3, decay: 0)

                bStart = bEnd
            }
        }

        return Weights(labels: labels, w1: W1, b1: b1, w2: W2, b2: b2, w3: W3, b3: b3, trainedSamples: totalRaw)
    }
}

// MARK: - 2D Spectrogram Extractor (32 mels x 16 frames)

private final class Spec2DExtractor: @unchecked Sendable {
    let fftSize: Int
    let halfFFT: Int
    let hopSize: Int
    let numMels: Int
    let numFrames: Int
    let log2n: vDSP_Length
    let hann: [Float]
    let bank: [[Float]]

    init(sampleRate: Double, fftSize: Int, hopSize: Int, numMels: Int, numFrames: Int, minHz: Double, maxHz: Double) {
        self.fftSize = fftSize
        self.halfFFT = fftSize / 2
        self.hopSize = hopSize
        self.numMels = numMels
        self.numFrames = numFrames
        self.log2n = vDSP_Length(log2(Double(fftSize)))

        var w = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&w, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))
        self.hann = w

        func hzToMel(_ hz: Double) -> Double { 2595.0 * log10(1.0 + hz / 700.0) }
        func melToHz(_ mel: Double) -> Double { 700.0 * (pow(10.0, mel / 2595.0) - 1.0) }
        let minM = hzToMel(minHz), maxM = hzToMel(min(maxHz, sampleRate * 0.49))
        let pts = (0...(numMels + 1)).map { minM + (maxM - minM) * Double($0) / Double(numMels + 1) }
        let bins = pts.map { min(fftSize / 2, max(0, Int(floor((Double(fftSize) + 1.0) * melToHz($0) / sampleRate)))) }
        var b = [[Float]](repeating: [Float](repeating: 0, count: fftSize / 2 + 1), count: numMels)
        for m in 0..<numMels {
            let l = bins[m], c = max(l + 1, bins[m + 1]), r = max(c + 1, bins[m + 2])
            for k in l..<c where k <= fftSize / 2 { b[m][k] = Float(k - l) / Float(c - l) }
            for k in c..<r where k <= fftSize / 2 { b[m][k] = Float(r - k) / Float(r - c) }
        }
        self.bank = b
    }

    func extractCh0(_ slice: [Float]) -> [Float] {
        var x = [Float](repeating: 0, count: max(slice.count, fftSize))
        var prev: Float = 0, sumSq: Float = 0
        for i in 0..<slice.count {
            let v = slice[i] - 0.95 * prev; prev = slice[i]; x[i] = v; sumSq += v * v
        }
        let rms = sqrt(sumSq / Float(max(1, slice.count)))
        if rms > 1e-6 { var inv = 1.0 / rms; vDSP_vsmul(x, 1, &inv, &x, 1, vDSP_Length(x.count)) }

        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
            return [Float](repeating: 0, count: numMels * numFrames)
        }
        defer { vDSP_destroy_fftsetup(setup) }

        var win = [Float](repeating: 0, count: fftSize)
        var rp = [Float](repeating: 0, count: halfFFT)
        var ip = [Float](repeating: 0, count: halfFFT)
        var pwr = [Float](repeating: 0, count: halfFFT + 1)
        var ch0 = [Float](repeating: 0, count: numMels * numFrames)

        for t in 0..<numFrames {
            let off = t * hopSize
            for i in 0..<fftSize { win[i] = (off + i < x.count ? x[off + i] : 0) * hann[i] }
            for i in 0..<halfFFT { rp[i] = win[2 * i]; ip[i] = win[2 * i + 1] }
            rp.withUnsafeMutableBufferPointer { rb in
                ip.withUnsafeMutableBufferPointer { ib in
                    var split = DSPSplitComplex(realp: rb.baseAddress!, imagp: ib.baseAddress!)
                    vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                    pwr[0] = rb[0] * rb[0]; pwr[halfFFT] = ib[0] * ib[0]
                    for k in 1..<halfFFT { pwr[k] = rb[k] * rb[k] + ib[k] * ib[k] }
                }
            }
            for m in 0..<numMels {
                var e: Float = 0
                vDSP_dotpr(pwr, 1, bank[m], 1, &e, vDSP_Length(halfFFT + 1))
                ch0[m * numFrames + t] = log(e + 1e-6)
            }
        }

        let mean = ch0.reduce(0, +) / Float(ch0.count)
        let varV = ch0.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Float(ch0.count)
        let invS = 1.0 / max(sqrt(varV), 1e-4)
        for i in 0..<ch0.count { ch0[i] = (ch0[i] - mean) * invS }
        return ch0
    }
}
