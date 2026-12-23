import SquelchCore
import SwiftUI

/// For the curious: teaches the simulated attacker how this keyboard sounds. Hidden behind ⌥ in the menu.
struct SquelchCalibrationView: View {
    @State private var calibrator = SquelchKeystrokeCalibrator.shared

    private var hairline: some View { Divider().opacity(0.28) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            modelModeHUDRow
            calibrateTabBody
            liveAttacker
        }
        .padding(20)
        .frame(width: 540)
        .background(SquelchTheme.bg)
        .preferredColorScheme(.dark)
        .onDisappear { calibrator.stop() }
    }

    @ViewBuilder
    private var calibrateTabBody: some View {
        let r = calibrator.readiness
        VStack(alignment: .leading, spacing: 12) {
            Text("Learns your keyboard while you type in this window. It never listens to what you type in other apps. Noisy clicks (speech or background noise in the 50 ms before a tap) are skipped automatically. Target: \(KeystrokeClassifier.targetSamplesPerKey)+ clean taps per key.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                Button {
                    if calibrator.isRunning {
                        calibrator.stop()
                    } else {
                        calibrator.start()
                    }
                } label: {
                    Label(
                        calibrator.isRunning ? "Stop calibration" : "Start calibration",
                        systemImage: calibrator.isRunning ? "stop.fill" : "ear.and.waveform"
                    )
                }
                .buttonStyle(.borderedProminent)
                .tint(calibrator.isRunning ? SquelchTheme.rose : SquelchTheme.teal)
                .controlSize(.small)

                Spacer()

                if r.totalSamples > 0 {
                    Button("Reset model") { calibrator.resetModel() }
                        .buttonStyle(SquelchQuietButtonStyle())
                }
            }

            if SquelchKeystrokeCalibrator.developerMode {
                practiceRow
            }
            hairline

            if calibrator.isRunning || !calibrator.lastEventNote.isEmpty || !calibrator.status.isEmpty {
                HStack(spacing: 10) {
                    if calibrator.isRunning {
                        Circle().fill(SquelchTheme.teal).frame(width: 7, height: 7)
                    }
                    Text(calibrator.lastEventNote.isEmpty ? calibrator.status : calibrator.lastEventNote)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    if calibrator.sessionCaptured > 0 || calibrator.sessionSkippedNoisy > 0 {
                        Text("Clean: \(calibrator.sessionCaptured) · Skipped noisy: \(calibrator.sessionSkippedNoisy)")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            calibrationKeyboardGrid

            Text("Stored on this Mac only: how each key sounds, how often you pressed it, and counts of letter sequences (up to 3 letters) typed in this window, and how often the attacker guessed right. Your text and the sound recording are not kept. Reset model deletes the sound profiles and letter counts of the long-term model..")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
        }
    }

    /// Developer mode only: saves sound and typed keys to the Desktop.
    private var practiceRow: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Practice recording")
                    .font(.system(size: 12, weight: .semibold))
                Text(calibrator.practiceActive
                     ? "Recording \(calibrator.practiceSeconds / 60):\(String(format: "%02d", calibrator.practiceSeconds % 60)) · \(calibrator.practiceKeyCount) keys. Type normal sentences, nothing secret."
                     : (calibrator.practiceSavedTo.isEmpty
                        ? "For tuning the attacker: saves the sound and every key you type to a folder on your Desktop until you stop. Type normal sentences for 3 to 5 minutes, nothing secret."
                        : calibrator.practiceSavedTo))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button(calibrator.practiceActive ? "Stop and save" : "Record practice") {
                if calibrator.practiceActive { calibrator.stopPractice() } else { calibrator.startPractice() }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .tint(calibrator.practiceActive ? SquelchTheme.red : nil)
        }
    }
    private var calibrationKeyboardGrid: some View {
        let rows: [[String]] = [
            ["1", "2", "3", "4", "5", "6", "7", "8", "9", "0"],
            ["q", "w", "e", "r", "t", "y", "u", "i", "o", "p"],
            ["a", "s", "d", "f", "g", "h", "j", "k", "l"],
            ["z", "x", "c", "v", "b", "n", "m"],
        ]
        let counts = calibrator.sampleCounts
        let target = KeystrokeClassifier.targetSamplesPerKey

        return VStack(spacing: 5) {
            ForEach(rows, id: \.self) { row in
                HStack(spacing: 5) {
                    ForEach(row, id: \.self) { key in
                        let c = counts[key] ?? 0
                        let frac = min(1.0, Double(c) / Double(target))
                        let done = c >= target
                        VStack(spacing: 1) {
                            Text(key.uppercased())
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(done ? SquelchTheme.teal : Color.white.opacity(c > 0 ? 0.9 : 0.45))
                            Text("\(c)")
                                .font(.system(size: 8.5, design: .monospaced))
                                .foregroundStyle(done ? SquelchTheme.green : .secondary)
                        }
                        .frame(width: 42, height: 34)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(done ? SquelchTheme.teal.opacity(0.18) : (c > 0 ? SquelchTheme.amber.opacity(0.08 + 0.14 * frac) : Color.white.opacity(0.04)))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .stroke(done ? SquelchTheme.teal.opacity(0.45) : SquelchTheme.border, lineWidth: 1)
                        )
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
    }

    private var modelModeHUDRow: some View {
        HStack(spacing: 10) {
            Image(systemName: calibrator.useFreshModel ? "sparkles" : "brain.head.profile")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(calibrator.useFreshModel ? SquelchTheme.amber : SquelchTheme.teal)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text("Attacker model").font(.system(size: 12.5))
                Text(calibrator.useFreshModel
                     ? "Fresh session from 0% (saved model untouched)"
                     : "Long-term saved model (\(calibrator.readiness.totalSamples) taps)")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            HStack(spacing: 2) {
                hudModeButton(title: "Long-term", symbol: "brain", active: !calibrator.useFreshModel, tint: SquelchTheme.teal) {
                    if calibrator.useFreshModel { calibrator.setUseFreshModel(false) }
                }
                hudModeButton(title: "Fresh", symbol: "sparkles", active: calibrator.useFreshModel, tint: SquelchTheme.amber) {
                    calibrator.setUseFreshModel(true)
                }
            }
            .padding(2)
            .background(Capsule().fill(Color.white.opacity(0.06)))
            .overlay(Capsule().stroke(SquelchTheme.border, lineWidth: 1))
        }
        .padding(.vertical, 8)
    }

    private func hudModeButton(title: String, symbol: String, active: Bool, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol).font(.system(size: 9.5, weight: .semibold))
                Text(title).font(.system(size: 10.5, weight: .semibold))
            }
            .foregroundStyle(active ? .black : Color.white.opacity(0.65))
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Capsule().fill(active ? tint : Color.clear))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    /// Works on a keyboard it has never heard: each key is guessed from its sound first, then learned.
    private var liveAttacker: some View {
        let trail = calibrator.liveTrail
        let acc = calibrator.liveRecentAccuracy
        return VStack(alignment: .leading, spacing: 6) {
            hairline
            HStack {
                Text("What software hears in your typing")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if let acc {
                    Text("\(acc.right) of the last \(acc.of) keys right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(acc.right * 2 >= acc.of ? SquelchTheme.red : SquelchTheme.amber)
                }
            }
            if !calibrator.isRunning {
                Text(calibrator.status.isEmpty ? "Not listening." : calibrator.status)
                    .font(.system(size: 11.5)).foregroundStyle(.secondary)
            } else if trail.isEmpty {
                Text("Type something here: a small program on this Mac guesses the keys from their sound.")
                    .font(.system(size: 11.5)).foregroundStyle(.secondary)
            } else {
                liveRow("You typed", trail.map { _ in SquelchTheme.teal.opacity(0) }, trail.map { $0.typed == " " ? "␣" : $0.typed }, plain: true)
                liveRow("It guessed", trail.map { $0.guessed == nil ? Color.white.opacity(0.3) : ($0.guessed == $0.typed ? SquelchTheme.red : Color.white.opacity(0.32)) },
                        trail.map { $0.guessed.map { $0 == " " ? "␣" : $0 } ?? "·" }, plain: false)
                liveTrend
            }
        }
        .onAppear { if !calibrator.isRunning { calibrator.start() } }
    }

    /// The hit rate over time: a line that should climb, with where it started and where it is now.
    @ViewBuilder private var liveTrend: some View {
        let curve = calibrator.liveAccuracyCurve
        if curve.count >= 2, let first = curve.first, let last = curve.last {
            HStack(spacing: 10) {
                GeometryReader { geo in
                    Path { p in
                        for (i, v) in curve.enumerated() {
                            let x = geo.size.width * CGFloat(i) / CGFloat(curve.count - 1)
                            let y = geo.size.height * (1 - CGFloat(v))
                            if i == 0 { p.move(to: CGPoint(x: x, y: y)) } else { p.addLine(to: CGPoint(x: x, y: y)) }
                        }
                    }
                    .stroke(SquelchTheme.red, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                }
                .frame(height: 30)
                .background(alignment: .bottom) { Rectangle().fill(Color.white.opacity(0.12)).frame(height: 1) }
                VStack(alignment: .trailing, spacing: 1) {
                    Text("\(Int((last * 100).rounded()))% now")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(SquelchTheme.red)
                    Text("started at \(Int((first * 100).rounded()))% · \(calibrator.liveGuessed) keys · \(calibrator.languageUse)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                .fixedSize()
            }
        }
    }

    private func liveRow(_ label: String, _ colors: [Color], _ chars: [String], plain: Bool) -> some View {
        HStack(spacing: 8) {
            Text(label).font(.system(size: 11)).foregroundStyle(.secondary).frame(width: 70, alignment: .leading)
            HStack(spacing: 0) {
                ForEach(Array(chars.enumerated()), id: \.offset) { i, ch in
                    Text(ch)
                        .font(.system(size: 12.5, weight: plain ? .regular : .semibold, design: .monospaced))
                        .foregroundStyle(plain ? Color.white.opacity(0.9) : colors[i])
                        .frame(width: 11)
                }
            }
        }
    }

}
