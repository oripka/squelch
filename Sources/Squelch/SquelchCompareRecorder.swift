import AppKit
import AVFoundation
import CoreAudio
import CoreMedia
import CoreVideo
import Foundation
import Observation
import os
import SquelchCore

/// Records a synchronized 10-second side-by-side comparison using the physical camera & mic:
/// - `raw-unprotected.mov`: untouched hardware camera + mic
/// - `squelch-protected.mov`: identical frames + audio passed through `PulseScrubber` and `MicPrivacyDSP`
///
/// Computes instant on-device metrics (rPPG BPM shift, >8 kHz attenuation, exact-zero silence %,
/// and keystrokes ducked) and writes a ready-to-paste LLM verification prompt.
@Observable
final class SquelchCompareRecorder: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    static let shared = SquelchCompareRecorder()

    struct Result: Sendable {
        let folderURL: URL
        let rawURL: URL
        let squelchURL: URL
        let rawBPM: Double?
        let squelchBPM: Double?
        let pulseMode: PulseScrubber.Mode
        let keystrokesDucked: Int
        let highFreqAttenuationDB: Double
        let rawZeroPercent: Double
        let squelchZeroPercent: Double
        let rawKeystrokeScore: KeystrokeAudioAnalyzer.DetectionScore
        let squelchKeystrokeScore: KeystrokeAudioAnalyzer.DetectionScore
        /// In-memory only (never saved to disk).
        let actualTypedText: String
        let rawDecoded: KeystrokeClassifier.DecodedClip?
        let squelchDecoded: KeystrokeClassifier.DecodedClip?
        /// How many keys the attacker's model knew when it attacked this take (before learning from it).
        let attackerKeysKnown: Int
    }

    private(set) var isRecording = false
    /// The take is done and Squelch is writing and measuring both clips.
    private(set) var analyzing = false
    /// Live attacker score during the last take: guesses made before it was told each key.
    private(set) var lastTakeLive: (right: Int, of: Int)?
    @ObservationIgnored private var liveAtStart: (right: Int, of: Int) = (0, 0)
    @ObservationIgnored private var pairsAtStart = 0

    /// How the live attacker did over one test, from guesses it made before being told each key.
    struct TakeAnalysis {
        let right: Int
        let of: Int
        let firstHalfPercent: Int
        let secondHalfPercent: Int
        let easiest: [String]
        let hardest: [String]
        let topConfusion: String?
    }
    private(set) var lastTakeAnalysis: TakeAnalysis?

    private static func analyse(_ pairs: [(typed: String, guessed: String)]) -> TakeAnalysis? {
        guard pairs.count >= 8 else { return nil }
        func pct(_ p: ArraySlice<(typed: String, guessed: String)>) -> Int {
            p.isEmpty ? 0 : Int((100.0 * Double(p.filter { $0.typed == $0.guessed }.count) / Double(p.count)).rounded())
        }
        let half = pairs.count / 2
        var perKey: [String: (hit: Int, n: Int)] = [:]
        var confusions: [String: Int] = [:]
        for p in pairs {
            var e = perKey[p.typed] ?? (0, 0)
            e.n += 1
            if p.typed == p.guessed { e.hit += 1 } else { confusions["\(p.typed)→\(p.guessed)", default: 0] += 1 }
            perKey[p.typed] = e
        }
        func show(_ k: String) -> String { k == " " ? "space" : k }
        let ranked = perKey.filter { $0.value.n >= 3 }
            .map { (key: $0.key, rate: Double($0.value.hit) / Double($0.value.n), n: $0.value.n) }
            .sorted { $0.rate != $1.rate ? $0.rate > $1.rate : $0.n > $1.n }
        let top = confusions.max { $0.value < $1.value }
        return TakeAnalysis(
            right: pairs.filter { $0.typed == $0.guessed }.count,
            of: pairs.count,
            firstHalfPercent: pct(pairs[..<half]),
            secondHalfPercent: pct(pairs[half...]),
            easiest: ranked.prefix(3).filter { $0.rate > 0 }.map { show($0.key) },
            hardest: ranked.suffix(3).filter { $0.rate < 0.5 }.reversed().map { show($0.key) },
            topConfusion: top.flatMap { $0.value >= 3 ? "\($0.key.replacingOccurrences(of: " ", with: "space")) (\($0.value)×)" : nil }
        )
    }
    private(set) var progress: Double = 0
    private(set) var secondsRemaining: Int = 10
    private(set) var status = ""
    private(set) var lastResult: Result?
    private(set) var keystrokeCount: Int = 0

    /// The test runs until Finish; this is only the safety stop.
    let durationSeconds: Double = 300.0
    private(set) var elapsedSeconds: Int = 0

    static let llmPrompt = """
    I am attaching two synchronized recordings of the exact same moment:
    1. raw-unprotected.mov (raw webcam and microphone)
    2. squelch-protected.mov (processed through Squelch anti-rPPG video scrubbing and anti-keystroke / 7.5 kHz low-pass / hard-gate audio scrubbing)

    Please analyze BOTH clips independently and compare:
    1. Optical pulse (rPPG): Estimate heart rate (BPM) and confidence from facial skin reflectance in each clip.
    2. Acoustic keystrokes & high-frequency audio: Identify any audible keyboard clicks, typing cadence, or background whispers/noise in each clip.
    3. Visual & voice quality: Note whether any visual artifact is noticeable on the face or whether speech remains clear.
    """

    @ObservationIgnored private let queue = DispatchQueue(label: "tech.ripka.squelch.compare", qos: .userInitiated)
    @ObservationIgnored private var session: AVCaptureSession?
    @ObservationIgnored private var rawWriter: AVAssetWriter?
    @ObservationIgnored private var rawVideoIn: AVAssetWriterInput?
    @ObservationIgnored private var rawVideoAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    @ObservationIgnored private var rawAudioIn: AVAssetWriterInput?

    @ObservationIgnored private var squelchWriter: AVAssetWriter?
    @ObservationIgnored private var squelchVideoIn: AVAssetWriterInput?
    @ObservationIgnored private var squelchVideoAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    @ObservationIgnored private var squelchAudioIn: AVAssetWriterInput?

    @ObservationIgnored private var sessionStarted = false
    @ObservationIgnored private var discard = false
    @ObservationIgnored private var firstAudioPTS: CMTime?
    @ObservationIgnored private var firstAudioHostTime: CFAbsoluteTime?
    @ObservationIgnored private var startHostTime: CFAbsoluteTime = 0
    @ObservationIgnored private var loggedKeyEvents: [KeystrokeAudioAnalyzer.LoggedKeyEvent] = []
    /// Every key press, repeat and release as (host time, kind): timing only, never which key.
    @ObservationIgnored private var keyTimings: [(at: CFAbsoluteTime, kind: String)] = []
    @ObservationIgnored private var folderURL: URL?
    @ObservationIgnored private var rawURL: URL?
    @ObservationIgnored private var squelchURL: URL?
    @ObservationIgnored private var dsp: MicPrivacyDSP?
    @ObservationIgnored private var pulseMode: PulseScrubber.Mode = .broadbandMask
    /// Only used on the capture queue.
    @ObservationIgnored private let pulseFilter = PulseFilter()
    @ObservationIgnored private var pulseEnabled = true
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var globalKeyMon: Any?
    @ObservationIgnored private var localKeyMon: Any?
    @ObservationIgnored private let finishing = OSAllocatedUnfairLock(initialState: false)

    // On-device comparison metrics
    @ObservationIgnored private var rawGreenSeries: [Double] = []
    @ObservationIgnored private var squelchGreenSeries: [Double] = []
    @ObservationIgnored private var videoFrameCount: Int = 0
    @ObservationIgnored private var rawHFPrev: Float = 0
    @ObservationIgnored private var squelchHFPrev: Float = 0
    @ObservationIgnored private var rawHFEnergy: Double = 0
    @ObservationIgnored private var squelchHFEnergy: Double = 0
    @ObservationIgnored private var totalAudioSamples: Int = 0
    @ObservationIgnored private var rawZeroSamples: Int = 0
    @ObservationIgnored private var squelchZeroSamples: Int = 0
    @ObservationIgnored private var duckedKeystrokes: Int = 0

    /// Asks for camera and microphone access before the first recording; false while a prompt is open or access is denied.
    private func ensureCaptureAccess() -> Bool {
        for (media, name) in [(AVMediaType.video, "camera"), (AVMediaType.audio, "microphone")] {
            switch AVCaptureDevice.authorizationStatus(for: media) {
            case .authorized:
                continue
            case .notDetermined:
                status = "Waiting for \(name) access…"
                AVCaptureDevice.requestAccess(for: media) { _ in
                    DispatchQueue.main.async { [weak self] in self?.startTest() }
                }
                return false
            default:
                status = "Allow \(name) access for Squelch in System Settings › Privacy & Security."
                return false
            }
        }
        return true
    }

    /// Stops the running recording and throws the partial clips away.
    func cancelTest() {
        guard isRecording else { return }
        discard = true
        stopTest()
    }

    func startTest() {
        guard !isRecording else { return }
        if SquelchKeystrokeCalibrator.shared.isRunning {
            SquelchKeystrokeCalibrator.shared.stop()
        }
        guard ensureCaptureAccess() else { return }
        if SquelchMicHost.shared.resolvedInputMuted {
            status = "\(SquelchMicHost.shared.resolvedInput?.name ?? "The microphone") is muted in macOS. Unmute it first."
            return
        }
        discard = false
        lastTakeLive = nil
        lastTakeAnalysis = nil
        pairsAtStart = SquelchKeystrokeCalibrator.shared.sessionPairs.count
        liveAtStart = (SquelchKeystrokeCalibrator.shared.liveCorrect, SquelchKeystrokeCalibrator.shared.liveGuessed)
        finishing.withLock { $0 = false }
        lastResult = nil
        status = ""
        elapsedSeconds = 0
        progress = 0
        secondsRemaining = Int(durationSeconds)
        keystrokeCount = 0

        let camHost = SquelchCameraHost.shared
        let micHost = SquelchMicHost.shared
        pulseMode = camHost.pulseScrubMode
        pulseEnabled = camHost.pulseScrubEnabled
        let chosenCamID = camHost.cameraDeviceID
        let micDuck = micHost.keystrokeDucking
        let micLPF = micHost.lowPass8kHz
        let micGate = micHost.hardNoiseGate

        // Output folder on Desktop so user can drag files straight into an LLM.
        let df = DateFormatter()
        df.dateFormat = "HHmmss"
        let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let folder = desktop.appendingPathComponent("Squelch-Test-\(df.string(from: Date()))", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            status = "Could not create test folder: \(error.localizedDescription)"
            return
        }

        let rURL = folder.appendingPathComponent("raw-unprotected.mov")
        let sURL = folder.appendingPathComponent("squelch-protected.mov")
        try? Self.llmPrompt.write(to: folder.appendingPathComponent("llm-test-prompt.txt"), atomically: true, encoding: .utf8)

        isRecording = true
        installKeyMonitors()

        queue.async { [weak self] in
            guard let self else { return }
            self.folderURL = folder
            self.rawURL = rURL
            self.squelchURL = sURL
            self.sessionStarted = false
            self.firstAudioPTS = nil
            self.firstAudioHostTime = nil
            self.loggedKeyEvents = []
            self.keyTimings = []
            self.rawGreenSeries = []
            self.squelchGreenSeries = []
            self.videoFrameCount = 0
            self.rawHFPrev = 0
            self.squelchHFPrev = 0
            self.rawHFEnergy = 0
            self.squelchHFEnergy = 0
            self.totalAudioSamples = 0
            self.rawZeroSamples = 0
            self.squelchZeroSamples = 0
            self.duckedKeystrokes = 0
            self.dsp = MicPrivacyDSP(
                sampleRate: 48_000,
                keystrokeDucking: micDuck,
                lowPass8kHz: micLPF,
                hardNoiseGate: micGate
            )

            guard self.configureCaptureAndWriters(chosenCamID: chosenCamID, rawURL: rURL, squelchURL: sURL) else {
                DispatchQueue.main.async {
                    self.isRecording = false
                    self.removeKeyMonitors()
                }
                return
            }

            self.startHostTime = CFAbsoluteTimeGetCurrent()
            self.session?.startRunning()
            DispatchQueue.main.async {
                self.status = ""
                self.startCountdownTimer()
            }
        }
    }

    func stopTest() {
        guard isRecording else { return }
        let already = finishing.withLock { f -> Bool in
            if f { return true }
            f = true
            return false
        }
        guard !already else { return }
        let cal = SquelchKeystrokeCalibrator.shared
        let liveOf = cal.liveGuessed - liveAtStart.of
        lastTakeLive = cal.isRunning && liveOf > 0 ? (cal.liveCorrect - liveAtStart.right, liveOf) : nil
        let learnedLive = cal.isRunning
        cal.writeDiagnostics()
        let pairs = cal.sessionPairs
        lastTakeAnalysis = cal.isRunning && pairs.count >= pairsAtStart ? Self.analyse(Array(pairs[pairsAtStart...])) : nil

        timer?.invalidate()
        timer = nil
        removeKeyMonitors()
        status = discard ? "Cancelling…" : "Applying Squelch to the same recording…"
        analyzing = !discard

        queue.async { [weak self] in
            guard let self else { return }
            self.session?.stopRunning()
            self.session = nil

            let group = DispatchGroup()
            if let rw = self.rawWriter, rw.status == .writing {
                self.rawVideoIn?.markAsFinished()
                self.rawAudioIn?.markAsFinished()
                group.enter()
                rw.finishWriting { group.leave() }
            }
            if let sw = self.squelchWriter, sw.status == .writing {
                self.squelchVideoIn?.markAsFinished()
                self.squelchAudioIn?.markAsFinished()
                group.enter()
                sw.finishWriting { group.leave() }
            }

            group.notify(queue: self.queue) {
                self.rawWriter = nil; self.rawVideoIn = nil; self.rawVideoAdaptor = nil; self.rawAudioIn = nil
                self.squelchWriter = nil; self.squelchVideoIn = nil; self.squelchVideoAdaptor = nil; self.squelchAudioIn = nil

                let elapsed = max(1.0, CFAbsoluteTimeGetCurrent() - self.startHostTime)
                let estFPS = max(10.0, Double(self.videoFrameCount) / elapsed)
                let rawBPM = Self.estimateBPM(self.rawGreenSeries, fps: estFPS)
                let squelchBPM = Self.estimateBPM(self.squelchGreenSeries, fps: estFPS)
                let hfDB = self.rawHFEnergy > 1e-12
                    ? max(0.0, 10.0 * log10(self.rawHFEnergy / max(self.squelchHFEnergy, 1e-12)))
                    : 0.0
                let rawZeroPct = self.totalAudioSamples > 0 ? (Double(self.rawZeroSamples) / Double(self.totalAudioSamples)) * 100.0 : 0.0
                let squelchZeroPct = self.totalAudioSamples > 0 ? (Double(self.squelchZeroSamples) / Double(self.totalAudioSamples)) * 100.0 : 0.0
                let loggedEvents = self.loggedKeyEvents
                self.loggedKeyEvents = []
                let discardNow = self.discard
                let folder = self.folderURL
                let rURL = self.rawURL
                let sURL = self.squelchURL
                let pMode = self.pulseMode
                let ducked = self.duckedKeystrokes

                if discardNow {
                    if let folder { try? FileManager.default.removeItem(at: folder) }
                    DispatchQueue.main.async {
                        self.status = "Recording cancelled, nothing saved."
                        self.isRecording = false
                        self.analyzing = false
                        self.progress = 1.0
                        self.secondsRemaining = 0
                    }
                    return
                }

                guard let folder, let rURL, let sURL else {
                    DispatchQueue.main.async {
                        self.status = "Recording cancelled."
                        self.isRecording = false
                        self.analyzing = false
                        self.progress = 1.0
                        self.secondsRemaining = 0
                    }
                    return
                }

                Self.writeKeyTimings(self.keyTimings, clipStart: self.firstAudioHostTime ?? self.startHostTime, to: folder)
                self.keyTimings = []

                DispatchQueue.main.async {
                    self.status = "Analyzing audio tracks for keystroke onsets…"
                }

                // Honest audio-only detection directly from the written .mov tracks (never peeks at loggedEvents).
                let rawPCM = KeystrokeAudioAnalyzer.readMonoPCM(from: rURL)
                let squelchPCM = KeystrokeAudioAnalyzer.readMonoPCM(from: sURL)
                let rawOnsets = rawPCM.map { KeystrokeAudioAnalyzer.detectOnsets(samples: $0.samples, sampleRate: $0.sampleRate) } ?? []
                let squelchOnsets = squelchPCM.map { KeystrokeAudioAnalyzer.detectOnsets(samples: $0.samples, sampleRate: $0.sampleRate) } ?? []

                // Score against logged key events strictly for display.
                let rawScore = KeystrokeAudioAnalyzer.score(detected: rawOnsets, against: loggedEvents)
                let squelchScore = KeystrokeAudioAnalyzer.score(detected: squelchOnsets, against: loggedEvents)

                // Stage 2: decode text from audio-only onsets if local keyboard model is calibrated.
                let actualText = loggedEvents.compactMap(\.character).joined()
                let classifier = SquelchKeystrokeCalibrator.shared.classifier
                let rawDecoded: KeystrokeClassifier.DecodedClip?
                let squelchDecoded: KeystrokeClassifier.DecodedClip?
                let keysKnownAtAttack = classifier.readiness().trainedKeyCount
                // The attack always runs, on the clips alone. An untrained model simply guesses nothing yet.
                rawDecoded = rawPCM.map { classifier.decode(samples: $0.samples, onsets: rawOnsets, actualText: actualText) }
                squelchDecoded = squelchPCM.map { classifier.decode(samples: $0.samples, onsets: squelchOnsets, actualText: actualText) }
                // Only after it was scored does the attacker get to learn from this clip (raw side, as an
                // attacker who once heard you unprotected would).
                // Skipped when the live attacker was listening: it has learned these clicks already.
                if let rawPCM, !learnedLive {
                    let labelled = loggedEvents.compactMap { ev in ev.character.map { (time: ev.timeSeconds, label: $0) } }
                    SquelchKeystrokeCalibrator.shared.learn(fromClip: rawPCM.samples, keyDowns: labelled)
                }

                let result = Result(
                    folderURL: folder,
                    rawURL: rURL,
                    squelchURL: sURL,
                    rawBPM: rawBPM,
                    squelchBPM: squelchBPM,
                    pulseMode: pMode,
                    keystrokesDucked: ducked,
                    highFreqAttenuationDB: hfDB,
                    rawZeroPercent: rawZeroPct,
                    squelchZeroPercent: squelchZeroPct,
                    rawKeystrokeScore: rawScore,
                    squelchKeystrokeScore: squelchScore,
                    actualTypedText: actualText,
                    rawDecoded: rawDecoded,
                    squelchDecoded: squelchDecoded,
                    attackerKeysKnown: keysKnownAtAttack
                )

                DispatchQueue.main.async {
                    self.lastResult = result
                    self.status = "Saved both clips to \(folder.lastPathComponent)"
                    self.isRecording = false
                    self.analyzing = false
                    self.progress = 1.0
                    self.secondsRemaining = 0
                }
            }
        }
    }

    func revealLastResultInFinder() {
        guard let res = lastResult else { return }
        NSWorkspace.shared.activateFileViewerSelecting([res.rawURL, res.squelchURL])
    }

    func copyLLMPrompt() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(Self.llmPrompt, forType: .string)
        status = "LLM comparison prompt copied to clipboard."
    }

    // MARK: - Capture & Dual AVAssetWriter Setup

    private func configureCaptureAndWriters(chosenCamID: String, rawURL: URL, squelchURL: URL) -> Bool {
        let cap = AVCaptureSession()
        cap.beginConfiguration()
        if cap.canSetSessionPreset(.hd1280x720) { cap.sessionPreset = .hd1280x720 }

        // Physical webcam (never Squelch Camera or Podium Camera)
        let camDiscovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
            mediaType: .video,
            position: .unspecified
        )
        let physicalCams = camDiscovery.devices.filter {
            $0.localizedName != SquelchIdentity.squelch.cameraDeviceName
                && $0.localizedName != SquelchIdentity.podium.cameraDeviceName
        }
        guard let camDev = physicalCams.first(where: { !chosenCamID.isEmpty && $0.uniqueID == chosenCamID }) ?? physicalCams.first,
              let camIn = try? AVCaptureDeviceInput(device: camDev),
              cap.canAddInput(camIn) else {
            cap.commitConfiguration()
            DispatchQueue.main.async { self.status = "No physical webcam available (check Camera permission)." }
            return false
        }
        cap.addInput(camIn)

        // Physical microphone (never Squelch Mic or Podium Mic)
        let micDiscovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        )
        let physicalMics = micDiscovery.devices.filter {
            $0.uniqueID != SquelchIdentity.squelch.micDeviceUID
                && $0.uniqueID != SquelchIdentity.podium.micDeviceUID
        }
        // Never a virtual device (Zoom, Teams loopback: silent) and no Bluetooth mic (it drops headphones to call quality).
        let usableMics = physicalMics.filter {
            $0.transportType != Int32(bitPattern: kAudioDeviceTransportTypeVirtual)
                && $0.transportType != Int32(bitPattern: kAudioDeviceTransportTypeBluetooth)
                && $0.transportType != Int32(bitPattern: kAudioDeviceTransportTypeBluetoothLE)
        }
        let liveMicUID = SquelchMicHost.shared.resolvedInput?.uid
        let micChoice = physicalMics.first(where: { $0.uniqueID == liveMicUID })
            ?? usableMics.first(where: { $0.transportType == Int32(bitPattern: kAudioDeviceTransportTypeBuiltIn) })
            ?? usableMics.first
        if let micDev = micChoice,
           let micIn = try? AVCaptureDeviceInput(device: micDev),
           cap.canAddInput(micIn) {
            cap.addInput(micIn)
        }

        let vOut = AVCaptureVideoDataOutput()
        vOut.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        vOut.alwaysDiscardsLateVideoFrames = true
        vOut.setSampleBufferDelegate(self, queue: queue)
        if cap.canAddOutput(vOut) { cap.addOutput(vOut) }

        let aOut = AVCaptureAudioDataOutput()
        aOut.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
        ]
        aOut.setSampleBufferDelegate(self, queue: queue)
        if cap.canAddOutput(aOut) { cap.addOutput(aOut) }
        cap.commitConfiguration()

        guard let (rw, rvIn, rvAd, raIn) = makeWriter(url: rawURL),
              let (sw, svIn, svAd, saIn) = makeWriter(url: squelchURL) else {
            DispatchQueue.main.async { self.status = "Could not initialize movie writers." }
            return false
        }

        self.session = cap
        self.rawWriter = rw; self.rawVideoIn = rvIn; self.rawVideoAdaptor = rvAd; self.rawAudioIn = raIn
        self.squelchWriter = sw; self.squelchVideoIn = svIn; self.squelchVideoAdaptor = svAd; self.squelchAudioIn = saIn
        return true
    }

    private func makeWriter(url: URL) -> (AVAssetWriter, AVAssetWriterInput, AVAssetWriterInputPixelBufferAdaptor, AVAssetWriterInput)? {
        guard let w = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return nil }
        let vSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 1280,
            AVVideoHeightKey: 720,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 6_000_000],
        ]
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: vSettings)
        vIn.expectsMediaDataInRealTime = true
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: vIn,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 1280,
                kCVPixelBufferHeightKey as String: 720,
            ]
        )
        let aSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: aSettings)
        aIn.expectsMediaDataInRealTime = true

        guard w.canAdd(vIn), w.canAdd(aIn) else { return nil }
        w.add(vIn); w.add(aIn)
        guard w.startWriting() else { return nil }
        return (w, vIn, adaptor, aIn)
    }

    // MARK: - Sample Delegate

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard !finishing.withLock({ $0 }) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)

        if !sessionStarted {
            rawWriter?.startSession(atSourceTime: pts)
            squelchWriter?.startSession(atSourceTime: pts)
            sessionStarted = true
        }

        if output is AVCaptureVideoDataOutput {
            handleVideo(sampleBuffer, pts: pts)
        } else if output is AVCaptureAudioDataOutput {
            handleAudio(sampleBuffer, pts: pts)
        }
    }

    private func handleVideo(_ sampleBuffer: CMSampleBuffer, pts: CMTime) {
        guard let src = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        videoFrameCount += 1

        if let rIn = rawVideoIn, rIn.isReadyForMoreMediaData {
            rawVideoAdaptor?.append(src, withPresentationTime: pts)
        }
        if let g = Self.centerSkinGreenMean(src) {
            rawGreenSeries.append(g)
        }

        guard let copy = Self.copyBGRA(src) else { return }
        if pulseEnabled {
            pulseFilter.process(copy, at: CFAbsoluteTimeGetCurrent(), mode: pulseMode)
        }
        if let g2 = Self.centerSkinGreenMean(copy) {
            squelchGreenSeries.append(g2)
        }
        if let sIn = squelchVideoIn, sIn.isReadyForMoreMediaData {
            squelchVideoAdaptor?.append(copy, withPresentationTime: pts)
        }
    }

    private func handleAudio(_ sampleBuffer: CMSampleBuffer, pts: CMTime) {
        if let rIn = rawAudioIn, rIn.isReadyForMoreMediaData {
            rIn.append(sampleBuffer)
        }
        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        var len = 0
        var ptr: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &len, dataPointerOut: &ptr) == kCMBlockBufferNoErr,
              let ptr, len >= 4 else { return }

        let count = len / MemoryLayout<Float>.size
        if firstAudioPTS == nil {
            firstAudioPTS = pts
            firstAudioHostTime = CFAbsoluteTimeGetCurrent() - Double(count) / 48_000.0
        }
        var samples = [Float](repeating: 0, count: count)
        samples.withUnsafeMutableBytes { dst in
            dst.copyBytes(from: UnsafeRawBufferPointer(start: ptr, count: count * MemoryLayout<Float>.size))
        }

        // Measure raw stats
        totalAudioSamples += count
        for s in samples {
            if s == 0.0 { rawZeroSamples += 1 }
            let diff = s - rawHFPrev
            rawHFPrev = s
            rawHFEnergy += Double(diff * diff)
        }

        // Scrub with MicPrivacyDSP
        dsp?.process(&samples, channels: 1)

        // Measure scrubbed stats
        for s in samples {
            if s == 0.0 { squelchZeroSamples += 1 }
            let diff = s - squelchHFPrev
            squelchHFPrev = s
            squelchHFEnergy += Double(diff * diff)
        }

        // Append scrubbed Float32 PCM to squelchWriter
        guard let sIn = squelchAudioIn, sIn.isReadyForMoreMediaData,
              let fmt = CMSampleBufferGetFormatDescription(sampleBuffer) else { return }
        let lookAhead = (dsp?.keystrokeDucking ?? false) ? CMTime(seconds: MicPrivacyDSP.lookAheadSeconds, preferredTimescale: 48_000) : .zero
        let outPTS = CMTimeMaximum(CMTimeSubtract(pts, lookAhead), firstAudioPTS ?? pts)
        if let scrubbedSB = Self.makeFloatAudioSampleBuffer(samples: samples, pts: outPTS, format: fmt) {
            sIn.append(scrubbedSB)
        }
    }

    // MARK: - Helpers

    private func startCountdownTimer() {
        timer?.invalidate()
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self, self.isRecording else { return }
            let elapsed = max(0, CFAbsoluteTimeGetCurrent() - self.startHostTime)
            self.progress = min(1.0, elapsed / self.durationSeconds)
            self.secondsRemaining = max(0, Int(ceil(self.durationSeconds - elapsed)))
            self.elapsedSeconds = Int(elapsed)
            if elapsed >= self.durationSeconds {
                self.stopTest()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// Ground truth for tuning the keystroke detector on real clips: when keys went down and up, on the clip's
    /// own clock. It holds no characters and no key codes, so the typed text cannot be read back from it.
    private static func writeKeyTimings(_ timings: [(at: CFAbsoluteTime, kind: String)], clipStart: CFAbsoluteTime, to folder: URL) {
        let events: [[String: Any]] = timings.map {
            ["t": (max(0, $0.at - clipStart) * 1000).rounded() / 1000, "type": $0.kind]
        }
        let doc: [String: Any] = [
            "clock": "seconds from the first audio sample of raw-unprotected.mov",
            "contains": "key timing only: no characters, no key codes",
            "events": events,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: doc, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: folder.appendingPathComponent("key-timings.json"), options: .atomic)
    }

    private func installKeyMonitors() {
        removeKeyMonitors()
        globalKeyMon = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] ev in
            self?.handleKeyEvent(ev)
        }
        localKeyMon = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] ev in
            self?.handleKeyEvent(ev)
            return ev
        }
    }

    private func handleKeyEvent(_ ev: NSEvent) {
        dsp?.triggerKeystroke()
        let stamp = CFAbsoluteTimeGetCurrent()
        let kind = ev.type == .keyUp ? "up" : (ev.isARepeat ? "repeat" : "down")
        queue.async { self.keyTimings.append((stamp, kind)) }
        guard ev.type == .keyDown, !ev.isARepeat else { return }
        let now = CFAbsoluteTimeGetCurrent()
        let ch = Self.normalizedKeyLabel(ev.charactersIgnoringModifiers, keyCode: ev.keyCode)
        let kc = ev.keyCode
        queue.async {
            self.duckedKeystrokes += 1
            let t0 = self.firstAudioHostTime ?? self.startHostTime
            let relTime = max(0, now - t0)
            self.loggedKeyEvents.append(KeystrokeAudioAnalyzer.LoggedKeyEvent(
                timeSeconds: relTime,
                character: ch,
                keyCode: kc
            ))
        }
        DispatchQueue.main.async { self.keystrokeCount += 1 }
    }

    private static func normalizedKeyLabel(_ chars: String?, keyCode: UInt16) -> String? {
        if keyCode == 49 { return " " }
        guard let raw = chars?.lowercased(), raw.count == 1, let scalar = raw.unicodeScalars.first else { return nil }
        if CharacterSet.alphanumerics.contains(scalar) {
            return raw
        }
        return nil
    }

    private func removeKeyMonitors() {
        if let m = globalKeyMon { NSEvent.removeMonitor(m); globalKeyMon = nil }
        if let m = localKeyMon { NSEvent.removeMonitor(m); localKeyMon = nil }
    }

    private static func copyBGRA(_ src: CVPixelBuffer) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(src)
        let h = CVPixelBufferGetHeight(src)
        var dst: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any]]
        guard CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &dst) == kCVReturnSuccess,
              let dst else { return nil }
        CVPixelBufferLockBaseAddress(src, .readOnly)
        CVPixelBufferLockBaseAddress(dst, [])
        defer {
            CVPixelBufferUnlockBaseAddress(dst, [])
            CVPixelBufferUnlockBaseAddress(src, .readOnly)
        }
        guard let sBase = CVPixelBufferGetBaseAddress(src),
              let dBase = CVPixelBufferGetBaseAddress(dst) else { return nil }
        let sBPR = CVPixelBufferGetBytesPerRow(src)
        let dBPR = CVPixelBufferGetBytesPerRow(dst)
        let copyRowBytes = min(sBPR, dBPR)
        for y in 0..<h {
            memcpy(dBase.advanced(by: y * dBPR), sBase.advanced(by: y * sBPR), copyRowBytes)
        }
        return dst
    }

    private static func centerSkinGreenMean(_ pb: CVPixelBuffer) -> Double? {
        guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let raw = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let base = raw.assumingMemoryBound(to: UInt8.self)
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        var sum = 0.0
        var count = 0
        for y in stride(from: h / 4, to: (h * 3) / 4, by: 8) {
            let row = base.advanced(by: y * bpr)
            for x in stride(from: w / 3, to: (w * 2) / 3, by: 8) {
                let b = Float(row[x * 4]) / 255.0
                let g = Float(row[x * 4 + 1]) / 255.0
                let r = Float(row[x * 4 + 2]) / 255.0
                if PulseScrubber.skinWeight(r: r, g: g, b: b) > 0.35 {
                    sum += Double(g)
                    count += 1
                }
            }
        }
        return count > 10 ? sum / Double(count) : nil
    }

    private static func estimateBPM(_ series: [Double], fps: Double) -> Double? {
        guard series.count >= 60 else { return nil }
        let n = series.count
        let mean = series.reduce(0, +) / Double(n)
        let centered = series.map { $0 - mean }
        var bestBPM = 0.0
        var bestPower = -1.0
        for bpm in 48...185 {
            let freq = Double(bpm) / 60.0
            var re = 0.0, im = 0.0
            for i in 0..<n {
                let w = 0.5 * (1.0 - cos(2.0 * .pi * Double(i) / Double(n - 1)))
                let x = centered[i] * w
                let a = 2.0 * .pi * freq * Double(i) / fps
                re += x * cos(a); im -= x * sin(a)
            }
            let p = re * re + im * im
            if p > bestPower { bestPower = p; bestBPM = Double(bpm) }
        }
        return bestBPM
    }

    private static func makeFloatAudioSampleBuffer(samples: [Float], pts: CMTime, format: CMFormatDescription) -> CMSampleBuffer? {
        let byteLen = samples.count * MemoryLayout<Float>.size
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteLen,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteLen,
            flags: 0,
            blockBufferOut: &block
        ) == kCMBlockBufferNoErr, let block else { return nil }

        let copyStatus = samples.withUnsafeBytes { raw -> OSStatus in
            guard let addr = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: addr, blockBuffer: block, offsetIntoDestination: 0, dataLength: byteLen)
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }

        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000), presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        guard CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: format,
            sampleCount: samples.count,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sb
        ) == noErr else { return nil }
        return sb
    }
}
