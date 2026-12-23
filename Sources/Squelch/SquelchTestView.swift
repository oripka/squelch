import AVFoundation
import SquelchCore
import SwiftUI

/// One moment of the running test: the picture, sound and skin colour of the call, without and with Squelch.
struct CompareMoment {
    struct Side {
        var picture: CGImage?
        /// Loudness over the last seconds, oldest first, 0 to 1.
        var sound: [Float] = []
        /// Seconds of sound so far, and whether any of it was more than pure zero. Even a quiet room is never zero.
        var soundSeconds = 0.0
        var heardAnything = false
        /// Mean skin colour per frame over the last seconds, as the difference from its average.
        var colour: [Double] = []
        /// High-frequency rolling-shutter scanline flicker per frame (100/120 Hz power-grid alias).
        var grid: [Double] = []
    }
    var without = Side()
    var with = Side()
}

/// The test for everybody: type or look into the camera, and see what others get without and with Squelch.
struct SquelchTestView: View {
    typealias Mode = SquelchCompareRecorder.Mode
    var demo: CompareMoment?
    @State private var recorder = SquelchCompareRecorder.shared
    @State private var calibrator = SquelchKeystrokeCalibrator.shared
    @State private var mic = SquelchMicHost.shared
    @State private var player = ClipPair()
    @State private var mode = Mode.typing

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

            if mode == .typing, !noSound {
                typingGuessStrip
            } else if mode == .camera, (recording || result != nil) {
                cameraSignalsView
            }

