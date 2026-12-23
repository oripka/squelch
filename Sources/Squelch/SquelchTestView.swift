import AVFoundation
import SwiftUI

/// One moment of the running test: the picture, sound and skin colour of the call, without and with Squelch.
struct CompareMoment {
    struct Side {
        var picture: CGImage?
        /// Loudness over the last seconds, oldest first, 0 to 1.
        var sound: [Float] = []
        /// Mean skin colour per frame over the last seconds, as the difference from its average.
        var colour: [Double] = []
    }
    var without = Side()
    var with = Side()
}

/// The test for everybody: type or look into the camera, and see what others get without and with Squelch.
struct SquelchTestView: View {
    typealias Mode = SquelchCompareRecorder.Mode
    var demo: CompareMoment?
    @State private var recorder = SquelchCompareRecorder.shared
    @State private var mic = SquelchMicHost.shared
    @State private var player = ClipPair()
    @State private var mode = Mode.typing
    @State private var text = ""
    @FocusState private var typing: Bool

    private var recording: Bool { recorder.isRecording && !recorder.analyzing }
    private var result: SquelchCompareRecorder.Result? { recorder.mode == mode && !recorder.isRecording ? recorder.lastResult : nil }
    private var moment: CompareMoment? { demo ?? (recorder.mode == mode ? recorder.moment : nil) }

    var body: some View {
        VStack(spacing: 18) {
            HStack(spacing: 4) {
                modeButton("Typing", "keyboard.fill", .typing)
                modeButton("Camera", "video.fill", .camera)
            }
            .padding(4)
            .background(Capsule().fill(Color.white.opacity(0.07)))
            .disabled(recorder.isRecording)

            Text(instruction)
                .font(.system(size: 19, weight: .semibold))
                .multilineTextAlignment(.center)
                .frame(minHeight: 26)

            HStack(alignment: .top, spacing: 16) {
                side("Without Squelch", protected: false)
                side("With Squelch", protected: true)
            }

            if mode == .typing, recording {
                TextField("Type here", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 15))
                    .frame(width: 380)
                    .focused($typing)
                    .onAppear { typing = true }
            } else {
                button
            }

            if let note {
                Text(note).font(.system(size: 12)).foregroundStyle(SquelchTheme.amber).multilineTextAlignment(.center)
            }
            if result != nil {
                Menu("More") {
                    Button("Show files") { recorder.revealLastResultInFinder() }
                    Button("Copy a prompt for an AI check") { recorder.copyLLMPrompt() }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .foregroundStyle(.secondary)
            }
        }
        .padding(24)
        .frame(width: 720)
        .background(SquelchTheme.bg)
        .preferredColorScheme(.dark)
        .onChange(of: recorder.lastResult?.rawURL) { if let result { player.load(result) } else { player.unload() } }
        .onChange(of: mode) { if let result { player.load(result) } else { player.unload() } }
        .onDisappear { player.unload(); recorder.cancelTest() }
    }

    private var instruction: String {
        if recorder.analyzing { return "One moment…" }
        if recording {
            return mode == .typing ? "Now type: my secret plan for monday" : "Look into the camera and hold still: \(max(0, Int(SquelchCompareRecorder.cameraSeconds) - recorder.elapsedSeconds))"
        }
        if result != nil { return mode == .typing ? "Press play and listen to both" : "Looks the same to you, not to software" }
        return mode == .typing ? "Can others hear what you type?" : "Can software see your pulse?"
    }

    private var note: String? {
        if !recorder.status.isEmpty { return recorder.status }
        return mic.resolvedInputMuted && mode == .typing ? "Your microphone is muted." : nil
    }

    @ViewBuilder private var button: some View {
        if recorder.isRecording {
            if mode == .camera && recording { Button("Cancel") { recorder.cancelTest() }.buttonStyle(.bordered).controlSize(.large) } else { ProgressView().controlSize(.small) }
        } else {
            Button {
                text = ""
                player.unload()
                recorder.startTest(mode)
            } label: {
                Text(result == nil ? "Start" : "Try again")
            }
            .buttonStyle(SquelchMainButtonStyle())
            .keyboardShortcut(.defaultAction)
        }
    }

