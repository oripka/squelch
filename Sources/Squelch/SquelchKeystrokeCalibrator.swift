import AppKit
import AVFoundation
import CoreAudio
import CoreMedia
import Foundation
import Observation
import SquelchCore

/// Local per-keyboard calibration: learns from keys typed into Squelch's own windows only.
///
/// Audio lives in a 1.5-second in-memory ring buffer and the typed text is never written. What is stored:
/// a sound profile per key, key counts, and counts of the letter sequences (up to 3 letters) that were typed.
@Observable
final class SquelchKeystrokeCalibrator: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    static let shared = SquelchKeystrokeCalibrator()

    /// `--developer` (or `SQUELCH_DEV=1`): practice recordings, keeping temporary test clips without asking,
    /// and listening to keys in other apps where macOS allows it.
    static let developerMode = CommandLine.arguments.contains("--developer")
        || collectClicks
        || ProcessInfo.processInfo.environment["SQUELCH_DEV"] == "1"
        || UserDefaults.standard.bool(forKey: "squelch.developer")

    private(set) var isRunning: Bool = false
    /// When true, learns and attacks with a clean in-memory session model without touching the saved long-term model.
    private(set) var useFreshModel: Bool = false
    private(set) var readiness: KeystrokeClassifier.Readiness
    private(set) var sampleCounts: [String: Int]
    private(set) var sessionCaptured: Int = 0
    private(set) var sessionSkippedNoisy: Int = 0
    private(set) var lastEventNote: String = ""
    private(set) var status: String = ""

    @ObservationIgnored private let persistentClassifier = KeystrokeClassifier()
    @ObservationIgnored private let sessionClassifier = KeystrokeClassifier()
    var classifier: KeystrokeClassifier { useFreshModel ? sessionClassifier : persistentClassifier }
    @ObservationIgnored private let queue = DispatchQueue(label: "tech.ripka.squelch.calibrate", qos: .userInitiated)
    @ObservationIgnored private var session: AVCaptureSession?
    @ObservationIgnored private var globalKeyMon: Any?
    @ObservationIgnored private var localKeyMon: Any?

    // 1.5-second rolling mono 48 kHz PCM ring buffer (in-memory only, zeroed on stop)
    @ObservationIgnored private let ringCapacity = 72_000
    @ObservationIgnored private var ringBuffer: [Float]
    @ObservationIgnored private var ringWritePos: Int = 0
    @ObservationIgnored private var ringTotalWritten: Int = 0
    @ObservationIgnored private var unsavedCaptures: Int = 0

    private override init() {
        self.ringBuffer = [Float](repeating: 0, count: 72_000)
        _ = persistentClassifier.load()
        self.readiness = persistentClassifier.readiness()
        self.sampleCounts = persistentClassifier.sampleCounts()
        super.init()
    }

    /// Switches between the saved long-term keyboard model and a fresh in-memory session model.
    func setUseFreshModel(_ fresh: Bool) {
        if fresh {
            sessionClassifier.reset()
        }
        useFreshModel = fresh
        clearLiveTrail()
        variantScore = [0.5] + [Double](repeating: 0, count: Self.variants.count - 1)
        activeVariant = 0
        let active = classifier
        readiness = active.readiness()
        sampleCounts = active.sampleCounts()
        sessionCaptured = 0
        sessionSkippedNoisy = 0
        status = fresh ? "Fresh session model (long-term model untouched)." : readiness.summaryText
    }

    // MARK: - Live attacker: guess first, then learn

    /// The last keys as (what was typed, what the attacker guessed from the sound alone before being told).
    /// Kept in memory only, capped at 28 keys, cleared when listening stops.
    private(set) var liveTrail: [(typed: String, guessed: String?)] = []
    /// Per key in `liveTrail`: the candidate keys the sound model offered before it was told the key.
    @ObservationIgnored private var liveCands: [[KeystrokeLanguageModel.Candidate]] = []
    @ObservationIgnored private var liveSeqs: [Int] = []
    @ObservationIgnored private var nextLiveSeq: Int = 0
    /// How many keys later a guess counts as final: the language correction may still revise it until then.
    private static let settleLag = 4
    private(set) var liveGuessed = 0
    private(set) var liveCorrect = 0
    /// Accuracy over the most recent guesses, so it shows the attacker getting better.
    var liveRecentAccuracy: (right: Int, of: Int)? {
        let scored = liveTrail.suffix(20).filter { $0.guessed != nil }
        guard !scored.isEmpty else { return nil }
        return (scored.filter { $0.guessed == $0.typed }.count, scored.count)
    }

    /// 1 for a right guess, 0 for a wrong one, in order, for this listening session (max 2000 keys).
    private(set) var liveOutcomes: [UInt8] = []
    /// Share of right guesses over a sliding window of 20 keys: one point per key, to draw the climb.
    var liveAccuracyCurve: [Double] {
        let n = liveOutcomes.count
        guard n >= 5 else { return [] }
        var out: [Double] = []
        out.reserveCapacity(n)
        var sum = 0
        for i in 0..<n {
            sum += Int(liveOutcomes[i])
            if i >= 20 { sum -= Int(liveOutcomes[i - 20]) }
            if i >= 4 { out.append(Double(sum) / Double(min(i + 1, 20))) }
        }
        return out
    }

    /// Every settled guess of this listening session as (typed, guessed), in memory only, for the
    /// analysis shown when a test is finished.
    @ObservationIgnored private(set) var sessionPairs: [(typed: String, guessed: String)] = []

    func clearLiveTrail() {
        sessionPairs = []
        writeDiagnostics()
        diag = []
        diagTrailIndex = []
        variantHits = [Int](repeating: 0, count: Self.variants.count)
        liveOutcomes = []
        liveCands = []
        liveSeqs = []
        nextLiveSeq = 0
        liveTrail = []
        liveGuessed = 0
        liveCorrect = 0
    }

    // MARK: - Practice recording (opt-in, for tuning the attacker)

    /// The one place Squelch writes sound and typed keys to disk, and only after the user starts it:
    /// a folder on the Desktop with `audio.wav` and `keys.json`, used to measure attacker changes.
    private(set) var practiceActive = false
    private(set) var practiceSeconds = 0
    private(set) var practiceKeyCount = 0
    private(set) var practiceSavedTo = ""
    @ObservationIgnored private var practiceRecording = false
    @ObservationIgnored private var practiceSamples: [Float] = []
    @ObservationIgnored private var practiceT0: Double?
    @ObservationIgnored private var practiceKeys: [(t: Double, type: String, key: String)] = []
    private static let practiceMaxSamples = 48_000 * 600

    func startPractice() {
        guard !practiceActive else { return }
        if !isRunning { start() }
        guard isRunning else { return }
        practiceActive = true
        practiceSeconds = 0
        practiceKeyCount = 0
        practiceSavedTo = ""
        queue.async { [weak self] in
            guard let self else { return }
            self.practiceSamples = []
            self.practiceSamples.reserveCapacity(48_000 * 240)
            self.practiceKeys = []
            self.practiceT0 = nil
            self.practiceRecording = true
        }
    }

    func stopPractice() {
        guard practiceActive else { return }
        queue.async { [weak self] in self?.finishPracticeOnQueue() }
    }

    private func finishPracticeOnQueue() {
        guard practiceRecording else { return }
        practiceRecording = false
        let samples = practiceSamples
        let keys = practiceKeys
        let t0 = practiceT0 ?? 0
        practiceSamples = []
        practiceKeys = []
        practiceT0 = nil

        let fmt = DateFormatter()
        fmt.dateFormat = "HHmmss"
        let folder = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop/Squelch-Practice-\(fmt.string(from: Date()))", isDirectory: true)
        var saved = ""
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Self.wavData(samples).write(to: folder.appendingPathComponent("audio.wav"))
            let events = keys.map { ["t": (($0.t - t0) * 10_000).rounded() / 10_000, "type": $0.type, "key": $0.key] as [String: Any] }
            let doc: [String: Any] = [
                "clock": "seconds from the first sample of audio.wav",
                "sampleRate": 48_000,
                "events": events,
            ]
            try JSONSerialization.data(withJSONObject: doc, options: [.prettyPrinted, .sortedKeys])
                .write(to: folder.appendingPathComponent("keys.json"))
            saved = folder.lastPathComponent
        } catch {
            saved = ""
        }
        DispatchQueue.main.async {
            self.practiceActive = false
            self.practiceSavedTo = saved.isEmpty ? "Could not save the practice recording." : "Saved to \(saved) on the Desktop."
        }
    }

    private static func wavData(_ samples: [Float]) -> Data {
        var d = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        let bytes = UInt32(samples.count * 4)
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + bytes); d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(3); u16(1); u32(48_000); u32(48_000 * 4); u16(4); u16(32)
        d.append(contentsOf: Array("data".utf8)); u32(bytes)
        samples.withUnsafeBufferPointer { d.append(UnsafeBufferPointer(rebasing: $0[...])) }
        return d
    }

    private func logPracticeKey(_ ev: NSEvent) {
        let type = ev.type == .keyUp ? "up" : (ev.isARepeat ? "repeat" : "down")
        let mods = ev.modifierFlags.intersection([.command, .control, .option])
        let key: String
        if !mods.isEmpty { key = "other" }
        else if let k = Self.normalizedCalibrationKey(ev.charactersIgnoringModifiers, keyCode: ev.keyCode) { key = k }
        else if ev.keyCode == 51 { key = "backspace" }
        else if ev.keyCode == 36 { key = "enter" }
        else if let c = ev.charactersIgnoringModifiers?.lowercased(), c.count == 1, c.unicodeScalars.allSatisfy({ $0.value > 32 && $0.value != 127 && !(0xF700...0xF8FF).contains($0.value) }) { key = c }
        else { key = "other" }
        let t = ev.timestamp
        queue.async { [weak self] in
            guard let self, self.practiceRecording else { return }
            self.practiceKeys.append((t, type, key))
            if type == "down" {
                let n = self.practiceKeys.filter { $0.type == "down" }.count
                DispatchQueue.main.async { self.practiceKeyCount = n }
            }
        }
    }

    // MARK: - Learning by itself

    @ObservationIgnored private var autoTimer: Timer?
    @ObservationIgnored private var autoStarted = false
    @ObservationIgnored private var liveTestActive = false

    /// Learns the keyboard without any button: whenever Squelch Mic already has the microphone open
    /// (so no extra microphone use). It keeps guessing and learning during a test recording too, so the
    /// guesses show up while you type. It never asks for microphone access on its own.
    func enableAutoLearning() {
        guard autoTimer == nil else { return }
        let t = Timer(timeInterval: 4.0, repeats: true) { [weak self] _ in self?.autoSync() }
        RunLoop.main.add(t, forMode: .common)
        autoTimer = t
        autoSync()
    }

    private func autoSync() {
        let wanted = SquelchMicHost.shared.running
            && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            && !SquelchMicHost.shared.resolvedInputMuted
        if practiceActive || liveTestActive || SquelchCompareRecorder.shared.isRecording { return }
        if wanted, !isRunning {
            start()
            autoStarted = isRunning
        } else if !wanted, isRunning, autoStarted {
            stop()
            autoStarted = false
        }
    }

    /// After a test was scored, learn from its raw clip too: the keys typed (in memory only) label the clicks.
    /// Runs on the calibrator queue; keeps only the model statistics, like live learning.
    func learn(fromClip samples: [Float], keyDowns: [(time: Double, label: String)]) {
        queue.async { [weak self] in
            guard let self else { return }
            let sr = KeystrokeClassifier.sampleRate
            let windowLen = Int(0.260 * sr)
            let before = windowLen - Int(0.115 * sr)
            var added = 0
            for key in keyDowns where key.label.count == 1 {
                let start = Int(key.time * sr) - before
                guard start >= 0, start + windowLen <= samples.count else { continue }
                let window = Array(samples[start..<(start + windowLen)])
                let searchStart = max(0, before - Int(0.022 * sr))
                let searchEnd = min(windowLen, before + Int(0.025 * sr))
                let peak = KeystrokeClassifier.refineClickPeak(in: window, searchStart: searchStart, searchEnd: searchEnd)
                guard KeystrokeClassifier.evaluateClickCleanliness(samples: window, peakIndex: peak).isLearnable else { continue }
                self.classifier.addSample(label: key.label, from: window, peakIndex: peak, refitImmediately: false)
                added += 1
            }
            guard added > 0 else { return }
            self.classifier.refit()
            if !self.useFreshModel {
                try? self.persistentClassifier.save()
            }
            let r = self.classifier.readiness()
            let c = self.classifier.sampleCounts()
            DispatchQueue.main.async {
                self.readiness = r
                self.sampleCounts = c
            }
        }
    }

    /// Starts live keystroke guessing driven by `SquelchCompareRecorder`'s raw audio stream, without opening
    /// a second microphone capture session and without training on the take before it is scored.
    func beginLiveTestTake() {
        clearLiveTrail()
        queue.async { [weak self] in
            guard let self else { return }
            self.liveTestActive = true
            self.ringBuffer = [Float](repeating: 0, count: self.ringCapacity)
            self.ringWritePos = 0
            self.ringTotalWritten = 0
        }
    }

    func feedLiveTestAudio(_ samples: [Float]) {
        queue.async { [weak self] in
            guard let self, self.liveTestActive else { return }
            for s in samples {
                self.ringBuffer[self.ringWritePos] = s
                self.ringWritePos += 1
                if self.ringWritePos >= self.ringCapacity { self.ringWritePos = 0 }
            }
            self.ringTotalWritten += samples.count
        }
    }

    func guessLiveTestKey(_ ev: NSEvent) {
        guard !ev.isARepeat else { return }
        let mods = ev.modifierFlags.intersection([.command, .control, .option])
        guard mods.isEmpty,
              let label = Self.normalizedCalibrationKey(ev.characters(byApplyingModifiers: []), keyCode: ev.keyCode) else { return }
        DispatchQueue.main.async {
            let seq = self.nextLiveSeq
            self.nextLiveSeq += 1
            self.appendPendingLiveKey(seq: seq, label: label)
            self.queue.asyncAfter(deadline: .now() + 0.115) { [weak self] in
                guard let self, self.liveTestActive else { return }
                self.extractAndGuessOnly(seq: seq, label: label)
            }
        }
    }

    func endLiveTestTake() {
        queue.async { [weak self] in
            guard let self else { return }
            self.liveTestActive = false
            self.ringBuffer = [Float](repeating: 0, count: self.ringCapacity)
            self.ringWritePos = 0
            self.ringTotalWritten = 0
        }
    }

    private func appendPendingLiveKey(seq: Int, label: String) {
        liveTrail.append((label, nil))
        liveCands.append([])
        liveSeqs.append(seq)
        diagTrailIndex.append(-1)
        if liveTrail.count > 28 {
            let drop = liveTrail.count - 28
            liveTrail.removeFirst(drop)
            liveCands.removeFirst(drop)
            liveSeqs.removeFirst(drop)
            diagTrailIndex.removeFirst(drop)
        }
    }

    private func extractAndGuessOnly(seq: Int, label: String) {
        let windowLen = Int(0.260 * KeystrokeClassifier.sampleRate)
        guard ringTotalWritten >= windowLen else { return }
        var window = [Float](repeating: 0, count: windowLen)
        var readPos = ringWritePos - windowLen
        if readPos < 0 { readPos += ringCapacity }
        for i in 0..<windowLen {
            window[i] = ringBuffer[readPos]
            readPos += 1
            if readPos >= ringCapacity { readPos = 0 }
        }
        let keyDownIdx = windowLen - Int(0.115 * KeystrokeClassifier.sampleRate)
        let searchStart = max(0, keyDownIdx - Int(0.022 * KeystrokeClassifier.sampleRate))
        let searchEnd = min(windowLen, keyDownIdx + Int(0.025 * KeystrokeClassifier.sampleRate))
        let peakIdx = KeystrokeClassifier.refineClickPeak(in: window, searchStart: searchStart, searchEnd: searchEnd)
        let clickSlice = KeystrokeClassifier.extractSlice(from: window, around: peakIdx)
        let cands = classifier.readiness().isUsable
            ? classifier.candidates(slice: clickSlice, k: 64, temperature: 1)
            : []
        DispatchQueue.main.async {
            self.resolvePendingLiveKey(seq: seq, label: label, cands: cands)
        }
    }

    private func resolvePendingLiveKey(seq: Int, label: String, cands: [KeystrokeLanguageModel.Candidate]) {
        guard let idx = liveSeqs.firstIndex(of: seq) else { return }
        liveCands[idx] = cands
        if !cands.isEmpty {
            let rank = (cands.firstIndex { $0.label == label } ?? -1) + 1
            diag.append((rank, true, nil))
            diagTrailIndex[idx] = diag.count - 1
        }
        let resolvedEnd = (liveCands.lastIndex { !$0.isEmpty }).map { $0 + 1 } ?? 0
        guard resolvedEnd > 0 else { return }
        let activeCands = Array(liveCands[..<resolvedEnd])
        var decoded: [[String]] = []
        let byWords = KeystrokeWordDecoder.shared.decode(activeCands, strengths: [.careful, .strong])
        for v in Self.variants {
            if v.weight == 0 {
                decoded.append(activeCands.map { $0.first?.label ?? "" })
            } else if v.weight < 0 {
                decoded.append(byWords[v.weight < -1.5 ? 1 : 0])
            } else {
                decoded.append(KeystrokeLanguageModel.shared.decode(activeCands, letterWeight: v.weight, temperature: v.temperature, beamWidth: 40))
            }
        }
        let best = variantScore.indices.max { variantScore[$0] < variantScore[$1] } ?? 0
        activeVariant = best
        for i in 0..<resolvedEnd where !liveCands[i].isEmpty {
            liveTrail[i].guessed = decoded[best][i]
        }
        let settled = resolvedEnd - 1 - Self.settleLag
        if settled >= 0, settled == idx - Self.settleLag, !liveCands[settled].isEmpty {
            for v in Self.variants.indices {
                let hit = decoded[v][settled] == liveTrail[settled].typed
                variantScore[v] = variantScore[v] * 0.985 + (hit ? 1 : 0)
                variantHits[v] += hit ? 1 : 0
            }
            if let g = liveTrail[settled].guessed {
                let hit = g == liveTrail[settled].typed
                if sessionPairs.count < 20_000 { sessionPairs.append((liveTrail[settled].typed, g)) }
                if diagTrailIndex[settled] >= 0 { diag[diagTrailIndex[settled]].lmHit = hit }
                liveOutcomes.append(hit ? 1 : 0)
                if liveOutcomes.count > 2000 { liveOutcomes.removeFirst() }
                liveGuessed += 1
                if hit { liveCorrect += 1 }
            }
        }
    }

    // MARK: - Public Controls

    func start() {
        if isRunning { return }

        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            break
        case .notDetermined:
            status = "Waiting for microphone access…"
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if granted {
                        self.start()
                    } else {
                        self.status = "Allow microphone access in System Settings › Privacy & Security."
                    }
                }
            }
            return
        default:
            status = "Allow microphone access in System Settings › Privacy & Security."
            return
        }

        if SquelchMicHost.shared.resolvedInputMuted {
            status = "\(SquelchMicHost.shared.resolvedInput?.name ?? "The microphone") is muted in macOS. Unmute it first."
            return
        }

        sessionCaptured = 0
        sessionSkippedNoisy = 0
        lastEventNote = ""
        isRunning = true
        status = "Calibration active. Type while a Squelch window is in front; faint clicks and clicks under speech are skipped."

        installKeyMonitors()

        queue.async { [weak self] in
            guard let self else { return }
            self.ringBuffer = [Float](repeating: 0, count: self.ringCapacity)
            self.ringWritePos = 0
            self.ringTotalWritten = 0
            self.unsavedCaptures = 0

            guard self.configureAudioSession() else {
                DispatchQueue.main.async {
                    self.isRunning = false
                    self.removeKeyMonitors()
                    self.status = "No physical microphone available for calibration."
                }
                return
            }
            self.session?.startRunning()
        }
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        removeKeyMonitors()
        queue.async { [weak self] in
            guard let self else { return }
            self.session?.stopRunning()
            self.session = nil
            self.flushClicks()
            self.finishPracticeOnQueue()
            self.flushClicks()
            DispatchQueue.main.async { self.clearLiveTrail() }
            // Immediately wipe transient in-memory audio buffer
            self.ringBuffer = [Float](repeating: 0, count: self.ringCapacity)
            self.ringWritePos = 0
            self.ringTotalWritten = 0
            if self.unsavedCaptures > 0 {
                self.classifier.refit()
                if !self.useFreshModel {
                    try? self.persistentClassifier.save()
                }
                self.unsavedCaptures = 0
            }
            let r = self.classifier.readiness()
            let c = self.classifier.sampleCounts()
            DispatchQueue.main.async {
                self.readiness = r
                self.sampleCounts = c
                self.status = r.summaryText
            }
        }
    }

    func resetModel() {
        stop()
        queue.async { [weak self] in
            guard let self else { return }
            if self.useFreshModel {
                self.sessionClassifier.reset()
            } else {
                self.persistentClassifier.reset()
                KeystrokeLanguageModel.shared.reset()
                try? FileManager.default.removeItem(at: KeystrokeClassifier.defaultModelURL)
            }
            let r = self.classifier.readiness()
            let c = self.classifier.sampleCounts()
            DispatchQueue.main.async {
                self.readiness = r
                self.sampleCounts = c
                self.sessionCaptured = 0
                self.sessionSkippedNoisy = 0
                self.lastEventNote = ""
                self.status = self.useFreshModel ? "Fresh session model cleared." : "Long-term model cleared."
            }
        }
    }

    private func configureAudioSession() -> Bool {
        let cap = AVCaptureSession()
        cap.beginConfiguration()

        let micDiscovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        )
        let physicalMics = micDiscovery.devices.filter {
            $0.uniqueID != SquelchIdentity.squelch.micDeviceUID
                && $0.uniqueID != SquelchIdentity.podium.micDeviceUID
        }
        let usableMics = physicalMics.filter {
            $0.transportType != Int32(bitPattern: kAudioDeviceTransportTypeVirtual)
                && $0.transportType != Int32(bitPattern: kAudioDeviceTransportTypeBluetooth)
                && $0.transportType != Int32(bitPattern: kAudioDeviceTransportTypeBluetoothLE)
        }
        let liveMicUID = SquelchMicHost.shared.resolvedInput?.uid
        guard let micDev = physicalMics.first(where: { $0.uniqueID == liveMicUID })
                ?? usableMics.first(where: { $0.transportType == Int32(bitPattern: kAudioDeviceTransportTypeBuiltIn) })
                ?? usableMics.first,
              let micIn = try? AVCaptureDeviceInput(device: micDev),
              cap.canAddInput(micIn) else {
            cap.commitConfiguration()
            return false
        }
        cap.addInput(micIn)

        let aOut = AVCaptureAudioDataOutput()
        aOut.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: KeystrokeClassifier.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
        ]
        aOut.setSampleBufferDelegate(self, queue: queue)
        guard cap.canAddOutput(aOut) else {
            cap.commitConfiguration()
            return false
        }
        cap.addOutput(aOut)
        cap.commitConfiguration()
        self.session = cap
        return true
    }

    // MARK: - Audio Ring Buffer Delegate

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        var len = 0
        var ptr: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &len, dataPointerOut: &ptr) == kCMBlockBufferNoErr,
              let ptr, len >= MemoryLayout<Float>.size else { return }

        let count = len / MemoryLayout<Float>.size
        if practiceRecording {
            if practiceT0 == nil { practiceT0 = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer)) }
            ptr.withMemoryRebound(to: Float.self, capacity: count) { practiceSamples.append(contentsOf: UnsafeBufferPointer(start: $0, count: count)) }
            let secs = practiceSamples.count / 48_000
            if secs != practiceSeconds { DispatchQueue.main.async { self.practiceSeconds = secs } }
            if practiceSamples.count >= Self.practiceMaxSamples { finishPracticeOnQueue() }
        }
        ptr.withMemoryRebound(to: Float.self, capacity: count) { floats in
            for i in 0..<count {
                ringBuffer[ringWritePos] = floats[i]
                ringWritePos += 1
                if ringWritePos >= ringCapacity { ringWritePos = 0 }
            }
            ringTotalWritten += count
        }
    }

    // MARK: - Key Monitors & Clean Slice Extraction

    private func installKeyMonitors() {
        removeKeyMonitors()
        // Never learn from other apps on a user's Mac, whatever permissions it has.
        if Self.developerMode {
            globalKeyMon = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] ev in
            self?.handleKey(ev)
        }
        }
        localKeyMon = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] ev in
            self?.handleKey(ev)
            return ev
        }
    }

    private func removeKeyMonitors() {
        if let m = globalKeyMon { NSEvent.removeMonitor(m); globalKeyMon = nil }
        if let m = localKeyMon { NSEvent.removeMonitor(m); localKeyMon = nil }
    }

    private func handleKey(_ ev: NSEvent) {
        if practiceActive { logPracticeKey(ev) }
        if ev.type == .keyDown { handleKeyDown(ev) }
        if ev.type == .keyUp, Self.collectClicks { handleKeyUpForCollection(ev) }
    }

    private func handleKeyDown(_ ev: NSEvent) {
        guard !ev.isARepeat else { return }
        // Ignore Command/Control shortcuts so we don't mix modifier combos
        let mods = ev.modifierFlags.intersection([.command, .control, .option])
        guard mods.isEmpty else { return }
        // The unshifted character names the physical key, so "1" and "!" are one key.
        guard let label = Self.normalizedCalibrationKey(ev.characters(byApplyingModifiers: []), keyCode: ev.keyCode) else { return }

        let keyCode = ev.keyCode
        if Self.collectClicks { collectDownTime[keyCode] = ev.timestamp }
        // Wait 115 ms so the full 100 ms post-click decay is in the ring buffer
        queue.asyncAfter(deadline: .now() + 0.115) { [weak self] in
            guard let self, self.session != nil else { return }
            self.extractAndTrain(label: label, keyCode: keyCode)
        }
    }

    private func extractAndTrain(label: String, keyCode: UInt16) {
        // Need at least 260 ms of audio in the ring buffer
        let windowLen = Int(0.260 * KeystrokeClassifier.sampleRate) // 12,480 samples
        guard ringTotalWritten >= windowLen else { return }

        // Copy the latest 260 ms chronologically out of the ring buffer
        var window = [Float](repeating: 0, count: windowLen)
        var readPos = ringWritePos - windowLen
        if readPos < 0 { readPos += ringCapacity }
        for i in 0..<windowLen {
            window[i] = ringBuffer[readPos]
            readPos += 1
            if readPos >= ringCapacity { readPos = 0 }
        }

        // Keydown happened ~115 ms before the end of `window` (at index ~windowLen - 5520).
        // Measured on real MacBook typing: click peaks fall in [-22 ms, +25 ms] around keyDown;
        // searching further back grabs the previous key's click during fast typing.
        let keyDownIdx = windowLen - Int(0.115 * KeystrokeClassifier.sampleRate)
        let searchStart = max(0, keyDownIdx - Int(0.022 * KeystrokeClassifier.sampleRate))
        let searchEnd = min(windowLen, keyDownIdx + Int(0.025 * KeystrokeClassifier.sampleRate))
        let peakIdx = KeystrokeClassifier.refineClickPeak(in: window, searchStart: searchStart, searchEnd: searchEnd)

        if Self.collectClicks {
            collect(label: label, window: window, peak: peakIdx)
            pendingPress[keyCode] = (label, window)
        }

        // The attacker guesses every click from its sound before it is told which key it was.
        let clickSlice = KeystrokeClassifier.extractSlice(from: window, around: peakIdx)
        let cands = classifier.readiness().isUsable
            // Every key the sound model knows, not a short list: the language correction can only bring
            // back a key that is among the candidates, and the right one is below rank six in ~15% of clicks.
            ? classifier.candidates(slice: clickSlice, k: 64, temperature: 1)
            : []
        if classifier.cnn.isReady {
            classifier.recordVerificationOutcome(trueLabel: label, slice: clickSlice)
        }

        // Every click that is not faint and has no loud sound before it is learned from; the rest are still guessed.
        let check = KeystrokeClassifier.evaluateClickCleanliness(samples: window, peakIndex: peakIdx)
        guard check.isLearnable else {
            DispatchQueue.main.async {
                self.sessionSkippedNoisy += 1
                self.lastEventNote = "Not learned: faint click or loud background (pre-noise \(Int((20 * log10(max(check.preClickRMS, 1e-6))).rounded())) dBFS)"
                self.recordLive(label: label, cands: cands, clean: false)
            }
            return
        }

        // Accumulate mel-spectrogram statistics and discard raw audio immediately
        unsavedCaptures += 1
        let shouldSave = unsavedCaptures >= 5
        // Early on every click changes the model a lot, so refit at once; later every fifth is enough.
        let refitNow = shouldSave || classifier.readiness().totalSamples < 400
        classifier.addSample(label: label, from: window, peakIndex: peakIdx, refitImmediately: refitNow)
        if shouldSave {
            if !useFreshModel {
                try? persistentClassifier.save()
            }
            unsavedCaptures = 0
        }

        let newReadiness = classifier.readiness()
        let newCounts = classifier.sampleCounts()
        let displayKey = label == " " ? "Space" : label.uppercased()

        DispatchQueue.main.async {
            self.sessionCaptured += 1
            self.recordLive(label: label, cands: cands, clean: true)
            self.readiness = newReadiness
            self.sampleCounts = newCounts
            self.lastEventNote = "Captured '\(displayKey)' (\(newCounts[label] ?? 1)/\(KeystrokeClassifier.targetSamplesPerKey))"
        }
    }

    /// Main thread: adds one typed key and the attacker's candidates to the live view and scores what has settled.
    private func recordLive(label: String, cands: [KeystrokeLanguageModel.Candidate], clean: Bool, learnTransitions: Bool = true) {
        liveTrail.append((label, cands.first?.label))
        liveCands.append(cands)
        liveSeqs.append(-1)
        if !cands.isEmpty {
            let rank = (cands.firstIndex { $0.label == label } ?? -1) + 1
            diag.append((rank, clean, nil))
            diagTrailIndex.append(diag.count - 1)
        } else {
            diagTrailIndex.append(-1)
        }
        if liveTrail.count > 28 {
            liveTrail.removeFirst(liveTrail.count - 28)
            liveCands.removeFirst(liveCands.count - 28)
            liveSeqs.removeFirst(liveSeqs.count - 28)
            diagTrailIndex.removeFirst(diagTrailIndex.count - 28)
        }
        // Language correction over the recent clicks: sounds and spelling only, never the typed keys.
        // How far to trust it is not fixed: every setting below decodes the same clicks, each is scored on
        // keys already revealed, and the one doing best so far on this keyboard is the one shown.
        let settled = liveTrail.count - 1 - Self.settleLag
        var decoded: [[String]] = []
        let byWords = KeystrokeWordDecoder.shared.decode(liveCands, strengths: [.careful, .strong])
        for v in Self.variants {
            if v.weight == 0 {
                decoded.append(liveCands.map { $0.first?.label ?? "" })
            } else if v.weight < 0 {
                decoded.append(byWords[v.weight < -1.5 ? 1 : 0])
            } else {
                decoded.append(KeystrokeLanguageModel.shared.decode(liveCands, letterWeight: v.weight, temperature: v.temperature, beamWidth: 40))
            }
        }
        let best = variantScore.indices.max { variantScore[$0] < variantScore[$1] } ?? 0
        activeVariant = best
        for i in liveTrail.indices where !liveCands[i].isEmpty {
            liveTrail[i].guessed = decoded[best][i]
        }
        if settled >= 0, !liveCands[settled].isEmpty {
            for v in Self.variants.indices {
                let hit = decoded[v][settled] == liveTrail[settled].typed
                variantScore[v] = variantScore[v] * 0.985 + (hit ? 1 : 0)
                variantHits[v] += hit ? 1 : 0
            }
        }
        // A guess is scored once it is `settleLag` keys old and can no longer change much.
        if settled >= 0, let g = liveTrail[settled].guessed {
            let hit = g == liveTrail[settled].typed
            if learnTransitions {
                // Feed the revealed character to the self-learned, language-independent transition model
                KeystrokeLanguageModel.shared.observe(liveTrail[settled].typed)
            }
            if sessionPairs.count < 20_000 { sessionPairs.append((liveTrail[settled].typed, g)) }
            if diagTrailIndex[settled] >= 0 { diag[diagTrailIndex[settled]].lmHit = hit }
            liveOutcomes.append(hit ? 1 : 0)
            if liveOutcomes.count > 2000 { liveOutcomes.removeFirst() }
            liveGuessed += 1
            if hit { liveCorrect += 1 }
            if liveGuessed % 50 == 0 { writeDiagnostics() }
        }
    }

    // MARK: - Development only: labelled click collection (launch argument --collect-clicks)

    /// Off in every normal launch. With `--collect-clicks`, each key's 260 ms click window is kept with its
    /// label in `dev-clicks.bin`, in shuffled batches so the typing order (the text) is not stored.
    static let collectClicks = CommandLine.arguments.contains("--collect-clicks")
    @ObservationIgnored private var clickBatch: [Data] = []

    private func collect(label: String, window: [Float], peak: Int) {
        var rec = Data()
        var l = [UInt8](label.utf8.prefix(1)); if l.isEmpty { l = [63] }
        rec.append(l[0])
        withUnsafeBytes(of: Int32(peak).littleEndian) { rec.append(contentsOf: $0) }
        let pcm = window.map { Int16(max(-1, min(1, $0)) * 32767).littleEndian }
        pcm.withUnsafeBufferPointer { rec.append(UnsafeBufferPointer(rebasing: $0[...])) }
        clickBatch.append(rec)
        if clickBatch.count >= 20 { flushClicks() }
    }

    // Press and release together, for testing whether the release sound identifies the key too.
    // `dev-presses.bin`, one record per key press: label (1 byte), hold time in ms (Int16), the 260 ms
    // window around the press, then the 260 ms window around the release (both Int16 PCM, the key event
    // 115 ms before the window's end). Shuffled like the clicks, so the text is not stored.
    @ObservationIgnored private var collectDownTime: [UInt16: TimeInterval] = [:]
    @ObservationIgnored private var pendingPress: [UInt16: (label: String, window: [Float])] = [:]
    @ObservationIgnored private var pressBatch: [Data] = []

    /// Main thread: a key went up while collecting.
    private func handleKeyUpForCollection(_ ev: NSEvent) {
        let keyCode = ev.keyCode
        guard let down = collectDownTime.removeValue(forKey: keyCode) else { return }
        let holdMs = Int16(max(0, min(30_000, (ev.timestamp - down) * 1000)))
        // The press was queued first with the same delay, so its window is already there.
        queue.asyncAfter(deadline: .now() + 0.115) { [weak self] in
            guard let self, self.session != nil,
                  let press = self.pendingPress.removeValue(forKey: keyCode) else { return }
            let windowLen = Int(0.260 * KeystrokeClassifier.sampleRate)
            guard self.ringTotalWritten >= windowLen else { return }
            var release = [Float](repeating: 0, count: windowLen)
            var readPos = self.ringWritePos - windowLen
            if readPos < 0 { readPos += self.ringCapacity }
            for i in 0..<windowLen {
                release[i] = self.ringBuffer[readPos]
                readPos += 1
                if readPos >= self.ringCapacity { readPos = 0 }
            }
            var rec = Data()
            var l = [UInt8](press.label.utf8.prefix(1)); if l.isEmpty { l = [63] }
            rec.append(l[0])
            withUnsafeBytes(of: holdMs.littleEndian) { rec.append(contentsOf: $0) }
            for w in [press.window, release] {
                let pcm = w.map { Int16(max(-1, min(1, $0)) * 32767).littleEndian }
                pcm.withUnsafeBufferPointer { rec.append(UnsafeBufferPointer(rebasing: $0[...])) }
            }
            self.pressBatch.append(rec)
            if self.pressBatch.count >= 20 { self.flushPresses() }
        }
    }

    private func flushPresses() {
        guard !pressBatch.isEmpty else { return }
        let url = KeystrokeClassifier.defaultModelURL.deletingLastPathComponent().appendingPathComponent("dev-presses.bin")
        var out = Data()
        for r in pressBatch.shuffled() { out.append(r) }
        pressBatch = []
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(out); try? h.close()
        } else {
            try? out.write(to: url)
        }
    }

    private func flushClicks() {
        flushPresses()
        guard !clickBatch.isEmpty else { return }
        let url = KeystrokeClassifier.defaultModelURL.deletingLastPathComponent().appendingPathComponent("dev-clicks.bin")
        var out = Data()
        for r in clickBatch.shuffled() { out.append(r) }
        clickBatch = []
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(out); try? h.close()
        } else {
            try? out.write(to: url)
        }
    }

    /// Settings of the language correction that compete live; the first is "sound only".
    private static let variants: [(weight: Double, temperature: Double)] = [
        // No setting leans harder than 0.6 at temperature 1.5: in the typing simulation that was the best,
        // and the stronger ones (0.8 to 1.0 at temperature 2) scored 3 points lower and wrote words into
        // runs of one key.
        (0, 1), (0.15, 1), (0.3, 1), (0.45, 1), (0.6, 1), (0.45, 1.5), (0.6, 1.5),
        // Negative weights stand for the word decoder with the built-in German/English word list:
        // -1 careful, -2 strong (better on prose, but rewrites what is not a word).
        (-1, KeystrokeWordDecoder.temperature), (-2, KeystrokeWordDecoder.temperature),
    ]
    /// Recent hits per setting (decaying), sound-only slightly ahead until the others prove themselves.
    @ObservationIgnored private var variantScore: [Double] = [0.5] + [Double](repeating: 0, count: variants.count - 1)
    @ObservationIgnored private var variantHits: [Int] = [Int](repeating: 0, count: variants.count)
    private(set) var activeVariant = 0
    /// For the window: how much the attacker currently leans on language.
    var languageUse: String {
        let v = Self.variants[activeVariant]
        if v.weight < 0 { return v.weight < -1.5 ? "sound + German/English words (strong)" : "sound + German/English words (careful)" }
        return v.weight == 0 ? "sound only" : "sound + language (\(v.weight))"
    }

    /// Numbers only, no keys and no text: where the true key ranked among the sound model's candidates
    /// and whether the language correction got it. Written so attacker changes can be judged.
    @ObservationIgnored private var diag: [(rank: Int, clean: Bool, lmHit: Bool?)] = []
    @ObservationIgnored private var diagTrailIndex: [Int] = []

    func writeDiagnostics() {
        let d = diag
        guard d.count >= 8 else { return }
        func block(_ x: ArraySlice<(rank: Int, clean: Bool, lmHit: Bool?)>) -> [String: Any] {
            let scored = x.filter { $0.lmHit != nil }
            var ranks = [Int](repeating: 0, count: 7)
            for e in x { ranks[e.rank == 0 ? 0 : min(e.rank, 6)] += 1 }
            return [
                "keys": x.count,
                "noisy": x.filter { !$0.clean }.count,
                "soundTop1": x.filter { $0.rank == 1 }.count,
                "soundTop1Clean": x.filter { $0.rank == 1 && $0.clean }.count,
                "truthRank_missing_1_2_3_4_5_6": ranks,
                "languageScored": scored.count,
                "languageRight": scored.filter { $0.lmHit == true }.count,
                "soundTop1AmongScored": scored.filter { $0.rank == 1 }.count,
            ]
        }
        let q = max(1, d.count / 4)
        let doc: [String: Any] = [
            "at": ISO8601DateFormatter().string(from: Date()),
            "contains": "counts only: no keys, no text, no audio",
            "variants_weight_temperature": Self.variants.map { [$0.weight, $0.temperature] },
            "variantHits": variantHits,
            "activeVariant": activeVariant,
            "modelKeysKnown": classifier.readiness().trainedKeyCount,
            "modelSamples": classifier.readiness().totalSamples,
            "all": block(d[...]),
            "quarters": (0..<4).map { block(d[($0 * q)..<($0 == 3 ? d.count : ($0 + 1) * q)]) },
        ]
        let url = KeystrokeClassifier.defaultModelURL.deletingLastPathComponent().appendingPathComponent("attacker-stats.jsonl")
        guard let data = try? JSONSerialization.data(withJSONObject: doc, options: [.sortedKeys]) else { return }
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(data); h.write(Data("\n".utf8)); try? h.close()
        } else {
            try? (data + Data("\n".utf8)).write(to: url)
        }
    }

    /// One label per physical key: its unshifted character on the current layout (letters, digits,
    /// umlauts, punctuation), or a symbol for Space, Return, Backspace and Tab. Arrow, function and dead
    /// keys have no label and are ignored.
    private static func normalizedCalibrationKey(_ chars: String?, keyCode: UInt16) -> String? {
        switch keyCode {
        case 49: return " "
        case 36, 76: return "⏎"
        case 51: return "⌫"
        case 48: return "⇥"
        default: break
        }
        guard let raw = chars?.lowercased(), raw.count == 1, let scalar = raw.unicodeScalars.first,
              raw.unicodeScalars.count == 1 else { return nil }
        // Arrow and function keys arrive as private-use characters, Escape and Delete as control characters.
        if (0xF700...0xF8FF).contains(scalar.value) || scalar.value < 0x20 || scalar.value == 0x7F { return nil }
        return raw
    }
}