            button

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
        .onDisappear {
            player.unload()
            recorder.promptCleanupOnWindowClose()
        }
    }

    /// The microphone delivers nothing at all: wrong microphone, or something in between holds the sound back.
    private var noSound: Bool {
        guard mode == .typing else { return false }
        if let result { return result.rawZeroPercent >= 99.5 }
        guard recording, let live = moment?.without else { return false }
        return live.soundSeconds >= 2 && !live.heardAnything
    }

    private var instruction: String {
        if recorder.analyzing { return "One moment…" }
        if noSound { return "Your microphone sends no sound" }
        if recording {
            switch recorder.guidance {
            case .showFace: return "Look into the camera"
            case .comeCloser: return "Come closer"
            case .holdStill: return "Good. Now hold still"
            case nil: break
            }
            return mode == .typing ? "Now type: my secret plan for monday" : "Hold still: \(max(0, Int(SquelchCompareRecorder.cameraSeconds) - recorder.elapsedSeconds))"
        }
        if let result {
            if mode == .typing { return "Press play and listen to both" }
            if result.rawBPM == nil { return "Not clear enough, please try again" }
            return result.pulseLeaks ? "Your pulse was not hidden this time" : "Looks the same to you, not to software"
        }
        return mode == .typing ? "Can others hear what you type?" : "Can software see your pulse?"
    }

    private var note: String? {
        if !recorder.status.isEmpty { return recorder.status }
        if mode == .camera, let result, result.rawBPM == nil { return "Sit close, with light on your face, and hold still." }
        if noSound { return "Check “\(mic.resolvedInput?.name ?? "the microphone")” in System Settings › Sound › Input. In a virtual machine, the Mac outside must allow the microphone too." }
        return mic.resolvedInputMuted && mode == .typing ? "Your microphone is muted." : nil
    }

    @ViewBuilder private var button: some View {
        if recorder.isRecording {
            if recording {
                HStack(spacing: 12) {
                    Button("Cancel") { recorder.cancelTest() }
                        .buttonStyle(SquelchQuietButtonStyle())
                    if mode == .typing, recorder.keystrokeCount >= 4 {
                        Button("Finish") { recorder.stopTest() }
                            .buttonStyle(SquelchQuietButtonStyle())
                    }
                }
            } else {
                ProgressView().controlSize(.small)
            }
        } else {
            Button {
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
                    if result != nil, !noSound {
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
                    VStack(spacing: 3) {
                        Spacer()
                        VStack(spacing: 3) {
                            HStack(spacing: 6) {
                                Text("PULSE")
                                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(color.opacity(0.85))
                                    .frame(width: 34, alignment: .leading)
                                ColourTrace(values: now?.colour ?? [])
                                    .stroke(color, style: StrokeStyle(lineWidth: 1.8, lineJoin: .round))
                                    .frame(height: 16)
                            }
                            HStack(spacing: 6) {
                                Text("GRID")
                                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(color.opacity(0.75))
                                    .frame(width: 34, alignment: .leading)
                                ColourTrace(values: now?.grid ?? [])
                                    .stroke(color.opacity(0.85), style: StrokeStyle(lineWidth: 1.4, lineJoin: .round))
                                    .frame(height: 13)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(.black.opacity(0.58))
                    }
                }
            }
            .frame(width: 328, height: 184)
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
        guard let real = result.rawBPM else { return protected ? nil : "No clear pulse" }
        guard protected else { return "Pulse: about \(Int(real.rounded()))" }
        return result.pulseLeaks ? "Pulse can still be read" : "Pulse not found"
    }

    /// Live monospaced key-guessing ticker while typing, and side-by-side decoded text once the take finishes.
    @ViewBuilder private var typingGuessStrip: some View {
        if recording {
            let trail = calibrator.liveTrail
            let trained = calibrator.readiness.isUsable
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("What software reads from the key sounds")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if !trained {
                        Text("Learning your keyboard on this run…")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(SquelchTheme.amber)
                    } else if let acc = calibrator.liveRecentAccuracy {
                        Text("\(acc.right)/\(acc.of) right")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(acc.right > 0 ? SquelchTheme.red : .secondary)
                    }
                }
                if trail.isEmpty {
                    monoPromptRow(label: "You typed", labelColor: .secondary, ghost: "my secret plan for monday", showCursor: true)
                    monoPromptRow(label: "Without Squelch", labelColor: SquelchTheme.red, ghost: "·························", showCursor: false)
                    monoPromptRow(label: "With Squelch", labelColor: SquelchTheme.green, ghost: "·························", showCursor: false)
                } else {
                    monoTickerRow(
                        label: "You typed",
                        labelColor: .secondary,
                        chars: trail.map { $0.typed == " " ? "␣" : $0.typed },
                        colors: Array(repeating: Color.white.opacity(0.92), count: trail.count),
                        bold: false,
                        showCursor: true
                    )
                    monoTickerRow(
                        label: "Without Squelch",
                        labelColor: SquelchTheme.red,
                        chars: trail.map { item in item.guessed.map { $0 == " " ? "␣" : $0 } ?? "·" },
                        colors: trail.map { item in
                            guard let g = item.guessed else { return Color.white.opacity(0.25) }
                            return g == item.typed ? SquelchTheme.red : Color.white.opacity(0.38)
                        },
                        bold: true,
                        showCursor: false
                    )
                    monoTickerRow(
                        label: "With Squelch",
                        labelColor: SquelchTheme.green,
                        chars: Array(repeating: "·", count: trail.count),
                        colors: Array(repeating: SquelchTheme.green.opacity(0.5), count: trail.count),
                        bold: false,
                        showCursor: false
                    )
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(SquelchTheme.cardActive))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(SquelchTheme.borderActive, lineWidth: 1))
            .animation(.easeOut(duration: 0.12), value: trail.count)
        } else if let result, result.rawKeystrokeScore.loggedKeystrokes > 0,
                  let rawDec = result.rawDecoded, let protDec = result.squelchDecoded {
            let trained = result.attackerKeysKnown >= 2
            let actual = Array(result.actualTypedText.suffix(36)).map { $0 == " " ? "␣" : String($0) }
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("What software read from the key sounds")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if !trained {
                        Text("Keyboard learned · press Try again to watch it guess")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(SquelchTheme.teal)
                    }
                }
                monoResultRow(
                    label: "You typed",
                    labelColor: .secondary,
                    text: actual.isEmpty ? "(no letters or digits)" : actual.joined(),
                    reference: nil,
                    accent: Color.white.opacity(0.9),
                    badge: nil
                )
                monoResultRow(
                    label: "Without Squelch",
                    labelColor: SquelchTheme.red,
                    text: trained
                        ? (rawDec.decodedText.isEmpty ? "(nothing heard)" : String(rawDec.decodedText.suffix(36)).replacingOccurrences(of: " ", with: "␣"))
                        : String(repeating: "·", count: max(1, actual.count)),
                    reference: trained ? actual.joined() : nil,
                    accent: SquelchTheme.red,
                    badge: trained ? rawDec.characterAccuracyPercent.map { "\(Int($0.rounded()))%" } : nil
                )
                monoResultRow(
                    label: "With Squelch",
                    labelColor: SquelchTheme.green,
                    text: trained
                        ? (protDec.decodedText.isEmpty ? "(nothing heard)" : String(protDec.decodedText.suffix(36)).replacingOccurrences(of: " ", with: "␣"))
                        : "(silenced)",
                    reference: trained && !protDec.decodedText.isEmpty ? actual.joined() : nil,
                    accent: SquelchTheme.green,
                    badge: trained ? (protDec.decodedText.isEmpty ? "0%" : protDec.characterAccuracyPercent.map { "\(Int($0.rounded()))%" }) : nil
                )
                Divider().opacity(0.22).padding(.vertical, 2)
                audioSignalsRows(result)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(SquelchTheme.card))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(SquelchTheme.border, lineWidth: 1))
        }
    }

    @ViewBuilder private func audioSignalsRows(_ res: SquelchCompareRecorder.Result) -> some View {
        let hfCut = min(99, max(0, Int(((1.0 - pow(10.0, -res.highFreqAttenuationDB / 10.0)) * 100.0).rounded())))
        let rawENFText: String = {
            if let g = res.rawAudioENF.gridHz {
                return String(format: "%.2f Hz hum (+%d dB)", g, Int(res.rawAudioENF.snrDB.rounded()))
            }
            return "Below room floor"
        }()
        let sqENFText: String = {
            if !res.audioENFEnabled { return "Off in Settings" }
            if res.squelchAudioENF.detected {
                return String(format: "%.2f Hz still heard", res.squelchAudioENF.gridHz ?? 50)
            }
            return "Hidden"
        }()
        let sqENFGood = res.audioENFEnabled && !res.squelchAudioENF.detected
        signalRow(
            title: "Power-grid timestamp",
            without: rawENFText,
            withoutAlert: res.rawAudioENF.detected,
            with: sqENFText,
            withGood: sqENFGood
        )
        signalRow(
            title: ">7.5 kHz & ultrasonic",
            without: "Unfiltered",
            withoutAlert: true,
            with: res.lowPassEnabled ? (hfCut > 0 ? "\(hfCut)% cut" : "Cut (<7.5 kHz)") : "Off in Settings",
            withGood: res.lowPassEnabled
        )
        signalRow(
            title: "Quiet pauses",
            without: res.rawZeroPercent < 5 ? "Live mic noise" : "\(Int(res.rawZeroPercent.rounded()))% silent",
            withoutAlert: res.rawZeroPercent < 5,
            with: !res.hardGateEnabled ? "Off in Settings" : (res.squelchZeroPercent >= 5 ? "\(Int(res.squelchZeroPercent.rounded()))% exact 0.0" : "Voice active"),
            withGood: res.hardGateEnabled
        )
    }

    @ViewBuilder private var cameraSignalsView: some View {
        if let res = result {
            let rawPulse = res.rawBPM.map { "~\(Int($0.rounded())) BPM (30-way)" } ?? "No clear pulse"
            let sqPulse = res.rawBPM == nil ? "n/a" : (res.pulseLeaks ? "Still readable" : "Not found")
            let rawFlicker: String = {
                guard let v = res.rawVideoENF else { return "n/a" }
                return v.detected ? String(format: "100/120 Hz (+%d dB)", Int(v.snrDB.rounded())) : "Filtered by camera"
            }()
            let sqFlicker = res.videoENFEnabled ? "Hidden" : "Off in Settings"
            let rawHum: String = {
                if let g = res.rawAudioENF.gridHz {
                    return String(format: "%.2f Hz hum (+%d dB)", g, Int(res.rawAudioENF.snrDB.rounded()))
                }
                return "Below room floor"
            }()
            let sqHum: String = {
                if !res.audioENFEnabled { return "Off in Settings" }
                return res.squelchAudioENF.detected ? "Still heard" : "Hidden"
            }()
            VStack(alignment: .leading, spacing: 5) {
                signalRow(
                    title: "Face pulse",
                    without: rawPulse,
                    withoutAlert: res.rawBPM != nil,
                    with: sqPulse,
                    withGood: res.rawBPM != nil && !res.pulseLeaks
                )
                signalRow(
                    title: "Light flicker (grid)",
                    without: rawFlicker,
                    withoutAlert: res.rawVideoENF?.detected == true,
                    with: sqFlicker,
                    withGood: res.videoENFEnabled
                )
                signalRow(
                    title: "Room hum (50/60 Hz)",
                    without: rawHum,
                    withoutAlert: res.rawAudioENF.detected,
                    with: sqHum,
                    withGood: res.audioENFEnabled && !res.squelchAudioENF.detected
                )
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(SquelchTheme.card))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(SquelchTheme.border, lineWidth: 1))
        } else if recording {
            let cam = SquelchCameraHost.shared
            let waiting = recorder.guidance != nil
            VStack(alignment: .leading, spacing: 5) {
                signalRow(
                    title: "Face pulse",
                    without: waiting ? "Waiting for face…" : "Measuring skin tone…",
                    withoutAlert: !waiting,
                    with: cam.pulseScrubEnabled ? "Removing + masking live" : "Off in Settings",
                    withGood: cam.pulseScrubEnabled
                )
                signalRow(
                    title: "Light flicker (grid)",
                    without: waiting ? "Waiting…" : "Sampling 100/120 Hz rows…",
                    withoutAlert: !waiting,
                    with: cam.lightFlickerScrubEnabled ? "Damping + phase-masking" : "Off in Settings",
                    withGood: cam.lightFlickerScrubEnabled
                )
                signalRow(
                    title: "Room hum (50/60 Hz)",
                    without: waiting ? "Waiting…" : "Sampling 50/60 Hz hum…",
                    withoutAlert: !waiting,
                    with: mic.enfScrub ? "Scrubbing + clock-warping" : "Off in Settings",
                    withGood: mic.enfScrub
                )
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(SquelchTheme.cardActive))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(SquelchTheme.borderActive, lineWidth: 1))
        }
    }

    private func signalRow(title: String, without: String, withoutAlert: Bool, with: String, withGood: Bool) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 150, alignment: .leading)
            Text(without)
                .font(.system(size: 11.5, weight: withoutAlert ? .semibold : .regular, design: .monospaced))
                .foregroundStyle(withoutAlert ? SquelchTheme.red : Color.white.opacity(0.45))
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(with)
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(withGood ? SquelchTheme.green : SquelchTheme.amber)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func monoPromptRow(label: String, labelColor: Color, ghost: String, showCursor: Bool) -> some View {
        HStack(spacing: 10) {
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(labelColor)
                .frame(width: 105, alignment: .leading)
            HStack(spacing: 0) {
                if showCursor {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(SquelchTheme.teal)
                        .frame(width: 2, height: 14)
                        .padding(.trailing, 2)
                }
                Text(ghost)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(showCursor ? 0.25 : 0.16))
            }
            Spacer(minLength: 0)
        }
    }

    private func monoTickerRow(label: String, labelColor: Color, chars: [String], colors: [Color], bold: Bool, showCursor: Bool) -> some View {
        HStack(spacing: 10) {
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(labelColor)
                .frame(width: 105, alignment: .leading)
            HStack(spacing: 0) {
                ForEach(Array(chars.enumerated()), id: \.offset) { i, ch in
                    Text(ch)
                        .font(.system(size: 13, weight: bold ? .semibold : .regular, design: .monospaced))
                        .foregroundStyle(colors[i])
                        .frame(width: 12.5)
                        .transition(.opacity.combined(with: .scale(scale: 0.85)))
                }
                if showCursor {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(SquelchTheme.teal)
                        .frame(width: 2, height: 14)
                        .padding(.leading, 2)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private func monoResultRow(label: String, labelColor: Color, text: String, reference: String?, accent: Color, badge: String?) -> some View {
        let chars = Array(text)
        let refChars = reference.map(Array.init)
        return HStack(spacing: 10) {
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(labelColor)
                .frame(width: 105, alignment: .leading)
            if let refChars {
                HStack(spacing: 0) {
                    ForEach(Array(chars.enumerated()), id: \.offset) { i, ch in
                        let hit = i < refChars.count && ch == refChars[i]
                        Text(String(ch))
                            .font(.system(size: 12.5, weight: hit ? .semibold : .regular, design: .monospaced))
                            .foregroundStyle(hit ? accent : Color.white.opacity(0.38))
                    }
                }
                .lineLimit(1)
            } else {
                Text(text)
                    .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(accent)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if let badge {
                Text(badge)
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(accent)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(accent.opacity(0.16)))
            }
        }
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
    /// Each side fills its own height: what counts is the rhythm, not the size.
    private var range: Double { max(0.0005, values.map(abs).max() ?? 0) }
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
    private var grid: [Double] = []
    private var peak: Float = 0
    private var samples = 0
    private var total = 0
    private var heardAnything = false

    /// One bar for every 30 ms of sound.
    mutating func add(sound buffer: [Float]) {
        total += buffer.count
        for s in buffer {
            if s != 0 { heardAnything = true }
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

    mutating func add(grid value: Double) {
        grid.append(value)
        if grid.count > Self.colourSlots { grid.removeFirst() }
    }

    func side(_ picture: CGImage?) -> CompareMoment.Side {
        let smooth = colour.count < 5 ? [] : (2..<colour.count - 2).map { i in colour[i - 2...i + 2].reduce(0, +) / 5 }
        // Against the average of the surrounding 1.5 s: otherwise the camera's own brightness changes hide the pulse.
        let curve = smooth.indices.map { i in
            let near = smooth[max(0, i - 22)...min(smooth.count - 1, i + 22)]
            return smooth[i] - near.reduce(0, +) / Double(near.count)
        }
        // High-frequency frame-to-frame scanline flicker difference (~10 Hz aliased 100/120 Hz grid band).
        let gridCurve: [Double] = grid.count < 3 ? [] : (1..<grid.count - 1).map { i in
            grid[i] - 0.5 * (grid[i - 1] + grid[i + 1])
        }
        return CompareMoment.Side(picture: picture, sound: sound, soundSeconds: Double(total) / 48_000, heardAnything: heardAnything, colour: curve, grid: gridCurve)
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
    @ObservationIgnored private var starting: Task<Void, Never>?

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
        starting?.cancel()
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

    /// AVPlayer throws when it is told to start at a set time before its clip is loaded, and that error leaves
    /// the whole window dead. So this waits for both clips.
    private func showBoth() {
        starting?.cancel()
        starting = Task { [weak self] in
            for _ in 0..<250 {
                guard let self, !Task.isCancelled, let a = self.without, let b = self.with else { return }
                if [a, b].allSatisfy({ $0.status == .readyToPlay && $0.currentItem?.status == .readyToPlay }) { return self.startBoth() }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
    }

    private func startBoth() {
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
