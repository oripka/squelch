import SquelchCore
import SwiftUI

/// Guided setup: one thing to do at a time, until microphone and, if wanted, camera are protected.
struct SquelchSetupView: View {
    enum Step: String { case install, turnOn, keys, choose, camera, cameraSwitch, done }

    /// Shows this step instead of the state of this Mac, for the pictures of the guide.
    var demo: Step?
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var cam = SquelchCameraHost.shared
    @State private var mic = SquelchMicHost.shared
    @AppStorage("squelch.setup.micChosen") private var micChosen = false
    @AppStorage("squelch.setup.cameraSkipped") private var cameraSkipped = false

    private var step: Step {
        if let demo { return demo }
        if !mic.driverInstalled { return .install }
        if !mic.enabled { return .turnOn }
        if mic.missingKeyAccess { return .keys }
        if !micChosen { return .choose }
        if cam.extensionInstalled || cameraSkipped { return .done }
        return cam.needsSwitch ? .cameraSwitch : .camera
    }

    var body: some View {
        VStack(spacing: 16) {
            switch step {
            case .install:
                page(1, "arrow.down.circle.fill", "Install the microphone", "Your Mac asks for your password. Sound stops for a few seconds.", mic.installing ? "Installing…" : "Install", busy: mic.installing, message: mic.setupMessage) { mic.installDriver() }
            case .turnOn:
                page(2, "power.circle.fill", "Turn on protection", "Silences your typing in calls.", "Turn on") { mic.enabled = true }
            case .keys:
                if mic.askedForKeyAccess {
                    page(3, "arrow.clockwise.circle.fill", "Switched it on?", "Squelch has to restart once to notice.", "Restart Squelch") { ApplicationsMover.restartForSetup() }
                    Button("Open Settings again") { mic.requestKeyAccess() }.buttonStyle(.plain).foregroundStyle(.secondary)
                } else {
                    page(3, "keyboard.fill", "Allow Input Monitoring", "Switch on Squelch in the list. It then knows when to silence a key.", "Open Settings") { mic.requestKeyAccess() }
                    Button("Already on? Restart Squelch") { ApplicationsMover.restartForSetup() }.buttonStyle(.plain).foregroundStyle(.secondary)
                }
            case .choose:
                page(4, "mic.circle.fill", "Choose “Squelch Mic”", "Pick it as the microphone in your call app.", "Done") { micChosen = true }
            case .camera:
                page(nil, "video.circle.fill", "Hide your pulse too?", "Adds a camera called “Squelch Camera”.", cam.installing ? "Setting up…" : "Add camera", busy: cam.installing, message: cam.setupMessage) {
                    cam.enabled = true
                    cam.installExtension()
                }
                Button("Not now") { cameraSkipped = true }.buttonStyle(.plain).foregroundStyle(.secondary)
            case .cameraSwitch:
                CameraSwitchGuide { cam.openExtensionSettings() }
            case .done:
                page(nil, "checkmark.circle.fill", "You are protected", cam.extensionInstalled ? "Choose “Squelch Mic” and “Squelch Camera” in your call app." : "Choose “Squelch Mic” in your call app.", "Try it") {
                    openWindow(id: "wizard")
                    dismissWindow(id: "setup")
                }
            }
        }
        .padding(28)
        .frame(width: 460)
        .frame(minHeight: 300)
        .background(SquelchTheme.bg)
        .preferredColorScheme(.dark)
        .onAppear {
            cam.refreshExtensionPresence()
            mic.refreshDriverPresence()
        }
        .onDisappear { if demo == nil { UserDefaults.standard.set(true, forKey: "squelch.setup.closed") } }
    }

    @ViewBuilder
    private func page(_ number: Int?, _ symbol: String, _ title: String, _ text: String, _ button: String, busy: Bool = false, message: String? = nil, action: @escaping () -> Void) -> some View {
        if let number {
            HStack(spacing: 7) {
                ForEach(1..<5) { Circle().fill($0 <= number ? SquelchTheme.teal : Color.white.opacity(0.18)).frame(width: 8, height: 8) }
            }
            .accessibilityElement()
            .accessibilityLabel("Step \(number) of 4")
        }
        Image(systemName: symbol).font(.system(size: 52)).foregroundStyle(SquelchTheme.teal)
        Text(title).font(.system(size: 21, weight: .semibold))
        Text(text).font(.system(size: 14)).foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
        Button(button, action: action)
            .buttonStyle(SquelchMainButtonStyle())
            .disabled(busy)
            .keyboardShortcut(.defaultAction)
        if demo == nil { SetupMessage(text: message) }
    }
}

/// The switch for the camera is hard to find in System Settings: a picture of the two places to click.
struct CameraSwitchGuide: View {
    let open: () -> Void

    var body: some View {
        Text("One switch left").font(.system(size: 21, weight: .semibold))
        step("1", "Click ⓘ next to Squelch", icon: "video.fill", title: "Squelch", detail: "Media Extension") {
            Image(systemName: "info.circle").font(.system(size: 17)).foregroundStyle(.white)
                .padding(4).overlay(Circle().stroke(SquelchTheme.teal, lineWidth: 2.5))
        }
        step("2", "Switch it on and enter your password", icon: "camera.fill", title: "Media Extension", detail: "For media applications") {
            Capsule().fill(Color.blue).frame(width: 36, height: 20)
                .overlay(alignment: .trailing) { Capsule().fill(.white).frame(width: 20, height: 16).padding(2) }
                .padding(4).overlay(Capsule().stroke(SquelchTheme.teal, lineWidth: 2.5))
        }
        Button("Open Settings", action: open).buttonStyle(SquelchMainButtonStyle())
        Text("Scroll down to “Extensions”.").font(.system(size: 13)).foregroundStyle(.secondary)
    }

    private func step(_ number: String, _ text: String, icon: String, title: String, detail: String, @ViewBuilder control: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(number). \(text)").font(.system(size: 14, weight: .medium))
            HStack(spacing: 10) {
                Image(systemName: icon).font(.system(size: 12)).foregroundStyle(SquelchTheme.teal)
                    .frame(width: 30, height: 30).background(RoundedRectangle(cornerRadius: 7).fill(.black))
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 13))
                    Text(detail).font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer()
                control()
            }
            .padding(11)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color(white: 0.17)))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