    private func modeButton(_ title: String, _ symbol: String, _ value: Mode) -> some View {
        Button { mode = value } label: {
            Label(title, systemImage: symbol)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(mode == value ? .black : Color.white.opacity(0.75))
                .frame(width: 120, height: 30)
                .background(Capsule().fill(mode == value ? Color.white : .clear))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(mode == value ? .isSelected : [])
    }

    private func side(_ title: String, protected: Bool) -> some View {
        let color = protected ? SquelchTheme.green : SquelchTheme.red
        let now = protected ? moment?.with : moment?.without
        let clip = protected ? player.with : player.without
        return VStack(spacing: 10) {
            Text(title).font(.system(size: 14, weight: .semibold)).foregroundStyle(color)
            ZStack {
                Color.white.opacity(0.05)
                if mode == .typing {
                    SoundTrace(levels: now?.sound ?? []).fill(color).padding(.horizontal, 14).padding(.vertical, 24)
                    if result != nil {
                        Button { player.play(protected: protected) } label: {
                            Image(systemName: player.playing == protected ? "pause.circle.fill" : "play.circle.fill")
                                .font(.system(size: 46)).symbolRenderingMode(.palette).foregroundStyle(.black, .white)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Play \(title)")
                    }
                } else {
                    if let clip, result != nil {
                        ClipView(player: clip)
                    } else if let picture = now?.picture {
                        Image(decorative: picture, scale: 1).resizable().scaledToFill()
                    } else {
                        Image(systemName: "person.fill").font(.system(size: 54)).foregroundStyle(Color.white.opacity(0.18))
                    }
                    VStack {
                        Spacer()
                        ColourTrace(values: now?.colour ?? [], range: colourRange)
                            .stroke(color, style: StrokeStyle(lineWidth: 2, lineJoin: .round))
                            .frame(height: 34).padding(8)
                            .background(.black.opacity(0.55))
                    }
                }
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(SquelchTheme.border, lineWidth: 1))
            Text(verdict(protected: protected) ?? " ").font(.system(size: 15, weight: .semibold))
        }
        .frame(maxWidth: .infinity)
    }

    /// One short line under each side, only from what this test measured.
    private func verdict(protected: Bool) -> String? {
        guard let result else { return nil }
        if mode == .typing {
            let typed = result.rawKeystrokeScore.loggedKeystrokes
            guard typed > 0 else { return "Nothing typed" }
            guard result.rawZeroPercent < 99.5 else { return "No sound" }
            let heard = protected ? result.squelchKeystrokeScore.matchedKeystrokes : result.rawKeystrokeScore.matchedKeystrokes
            return "\(heard) of \(typed) keys heard"
        }
        guard let real = result.rawBPM else { return "No pulse found" }
        guard protected else { return "Pulse: about \(Int(real.rounded()))" }
        guard let shown = result.squelchBPM else { return "No pulse found" }
        return abs(shown - real) >= 5 ? "Reads a wrong pulse: \(Int(shown.rounded()))" : "Pulse: about \(Int(shown.rounded()))"
    }

    /// The same scale on both sides, so the curves can be compared.
    private var colourRange: Double {
        max(0.0005, ((moment?.without.colour ?? []) + (moment?.with.colour ?? [])).map(abs).max() ?? 0)
    }
}

private struct SoundTrace: Shape {
    let levels: [Float]
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let slots = CGFloat(CompareTraces.soundSlots), width = rect.width / slots
        for (i, level) in levels.enumerated() {
            let height = max(1, rect.height * CGFloat(min(1, level)))
            p.addRect(CGRect(x: rect.maxX - CGFloat(levels.count - i) * width, y: rect.midY - height / 2, width: max(1, width * 0.6), height: height))
        }
        if levels.isEmpty { p.addRect(CGRect(x: rect.minX, y: rect.midY, width: rect.width, height: 1)) }
        return p
    }
}

private struct ColourTrace: Shape {
    let values: [Double]
    let range: Double
    func path(in rect: CGRect) -> Path {
        var p = Path()
        guard values.count > 1 else {
            p.move(to: CGPoint(x: rect.minX, y: rect.midY)); p.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
            return p
        }
        let step = rect.width / CGFloat(CompareTraces.colourSlots - 1)
        for (i, v) in values.enumerated() {
            let point = CGPoint(x: rect.maxX - CGFloat(values.count - 1 - i) * step, y: rect.midY - rect.height / 2 * CGFloat(v / range))
            if i == 0 { p.move(to: point) } else { p.addLine(to: point) }
        }
        return p
    }
}

/// Collects the curves on the capture queue.
struct CompareTraces {
    static let soundSlots = 110
    static let colourSlots = 150

