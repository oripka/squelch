import AppKit
import AVFoundation
import CoreAudio
import CoreMedia
import CoreImage
import CoreVideo
import Foundation
import Observation
import os
import SquelchCore
import Vision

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
        /// The attacks still see the real pulse in the protected clip.
        let pulseLeaks: Bool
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
        let rawAudioENF: ENFAnalyzer.AudioResult
        let squelchAudioENF: ENFAnalyzer.AudioResult
        let rawVideoENF: ENFAnalyzer.VideoResult?
        let squelchVideoENF: ENFAnalyzer.VideoResult?
        let lowPassEnabled: Bool
        let hardGateEnabled: Bool
        let audioENFEnabled: Bool
        let videoENFEnabled: Bool
    }

    private(set) var isRecording = false
    /// The take is done and Squelch is writing and measuring both clips.
    private(set) var analyzing = false
    /// Live attacker score during the last take: guesses made before it was told each key.

    private(set) var progress: Double = 0
    private(set) var secondsRemaining: Int = 10
    private(set) var status = ""
    private(set) var lastResult: Result?
    private(set) var keystrokeCount: Int = 0
    /// What the window shows while the test runs.
    private(set) var moment: CompareMoment?
    /// Only used on the capture queue.
    @ObservationIgnored private var tracesWithout = CompareTraces()
    @ObservationIgnored private var tracesWith = CompareTraces()
    @ObservationIgnored private let imageContext = CIContext(options: [.cacheIntermediates: false])

    /// The test runs until Finish; this is only the safety stop.
    let durationSeconds: Double = 60.0
    private(set) var elapsedSeconds: Int = 0

    static let llmPrompt = """
    I am attaching two synchronized recordings of the exact same moment:
    1. raw-unprotected.mov (raw webcam and microphone)
    2. squelch-protected.mov (processed through Squelch anti-rPPG & anti-flicker video scrubbing and anti-keystroke / 7.5 kHz low-pass / 50-60 Hz anti-ENF / hard-gate audio scrubbing)

    Please analyze BOTH clips independently and compare:
    1. Optical pulse (rPPG): Estimate heart rate (BPM) and confidence from facial skin reflectance in each clip.
    2. Acoustic keystrokes & high-frequency audio: Identify any audible keyboard clicks, typing cadence, or >7.5 kHz transients in each clip.
    3. Power-grid timestamping (ENF): Check for 50/60 Hz audio mains harmonics (50-300 Hz) and 100/120 Hz video rolling-shutter light flicker in each clip.
    4. Visual & voice quality: Note whether any visual artifact is noticeable or whether speech remains clear.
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
    @ObservationIgnored private let flickerFilter = LightFlickerFilter()
    @ObservationIgnored private var pulseEnabled = true
    @ObservationIgnored private var flickerEnabled = true
    @ObservationIgnored private var micLPFEnabled = true
    @ObservationIgnored private var micGateEnabled = true
    @ObservationIgnored private var micENFEnabled = true
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var globalKeyMon: Any?
    @ObservationIgnored private var localKeyMon: Any?
    @ObservationIgnored private var globalMouseMon: Any?
    @ObservationIgnored private var localMouseMon: Any?
    /// Test folders recorded in this session that have not yet been deleted or explicitly kept.
    @ObservationIgnored private var unkeptTestFolders: [URL] = []
    @ObservationIgnored private let finishing = OSAllocatedUnfairLock(initialState: false)

    // On-device comparison metrics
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
        for (media, name) in [(AVMediaType.video, "camera"), (AVMediaType.audio, "microphone")] where media == .audio || mode == .camera {
            switch AVCaptureDevice.authorizationStatus(for: media) {
            case .authorized:
                continue
            case .notDetermined:
                status = "Waiting for \(name) access…"
                AVCaptureDevice.requestAccess(for: media) { _ in
                    DispatchQueue.main.async { [weak self] in self?.startTest(self?.mode ?? .typing) }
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

    enum Mode { case typing, camera }
    /// What the camera test needs from you before it starts to count.
    enum Guidance { case showFace, comeCloser, holdStill }
    private(set) var guidance: Guidance?
    /// Width of the face in the picture. Smaller faces have too few pixels to show a pulse.
    static let closeEnough = 0.17
    /// The next four are only used on the capture queue.
    @ObservationIgnored private var face: CGRect?
    @ObservationIgnored private var measuring = false
    @ObservationIgnored private var cameraSince: Double?
    @ObservationIgnored private var closeSince: Double?
    private(set) var mode = Mode.typing
    /// Long enough to read a pulse even if you move once; typing ends after a short pause.
    static let cameraSeconds = 20.0
    @ObservationIgnored private var lastKeyAt: CFAbsoluteTime = 0

    func startTest(_ mode: Mode) {
        guard !isRecording else { return }
        self.mode = mode
        if SquelchKeystrokeCalibrator.shared.isRunning {
            SquelchKeystrokeCalibrator.shared.stop()
        }
        guard ensureCaptureAccess() else { return }
        if SquelchMicHost.shared.resolvedInputMuted {
            status = "\(SquelchMicHost.shared.resolvedInput?.name ?? "The microphone") is muted in macOS. Unmute it first."
            return
        }
        discard = false
        finishing.withLock { $0 = false }
        lastResult = nil
        status = ""
        elapsedSeconds = 0
        guidance = mode == .camera ? .showFace : nil
        progress = 0
        secondsRemaining = Int(durationSeconds)
        keystrokeCount = 0
        moment = CompareMoment()

        let camHost = SquelchCameraHost.shared
        let micHost = SquelchMicHost.shared
        pulseMode = camHost.pulseScrubMode
        pulseEnabled = camHost.pulseScrubEnabled
        flickerEnabled = camHost.lightFlickerScrubEnabled
        let chosenCamID = mode == .camera ? camHost.cameraDeviceID : nil
        let micDuck = micHost.keystrokeDucking
        let micMouseDuck = micHost.mouseClickDucking
        let micLPF = micHost.lowPass8kHz
        let micGate = micHost.hardNoiseGate
        let micENF = micHost.enfScrub
        micLPFEnabled = micLPF
        micGateEnabled = micGate
        micENFEnabled = micENF

        // Kept in the temporary folder, which macOS empties; "Show files" opens it.
        let df = DateFormatter()
        df.dateFormat = "HHmmss"
        let parent = FileManager.default.temporaryDirectory
        let folder = parent.appendingPathComponent("Squelch-Test-\(df.string(from: Date()))", isDirectory: true)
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
        if mode == .typing {
            SquelchKeystrokeCalibrator.shared.beginLiveTestTake()
        }
        installKeyMonitors()

        queue.async { [weak self] in
            guard let self else { return }
            self.folderURL = folder
            self.rawURL = rURL
            self.squelchURL = sURL
            self.sessionStarted = false
            self.face = nil
            self.measuring = mode == .typing
            self.cameraSince = nil
            self.closeSince = nil
            self.firstAudioPTS = nil
            self.firstAudioHostTime = nil
            self.loggedKeyEvents = []
            self.keyTimings = []
            self.videoFrameCount = 0
            self.tracesWithout = CompareTraces()
            self.tracesWith = CompareTraces()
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
                mouseClickDucking: micMouseDuck,
                lowPass8kHz: micLPF,
                hardNoiseGate: micGate,
                enfScrub: micENF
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
        let learnedLive = cal.isRunning
        cal.endLiveTestTake()
        cal.writeDiagnostics()

        timer?.invalidate()
        timer = nil
        removeKeyMonitors()
        status = ""
        analyzing = !discard

        queue.async { [weak self] in
            guard let self else { return }
            self.session?.stopRunning()
            self.session = nil

            // Cancelled before the first picture counted: there is nothing to finish.
            if !self.sessionStarted { self.rawWriter?.cancelWriting(); self.squelchWriter?.cancelWriting() }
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
                    self.status = ""
                }

                // The attacks on the pulse and light flicker see only the saved clips, both the same ones.
                var pulses = [PulseAttack.Findings(), PulseAttack.Findings()]
                var videoENFs: [ENFAnalyzer.VideoResult?] = [nil, nil]
                if self.mode == .camera {
                    let clips = [rURL, sURL], lock = NSLock()
                    DispatchQueue.concurrentPerform(iterations: 2) { i in
                        let found = PulseAttack.findings(in: clips[i])
                        let enf = ENFAnalyzer.analyzeVideo(url: clips[i])
                        lock.lock()
                        pulses[i] = found
                        videoENFs[i] = enf
                        lock.unlock()
                    }
                }
                let rawBPM = PulseAttack.agreed(pulses[0].clear)
                let pulseLeaks = rawBPM.map { pulses[1].shows($0) } ?? false

                // Honest audio-only detection directly from the written .mov tracks (never peeks at loggedEvents).
                let rawPCM = KeystrokeAudioAnalyzer.readMonoPCM(from: rURL)
                let squelchPCM = KeystrokeAudioAnalyzer.readMonoPCM(from: sURL)
                let emptyAudioENF = ENFAnalyzer.AudioResult(gridHz: nil, strongestHarmonicHz: 50, snrDB: 0)
                let rawAudioENF = rawPCM.map { ENFAnalyzer.analyzeAudio(samples: $0.samples, sampleRate: $0.sampleRate) } ?? emptyAudioENF
                let squelchAudioENF = squelchPCM.map { ENFAnalyzer.analyzeAudio(samples: $0.samples, sampleRate: $0.sampleRate) } ?? emptyAudioENF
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
                    pulseLeaks: pulseLeaks,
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
                    attackerKeysKnown: keysKnownAtAttack,
                    rawAudioENF: rawAudioENF,
                    squelchAudioENF: squelchAudioENF,
                    rawVideoENF: videoENFs[0],
                    squelchVideoENF: videoENFs[1],
                    lowPassEnabled: self.micLPFEnabled,
                    hardGateEnabled: self.micGateEnabled,
                    audioENFEnabled: self.micENFEnabled,
                    videoENFEnabled: self.flickerEnabled
                )

                DispatchQueue.main.async {
                    if !self.unkeptTestFolders.contains(folder) {
                        self.unkeptTestFolders.append(folder)
                    }
                    self.lastResult = result
                    self.status = ""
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

    /// Asks whether to delete temporary test recordings when closing the Test window (defaults to deleting;
    /// skipped automatically in `--developer` mode so recordings stay around for iteration).
    @MainActor
    func promptCleanupOnWindowClose() {
        cancelTest()
        let existing = unkeptTestFolders.filter { FileManager.default.fileExists(atPath: $0.path) }
        unkeptTestFolders = existing
        guard !existing.isEmpty else { return }
        guard !SquelchKeystrokeCalibrator.developerMode,
              !CommandLine.arguments.contains("--snapshot") else { return }

        let alert = NSAlert()
        alert.messageText = existing.count == 1 ? "Delete test recording?" : "Delete \(existing.count) test recordings?"
        alert.informativeText = "The temporary “Without Squelch” clip contains your unfiltered test microphone or camera recording."
        alert.addButton(withTitle: "Delete Recording")
        alert.addButton(withTitle: "Keep Files")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            for url in existing {
                try? FileManager.default.removeItem(at: url)
            }
            unkeptTestFolders.removeAll()
            lastResult = nil
            status = ""
        } else {
            // Explicitly kept by user: don't prompt again for these folders.
            unkeptTestFolders.removeAll()
        }
    }

    func copyLLMPrompt() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(Self.llmPrompt, forType: .string)
        status = "LLM comparison prompt copied to clipboard."
    }

    /// Real webcams, never Squelch Camera or Podium Camera.
    private static var physicalCameras: [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera], mediaType: .video, position: .unspecified).devices.filter {
            $0.localizedName != SquelchIdentity.squelch.cameraDeviceName && $0.localizedName != SquelchIdentity.podium.cameraDeviceName
        }
    }
    static var hasCamera: Bool { !physicalCameras.isEmpty }

    // MARK: - Capture & Dual AVAssetWriter Setup

    private func configureCaptureAndWriters(chosenCamID: String?, rawURL: URL, squelchURL: URL) -> Bool {
        let cap = AVCaptureSession()
        cap.beginConfiguration()
        if cap.canSetSessionPreset(.hd1280x720) { cap.sessionPreset = .hd1280x720 }

        // The typing test runs with sound only.
        let cameras = Self.physicalCameras
        if let chosenCamID {
            guard let camera = cameras.first(where: { $0.uniqueID == chosenCamID }) ?? cameras.first,
                  let camIn = try? AVCaptureDeviceInput(device: camera), cap.canAddInput(camIn) else {
                cap.commitConfiguration()
                DispatchQueue.main.async { self.status = "No camera found." }
                return false
            }
            cap.addInput(camIn)
        }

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

        guard let (rw, rvIn, rvAd, raIn) = makeWriter(url: rawURL, picture: chosenCamID != nil),
              let (sw, svIn, svAd, saIn) = makeWriter(url: squelchURL, picture: chosenCamID != nil) else {
            DispatchQueue.main.async { self.status = "Could not initialize movie writers." }
            return false
        }

        self.session = cap
        self.rawWriter = rw; self.rawVideoIn = rvIn; self.rawVideoAdaptor = rvAd; self.rawAudioIn = raIn
        self.squelchWriter = sw; self.squelchVideoIn = svIn; self.squelchVideoAdaptor = svAd; self.squelchAudioIn = saIn
        return true
    }

    private func makeWriter(url: URL, picture: Bool) -> (AVAssetWriter, AVAssetWriterInput?, AVAssetWriterInputPixelBufferAdaptor?, AVAssetWriterInput)? {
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

        guard !picture || w.canAdd(vIn), w.canAdd(aIn) else { return nil }
        if picture { w.add(vIn) }
        w.add(aIn)
        guard w.startWriting() else { return nil }
        return (w, picture ? vIn : nil, picture ? adaptor : nil, aIn)
    }

    // MARK: - Sample Delegate

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard !finishing.withLock({ $0 }) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)

        if output is AVCaptureVideoDataOutput, let frame = CMSampleBufferGetImageBuffer(sampleBuffer) {
            videoFrameCount += 1
            followFace(frame)
            if !readyToMeasure(at: pts.seconds) {
                if videoFrameCount % 2 == 0 { let picture = small(frame); show(picture, picture) }
                return
            }
        }
        guard measuring else { return }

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

        if let rIn = rawVideoIn, rIn.isReadyForMoreMediaData {
            rawVideoAdaptor?.append(src, withPresentationTime: pts)
        }
        if let colour = Self.skinMean(src, face: face) {
            tracesWithout.add(colour: colour.y)
        }
        if let grid = Self.scanlineModeMean(src) {
            tracesWithout.add(grid: grid)
        }

        guard let copy = Self.copyBGRA(src) else { return }
        let now = CFAbsoluteTimeGetCurrent()
        if flickerEnabled {
            flickerFilter.process(copy, at: now)
        }
        if pulseEnabled {
            pulseFilter.process(copy, at: now, mode: pulseMode)
        }
        if let colour = Self.skinMean(copy, face: face) {
            tracesWith.add(colour: colour.y)
        }
        if let grid = Self.scanlineModeMean(copy) {
            tracesWith.add(grid: grid)
        }
        if let sIn = squelchVideoIn, sIn.isReadyForMoreMediaData {
            squelchVideoAdaptor?.append(copy, withPresentationTime: pts)
        }
        if videoFrameCount % 2 == 0 { show(small(src), small(copy)) }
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
        if mode == .typing {
            SquelchKeystrokeCalibrator.shared.feedLiveTestAudio(samples)
        }
        tracesWithout.add(sound: samples)
        dsp?.process(&samples, channels: 1)
        tracesWith.add(sound: samples)
        if videoFrameCount == 0 { show(nil, nil) }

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

    private func small(_ frame: CVPixelBuffer) -> CGImage? {
        let image = CIImage(cvPixelBuffer: frame)
        let scale = 640 / image.extent.width
        let reduced = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return imageContext.createCGImage(reduced, from: reduced.extent)
    }

    private func show(_ without: CGImage?, _ with: CGImage?) {
        let now = CompareMoment(without: tracesWithout.side(without), with: tracesWith.side(with))
        DispatchQueue.main.async { if self.isRecording { self.moment = now } }
    }

    private func startCountdownTimer() {
        timer?.invalidate()
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self, self.isRecording, self.guidance == nil else { return }
            let elapsed = max(0, CFAbsoluteTimeGetCurrent() - self.startHostTime)
            self.progress = min(1.0, elapsed / self.durationSeconds)
            self.secondsRemaining = max(0, Int(ceil(self.durationSeconds - elapsed)))
            self.elapsedSeconds = Int(elapsed)
            let typed = self.mode == .typing && self.keystrokeCount >= 12 && CFAbsoluteTimeGetCurrent() - self.lastKeyAt > 1.5
            if typed || elapsed >= (self.mode == .camera ? Self.cameraSeconds : self.durationSeconds) {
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
            guard let self else { return ev }
            if ev.modifierFlags.contains(.command) { return ev }
            if self.mode == .typing, self.isRecording, !self.analyzing {
                if ev.type == .keyDown, ev.keyCode == 53 {
                    self.cancelTest()
                    return nil
                }
                if ev.type == .keyDown, (ev.keyCode == 36 || ev.keyCode == 76), self.keystrokeCount >= 3 {
                    self.stopTest()
                    return nil
                }
                self.handleKeyEvent(ev)
                // Swallow key events in the window during the typing test so macOS never plays NSBeep.
                return nil
            }
            self.handleKeyEvent(ev)
            return ev
        }
        let mouseMask: NSEvent.EventTypeMask = [
            .leftMouseDown, .leftMouseUp,
            .rightMouseDown, .rightMouseUp,
            .otherMouseDown, .otherMouseUp,
        ]
        globalMouseMon = NSEvent.addGlobalMonitorForEvents(matching: mouseMask) { [weak self] _ in
            self?.dsp?.triggerMouseClick()
        }
        localMouseMon = NSEvent.addLocalMonitorForEvents(matching: mouseMask) { [weak self] ev in
            self?.dsp?.triggerMouseClick()
            return ev
        }
    }

    private func handleKeyEvent(_ ev: NSEvent) {
        dsp?.triggerKeystroke()
        let stamp = CFAbsoluteTimeGetCurrent()
        let kind = ev.type == .keyUp ? "up" : (ev.isARepeat ? "repeat" : "down")
        queue.async { self.keyTimings.append((stamp, kind)) }
        guard ev.type == .keyDown, !ev.isARepeat else { return }
        if mode == .typing {
            SquelchKeystrokeCalibrator.shared.guessLiveTestKey(ev)
        }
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
        DispatchQueue.main.async { self.keystrokeCount += 1; self.lastKeyAt = now }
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
        if let m = globalMouseMon { NSEvent.removeMonitor(m); globalMouseMon = nil }
        if let m = localMouseMon { NSEvent.removeMonitor(m); localMouseMon = nil }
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

    /// Where the face is, 0 to 1 from the top left. Looked for in every fifth frame.
    private func followFace(_ frame: CVPixelBuffer) {
        guard videoFrameCount % 5 == 1 else { return }
        let request = VNDetectFaceRectanglesRequest()
        try? VNImageRequestHandler(cvPixelBuffer: frame).perform([request])
        guard let found = request.results?.map(\.boundingBox).max(by: { $0.width < $1.width }) else {
            face = nil
            return
        }
        let now = CGRect(x: found.minX, y: 1 - found.maxY, width: found.width, height: found.height)
        // Close to the old place: move there gently, so that the measured skin does not jump.
        if let old = face, abs(old.midX - now.midX) < now.width / 3, abs(old.midY - now.midY) < now.height / 3 {
            func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a * 0.7 + b * 0.3 }
            face = CGRect(x: mix(old.minX, now.minX), y: mix(old.minY, now.minY), width: mix(old.width, now.width), height: mix(old.height, now.height))
        } else {
            face = now
        }
    }

    /// Before the camera test counts, the face has to be close enough for a while, and the camera needs time to
    /// settle its brightness. Nothing is recorded until then.
    private func readyToMeasure(at time: Double) -> Bool {
        if measuring { return true }
        if cameraSince == nil { cameraSince = time }
        let next: Guidance = face.map { $0.width >= Self.closeEnough ? .holdStill : .comeCloser } ?? .showFace
        if next != .holdStill { closeSince = nil } else if closeSince == nil { closeSince = time }
        if let closeSince, time - closeSince >= 1.5, time - (cameraSince ?? time) >= 5 {
            measuring = true
            let start = CFAbsoluteTimeGetCurrent()
            DispatchQueue.main.async { self.startHostTime = start; self.guidance = nil }
            return true
        }
        DispatchQueue.main.async { if self.isRecording, self.guidance != next { self.guidance = next } }
        return false
    }

    /// Mean colour of the skin inside the face.
    private static func skinMean(_ pb: CVPixelBuffer, face: CGRect?) -> SIMD3<Double>? {
        guard let face, CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let raw = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let base = raw.assumingMemoryBound(to: UInt8.self)
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), bpr = CVPixelBufferGetBytesPerRow(pb)
        let skin = face.insetBy(dx: face.width * 0.15, dy: face.height * 0.1)
        let columns = max(0, Int(skin.minX * CGFloat(w)))..<max(1, min(w, Int(skin.maxX * CGFloat(w))))
        let rows = max(0, Int(skin.minY * CGFloat(h)))..<max(1, min(h, Int(skin.maxY * CGFloat(h))))
        guard columns.count > 20, rows.count > 20 else { return nil }
        var sum = SIMD3<Double>.zero
        var count = 0
        for y in stride(from: rows.lowerBound, to: rows.upperBound, by: 2) {
            let row = base.advanced(by: y * bpr)
            for x in stride(from: columns.lowerBound, to: columns.upperBound, by: 2) {
                let b = Float(row[x * 4]) / 255.0
                let g = Float(row[x * 4 + 1]) / 255.0
                let r = Float(row[x * 4 + 2]) / 255.0
                if PulseScrubber.skinWeight(r: r, g: g, b: b) > 0.35 {
                    sum += SIMD3(Double(r), Double(g), Double(b))
                    count += 1
                }
            }
        }
        return count > 200 ? sum / Double(count) : nil
    }

    /// Spatial rolling-shutter vertical mode (2.4 cycles/frame) across horizontal scanlines for the live GRID trace.
    private static func scanlineModeMean(_ pb: CVPixelBuffer) -> Double? {
        guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let raw = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let base = raw.assumingMemoryBound(to: UInt8.self)
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), bpr = CVPixelBufferGetBytesPerRow(pb)
        guard w >= 32, h >= 36 else { return nil }
        let bands = 36, xStep = max(1, w / 32)
        var modeSum = 0.0
        for b in 0..<bands {
            let y = (2 * b + 1) * h / (2 * bands)
            let row = base.advanced(by: y * bpr)
            var lumaSum = 0, cnt = 0
            for x in stride(from: 0, to: w, by: xStep) {
                let p = row + x * 4
                lumaSum += (29 * Int(p[0]) + 150 * Int(p[1]) + 77 * Int(p[2])) >> 8
                cnt += 1
            }
            let rowMean = Double(lumaSum) / Double(max(1, cnt))
            modeSum += rowMean * cos(2.0 * .pi * 2.4 * Double(b) / Double(bands))
        }
        return modeSum / Double(bands)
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