    private var sound: [Float] = []
    private var colour: [Double] = []
    private var peak: Float = 0
    private var samples = 0

    /// One bar for every 30 ms of sound.
    mutating func add(sound buffer: [Float]) {
        for s in buffer {
            peak = max(peak, abs(s))
            samples += 1
            guard samples == 1_440 else { continue }
            // Loudness in decibels, -60 dB and quieter is nothing: a key press is far quieter than speech.
            sound.append(peak > 0 ? max(0, 1 + 20 * log10(peak) / 60) : 0)
            if sound.count > Self.soundSlots { sound.removeFirst() }
            peak = 0; samples = 0
        }
    }

    mutating func add(colour value: Double) {
        colour.append(value)
        if colour.count > Self.colourSlots { colour.removeFirst() }
    }

    func side(_ picture: CGImage?) -> CompareMoment.Side {
        let smooth = colour.count < 5 ? [] : (2..<colour.count - 2).map { i in colour[i - 2...i + 2].reduce(0, +) / 5 }
        let mean = smooth.isEmpty ? 0 : smooth.reduce(0, +) / Double(smooth.count)
        return CompareMoment.Side(picture: picture, sound: sound, colour: smooth.map { $0 - mean })
    }
}

/// The two recorded clips. Typing: one is played and heard. Camera: both run side by side, silent, again and again.
@MainActor @Observable
final class ClipPair {
    private(set) var without: AVPlayer?
    private(set) var with: AVPlayer?
    /// Which side is heard: true for the protected one, nil for none.
    private(set) var playing: Bool?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    func load(_ result: SquelchCompareRecorder.Result) {
        unload()
        let pair = [result.rawURL, result.squelchURL].map { url in
            let player = AVPlayer(url: url)
            player.automaticallyWaitsToMinimizeStalling = false
            player.actionAtItemEnd = .pause
            return player
        }
        without = pair[0]; with = pair[1]
        let silent = SquelchCompareRecorder.shared.mode == .camera
        observers = pair.map { player in
            NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: player.currentItem, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if silent { if player === self.without { self.showBoth() } } else { self.stop() }
                }
            }
        }
        if silent { showBoth() }
    }

    func unload() {
        stop()
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
        without = nil; with = nil
    }

    func play(protected: Bool) {
        let again = playing == protected
        stop()
        guard !again, let player = protected ? with : without else { return }
        player.isMuted = false
        player.play()
        playing = protected
    }

    private func showBoth() {
        let start = CMTimeAdd(CMClockGetTime(CMClockGetHostTimeClock()), CMTime(value: 1, timescale: 5))
        for player in [without, with].compactMap({ $0 }) {
            player.isMuted = true
            player.setRate(1, time: .zero, atHostTime: start)
        }
    }

    private func stop() {
        for player in [without, with].compactMap({ $0 }) { player.pause(); player.seek(to: .zero) }
        playing = nil
    }
}

private struct ClipView: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspectFill
        view.layer = layer
        view.wantsLayer = true
        return view
    }
    func updateNSView(_ view: NSView, context: Context) { (view.layer as? AVPlayerLayer)?.player = player }
}

extension CompareMoment {
    /// Made-up curves, only for `--snapshot … --demo live`.
    static var example: CompareMoment {
        func side(_ click: Float) -> Side { Side(sound: (0..<CompareTraces.soundSlots).map { $0 % 9 == 4 ? click : 0.08 }) }
        return CompareMoment(without: side(0.7), with: side(0.08))
    }
}
