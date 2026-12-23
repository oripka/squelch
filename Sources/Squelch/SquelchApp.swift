import AppKit
import SquelchCore
import SwiftUI

private enum SquelchTheme {
    static let bg = Color(red: 0.045, green: 0.058, blue: 0.082)
    static let card = Color.white.opacity(0.055)
    static let cardActive = Color(red: 0.176, green: 0.831, blue: 0.749).opacity(0.09)
    static let border = Color.white.opacity(0.11)
    static let borderActive = Color(red: 0.176, green: 0.831, blue: 0.749).opacity(0.45)
    static let teal = Color(red: 0.176, green: 0.831, blue: 0.749)
    static let rose = Color(red: 0.957, green: 0.247, blue: 0.498)
    static let amber = Color(red: 0.980, green: 0.700, blue: 0.220)
    static let green = Color(red: 0.204, green: 0.780, blue: 0.349)
    static let red = Color(red: 1.0, green: 0.271, blue: 0.227)
}

/// Menu bar icon: a camera and a microphone, each green when Squelch protects it and red when it does not.
enum SquelchStatusIcon {
    static func menuBarImage(camProtected: Bool, micProtected: Bool) -> NSImage {
        func glyph(_ name: String, _ ok: Bool) -> NSImage? {
            let cfg = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .semibold)
                .applying(NSImage.SymbolConfiguration(paletteColors: [ok ? .systemGreen : .systemRed]))
            return NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
        }
        let parts = [glyph("video.fill", camProtected), glyph("mic.fill", micProtected)].compactMap { $0 }
        let gap: CGFloat = 3
        let width = parts.reduce(0) { $0 + $1.size.width } + gap * CGFloat(max(0, parts.count - 1))
        let height: CGFloat = 18
        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { _ in
            var x: CGFloat = 0
            for p in parts {
                p.draw(in: NSRect(x: x, y: (height - p.size.height) / 2, width: p.size.width, height: p.size.height))
                x += p.size.width + gap
            }
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = "Squelch: camera \(camProtected ? "protected" : "not protected"), microphone \(micProtected ? "protected" : "not protected")"
        return image
    }
}

@main
struct SquelchApp: App {
    @State private var cam = SquelchCameraHost.shared
    @State private var mic = SquelchMicHost.shared
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        MenuBarExtra {
            SquelchMenuPopover()
        } label: {
            // Camera and mic glyphs: green when that device is protected, red when it is not.
            Image(nsImage: SquelchStatusIcon.menuBarImage(
                camProtected: cam.enabled && cam.extensionInstalled,
                micProtected: mic.fullyProtected
            ))
            // `open -a Squelch --args --test-window` opens the Test window directly (UI checks).
            // It also opens at launch while setup is incomplete: a menu-bar icon alone is easy to miss.
            .onAppear {
                let args = CommandLine.arguments
                // After this pass, because the question blocks until it is answered.
                if !args.contains("--snapshot") { DispatchQueue.main.async { _ = ApplicationsMover.offer() } }
                SquelchKeystrokeCalibrator.shared.enableAutoLearning()
                if args.contains("--test-window") || !mic.fullyProtected { openWindow(id: "wizard") }
                // `--measure-key-delay`: count how late key events arrive (counts only, no keys).
                if args.contains("--measure-key-delay") {
                    mic.startDelayMeasurement(savingTo: KeystrokeClassifier.defaultModelURL.deletingLastPathComponent().appendingPathComponent("key-delay.json"))
                }
                // `--snapshot <file.png>` renders the Test window layout to a PNG (UI checks without screen capture).
                if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                        let renderer = ImageRenderer(content: SquelchWizardView().environment(\.colorScheme, .dark))
                        renderer.scale = 2
                        if let tiff = renderer.nsImage?.tiffRepresentation,
                           let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                            try? png.write(to: URL(fileURLWithPath: args[i + 1]))
                        }
                    }
                }
            }
        }
        .menuBarExtraStyle(.window)

        Window("Squelch Settings", id: "settings") {
            SquelchSettingsView()
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        Window("Squelch Test", id: "wizard") {
            SquelchWizardView()
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
    }
}

// MARK: - Minimal HUD-Style Menu Bar Popover

private struct SquelchMenuPopover: View {
    @Environment(\.openWindow) private var openWindow
    @State private var cam = SquelchCameraHost.shared
    @State private var mic = SquelchMicHost.shared
    @State private var duckFlash = false

    private var camOn: Bool { cam.enabled && cam.isStreaming }
    private var micOn: Bool { mic.fullyProtected && mic.running }
    private var anyActive: Bool { camOn || micOn }
    private var headline: String {
        if mic.missingKeyAccess { return "Keystrokes not protected" }
        switch (camOn, micOn) {
        case (true, true): return "Camera and mic protected"
        case (true, false): return "Camera protected, mic not"
        case (false, true): return "Mic protected"
        default: return "Not protecting anything"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            // Header
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(anyActive ? SquelchTheme.teal.opacity(0.20) : Color.white.opacity(0.08))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .stroke(anyActive ? SquelchTheme.teal.opacity(0.50) : SquelchTheme.border, lineWidth: 1)
                        )
                        .frame(width: 30, height: 30)
                    HStack(spacing: 2) {
                        Image(systemName: "video.fill")
                            .foregroundStyle(cam.enabled && cam.extensionInstalled ? SquelchTheme.green : SquelchTheme.red)
                        Image(systemName: "mic.fill")
                            .foregroundStyle(mic.fullyProtected ? SquelchTheme.green : SquelchTheme.red)
                    }
                    .font(.system(size: 10, weight: .semibold))
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text("Squelch")
                        .font(.system(size: 13.5, weight: .semibold))
                    Text(headline)
                        .font(.system(size: 10.5))
                        .foregroundStyle(anyActive ? SquelchTheme.teal : .secondary)
                }
                Spacer()
                statusPill(
                    label: anyActive ? "LIVE" : "IDLE",
                    color: anyActive ? SquelchTheme.teal : Color.white.opacity(0.45)
                )
            }

            // Two clean flat rows (no nested cards inside popover)
            VStack(spacing: 0) {
                shieldRow(
                    symbol: "video.fill",
                    title: "Squelch Camera",
                    subtitle: camStatusLine,
                    active: cam.enabled && cam.isStreaming,
                    alert: false,
                    needsSetup: !cam.extensionInstalled,
                    setupTitle: cam.installing ? "Activating…" : "Set up",
                    setupBusy: cam.installing || !cam.hasEmbeddedExtension,
                    onSetup: {
                        cam.enabled = true
                        cam.installExtension()
                    },
                    isOn: Binding(
                        get: { cam.enabled },
                        set: { next in
                            cam.enabled = next
                            if next, !cam.extensionInstalled, cam.hasEmbeddedExtension, cam.isInApplications {
                                cam.installExtension()
                            }
                        }
                    )
                )
                SetupMessage(text: cam.setupMessage)

                Divider().opacity(0.28).padding(.vertical, 4)

                shieldRow(
                    symbol: "mic.fill",
                    title: "Squelch Mic",
                    subtitle: micStatusLine,
                    active: mic.enabled && mic.running,
                    alert: duckFlash,
                    badgeText: duckFlash ? "DUCK" : nil,
                    needsSetup: !mic.driverInstalled,
                    setupTitle: mic.installing ? "Installing…" : "Set up",
                    setupBusy: mic.installing,
                    onSetup: {
                        mic.enabled = true
                        mic.installDriver()
                    },
                    isOn: Binding(
                        get: { mic.enabled },
                        set: { next in
                            mic.enabled = next
                            if next, !mic.driverInstalled, mic.hasEmbeddedDriver {
                                mic.installDriver()
                            }
                        }
                    )
                )
                SetupMessage(text: mic.setupMessage)
            }

            Divider().opacity(0.35)

            // Footer: Setup & Test… + Settings… + Quit
            HStack(spacing: 12) {
                Button {
                    NSApp.activate(ignoringOtherApps: true)
                    // The dropdown is the key window while its button is clicked: close it, then open.
                    NSApp.keyWindow?.close()
                    openWindow(id: "wizard")
                    NSApp.activate(ignoringOtherApps: true)
                } label: {
                    Label("Test", systemImage: "waveform.path.ecg")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(SquelchTheme.teal)

                Button {
                    NSApp.activate(ignoringOtherApps: true)
                    // The dropdown is the key window while its button is clicked: close it, then open.
                    NSApp.keyWindow?.close()
                    openWindow(id: "settings")
                    NSApp.activate(ignoringOtherApps: true)
                } label: {
                    Label("Settings", systemImage: "gearshape")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.primary)

                Spacer()

                Button("Quit") {
                    mic.stop()
                    NSApp.terminate(nil)
                }
                .buttonStyle(.plain)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
            }
        }
        .padding(13)
        .frame(width: 296)
        .background(SquelchTheme.bg)
        .preferredColorScheme(.dark)
        .onAppear {
            cam.refreshExtensionPresence()
            mic.refreshDriverPresence()
        }
        .onChange(of: mic.lastKeystrokeDuckAt) { _, _ in
            withAnimation(.easeOut(duration: 0.08)) { duckFlash = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
                withAnimation(.easeOut(duration: 0.18)) { duckFlash = false }
            }
        }
    }

    private var camStatusLine: String {
        if cam.cameraAccessDenied { return "Allow camera access in Settings" }
        if !cam.extensionInstalled { return "Anti-rPPG · needs setup" }
        if !cam.enabled {
            if !cam.passthroughWhenOff { return "Off · camera dark" }
            return cam.isStreaming ? "Passthrough · not protected" : "Passthrough · 0% CPU"
        }
        return cam.isStreaming ? "Scrubbing optical pulse" : "Ready · pick in Zoom"
    }

    private var micStatusLine: String {
        if !mic.driverInstalled { return "Anti-keystroke · needs setup" }
        if !mic.enabled { return mic.passthroughWhenOff ? "Passthrough · not protected" : "Off · mic silent" }
        if mic.mutedForPassword { return "Muted · password field active" }
        if mic.missingKeyAccess { return "Keys not silenced · allow in Settings" }
        return mic.running ? "Active · pick in Zoom" : "Driver ready"
    }

    private func shieldRow(
        symbol: String,
        title: String,
        subtitle: String,
        active: Bool,
        alert: Bool,
        badgeText: String? = nil,
        needsSetup: Bool,
        setupTitle: String,
        setupBusy: Bool,
        onSetup: @escaping () -> Void,
        isOn: Binding<Bool>
    ) -> some View {
        let tint: Color = alert ? SquelchTheme.rose : (active ? SquelchTheme.teal : Color.white.opacity(0.65))
        return HStack(spacing: 9) {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(tint.opacity(active || alert ? 0.18 : 0.08))
                    .frame(width: 26, height: 26)
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(tint)
            }

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(title)
                        .font(.system(size: 12.5, weight: .semibold))
                    if let badgeText {
                        statusPill(label: badgeText, color: SquelchTheme.rose)
                    }
                }
                Text(subtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(active ? SquelchTheme.teal : .secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            if needsSetup {
                Button(setupTitle, action: onSetup)
                    .buttonStyle(.borderedProminent)
                    .tint(SquelchTheme.teal)
                    .controlSize(.small)
                    .disabled(setupBusy)
            } else {
                Toggle("", isOn: isOn)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .tint(SquelchTheme.teal)
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 5)
    }

    private func statusPill(label: String, color: Color) -> some View {
        Text(label)
            .font(.system(size: 9, weight: .bold, design: .monospaced))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.16)))
    }
}

/// What the last attempt to set up the camera or the microphone driver said.
private struct SetupMessage: View {
    let text: String?
    var body: some View {
        if let text {
            Text(text)
                .font(.system(size: 11))
                .foregroundStyle(SquelchTheme.amber)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 4)
        }
    }
}

private extension SquelchMicHost {
    /// Why the driver is not installed; the plain request to install it is on the button already.
    var setupMessage: String? { driverInstalled || status.isEmpty || status.hasPrefix("Install ") ? nil : status }
}

// MARK: - Settings Dialog

private struct SquelchSettingsView: View {
    @State private var cam = SquelchCameraHost.shared
    @State private var mic = SquelchMicHost.shared
    @State private var cameras: [(id: String, name: String)] = []
    @State private var mics: [(uid: String, name: String)] = []

    var body: some View {
        Form {
            Section {
                Toggle("Protect camera", isOn: $cam.enabled)
                Toggle("Pass the camera through when protection is off", isOn: $cam.passthroughWhenOff)
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Camera Extension")
                        HStack(spacing: 5) {
                            Circle()
                                .fill(cam.extensionInstalled ? Color.green : Color.orange)
                                .frame(width: 7, height: 7)
                            Text(cam.extensionInstalled
                                 ? (cam.isStreaming ? "Streaming" : "Installed · 0% CPU until opened in Zoom")
                                 : (cam.hasEmbeddedExtension ? "Not activated" : "Not bundled in this build"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if !cam.extensionInstalled {
                        Button(cam.installing ? "Activating…" : "Activate…") { cam.installExtension() }
                            .disabled(cam.installing || !cam.hasEmbeddedExtension)
                    } else if cam.isInApplications && cam.hasEmbeddedExtension {
                        Button("Deactivate") { cam.uninstallExtension() }
                            .controlSize(.small)
                    }
                }
                SetupMessage(text: cam.setupMessage)
                Picker("Source webcam", selection: $cam.cameraDeviceID) {
                    Text("Automatic (\(cam.resolvedCameraName ?? "none found"))").tag("")
                    ForEach(cameras, id: \.id) { Text($0.name).tag($0.id) }
                }
                Picker("Resolution", selection: $cam.resolution) {
                    ForEach(SquelchCameraHost.Resolution.allCases) { Text($0.title).tag($0) }
                }
                Toggle("Hide optical pulse (anti-rPPG)", isOn: $cam.pulseScrubEnabled)
                if cam.pulseScrubEnabled {
                    Picker("Pulse protection", selection: $cam.pulseScrubMode) {
                        ForEach(PulseScrubber.Mode.allCases) { Text($0.title).tag($0) }
                    }
                }
            } header: {
                Text("Camera Shield")
            } footer: {
                Text("Select \"Squelch Camera\" in Zoom, Teams, or Photo Booth. Applies an imperceptible skin-only chrominance mask (<1% shift).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Section {
                Toggle("Protect microphone", isOn: $mic.enabled)
                Toggle("Pass the microphone through when protection is off", isOn: $mic.passthroughWhenOff)
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Audio Driver")
                        HStack(spacing: 5) {
                            Circle()
                                .fill(mic.driverInstalled ? Color.green : Color.orange)
                                .frame(width: 7, height: 7)
                            Text(mic.driverInstalled
                                 ? (mic.running ? "Active · pick \"Squelch Mic\" in Zoom" : "Installed")
                                 : "Not installed")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if !mic.driverInstalled {
                        Button(mic.installing ? "Installing…" : "Install Driver…") { mic.installDriver() }
                            .disabled(mic.installing)
                    } else {
                        Button("Uninstall") { mic.uninstallDriver() }
                            .controlSize(.small)
                            .disabled(mic.installing)
                    }
                }
                SetupMessage(text: mic.setupMessage)
                Picker("Source microphone", selection: $mic.inputDeviceUID) {
                    Text("Automatic (\(mic.resolvedInput?.name ?? "none found"))").tag("")
                    ForEach(mics, id: \.uid) { Text($0.name).tag($0.uid) }
                }
                Toggle("Duck keystrokes, mute during password entry", isOn: $mic.keystrokeDucking)
                if mic.missingKeyAccess {
                    HStack {
                        Text("Keystrokes are not silenced: macOS has not allowed Squelch to see key presses.")
                            .font(.caption)
                            .foregroundStyle(.red)
                        Spacer()
                        Button("Allow…") { mic.requestKeyAccess() }
                            .controlSize(.small)
                    }
                } else if mic.mutedForPassword {
                    Text("Muted now: a password field or an app's secure keyboard entry is active.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Toggle("Low-pass at 7.5 kHz (blocks 48 kHz pen/key harmonics)", isOn: $mic.lowPass8kHz)
                Toggle("Hard noise gate (exact 0.0 digital silence when quiet)", isOn: $mic.hardNoiseGate)
            } header: {
                Text("Microphone Shield")
            } footer: {
                Text("Select \"Squelch Mic\" in Zoom or Teams. Automatically uses your non-Bluetooth physical microphone so speaker/headphone output stays unaffected.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Section {
                HStack {
                    Text("Squelch · Ripka Technologies")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Link("ripka.tech/squelch", destination: URL(string: "https://ripka.tech/squelch")!)
                        .font(.caption)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520, height: 540)
        .onAppear {
            cameras = cam.availableCameras()
            mics = mic.availableInputDevices()
            cam.refreshExtensionPresence()
            mic.refreshDriverPresence()
        }
    }
}

// MARK: - Setup & Side-by-Side Compare Wizard

/// Quiet capsule button for secondary actions in the dark HUD windows.
private struct SquelchQuietButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(Color.white.opacity(0.9))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Capsule().fill(Color.white.opacity(configuration.isPressed ? 0.16 : 0.08)))
            .contentShape(Capsule())
    }
}

private struct SquelchWizardView: View {
    private enum Tab: String, CaseIterable {
        case test = "Test"
        case calibrate = "Calibrate"
    }

    @State private var cam = SquelchCameraHost.shared
    @State private var mic = SquelchMicHost.shared
    @State private var recorder = SquelchCompareRecorder.shared
    @State private var calibrator = SquelchKeystrokeCalibrator.shared
    @State private var selectedTab: Tab = .test
    @State private var hoverRecord = false
    @AppStorage("squelch.setup.micChosen") private var micChosen = false

    private var hairline: some View { Divider().opacity(0.28) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Title, with the two virtual devices as status dots on the right
            HStack(alignment: .center, spacing: 14) {
                Text(selectedTab == .test ? "Side-by-side test" : "Keyboard calibration")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                deviceDot("Camera", ready: cam.extensionInstalled, protected: cam.enabled, busy: cam.installing) {
                    cam.enabled = true
                    cam.installExtension()
                }
                deviceDot("Mic", ready: mic.driverInstalled, protected: mic.fullyProtected, busy: mic.installing) {
                    mic.enabled = true
                    mic.installDriver()
                }
            }

            // Tab switcher + live keyboard model readiness indicator
            HStack(spacing: 10) {
                Picker("", selection: $selectedTab) {
                    ForEach(Tab.allCases, id: \.self) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 170)

                Spacer()

                readinessPill
            }

            SetupMessage(text: cam.setupMessage)
            micSetup
            SetupMessage(text: mic.setupMessage)

            if selectedTab == .test {
                testTabBody
            } else {
                calibrateTabBody
            }
        }
        .padding(20)
        .frame(width: 540)
        .background(SquelchTheme.bg)
        .preferredColorScheme(.dark)
        .onAppear {
            cam.refreshExtensionPresence()
            mic.refreshDriverPresence()
        }
    }

    /// The next thing missing before Squelch Mic protects anything; gone once it all works.
    @ViewBuilder
    private var micSetup: some View {
        if !mic.driverInstalled {
            setupStep(1, "Install the microphone driver. macOS asks for your password, and sound on this Mac stops for a few seconds, so not during a call.",
                      button: mic.installing ? "Installing…" : "Install") { mic.installDriver() }
                .disabled(mic.installing)
        } else if !mic.enabled {
            setupStep(2, "Microphone protection is off. Nothing is silenced.", button: "Turn on") { mic.enabled = true }
        } else if mic.missingKeyAccess {
            setupStep(3, "Switch Squelch on under Input Monitoring. Without it, no keystroke can be silenced. If Squelch is not listed, add it with +.",
                      button: "Open") { mic.requestKeyAccess() }
        } else if !micChosen {
            setupStep(4, "Choose \"Squelch Mic\" as the microphone in Zoom, Teams or Meet. Any other microphone there is unprotected.",
                      button: "Done") { micChosen = true }
        }
    }

    private func setupStep(_ number: Int, _ text: String, button: String, action: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Circle().fill(SquelchTheme.red).frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 2) {
                Text("Setup, step \(number) of 4").font(.system(size: 12, weight: .semibold))
                Text(text)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button(button, action: action).buttonStyle(SquelchQuietButtonStyle())
        }
    }

    private var readinessPill: some View {
        let r = calibrator.readiness
        let dotColor: Color = r.isFullyReady ? SquelchTheme.green : (r.isUsable ? SquelchTheme.amber : Color.white.opacity(0.35))
        return Button {
            selectedTab = .calibrate
        } label: {
            HStack(spacing: 6) {
                Circle().fill(dotColor).frame(width: 7, height: 7)
                Text(r.summaryText)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(r.isFullyReady ? SquelchTheme.teal : .secondary)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Capsule().fill(Color.white.opacity(0.06)))
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var testTabBody: some View {
        // Sources: flat rows, the same choice Squelch Camera and Squelch Mic use live
        VStack(spacing: 0) {
            sourceRow(symbol: "video.fill", title: "Camera", current: cam.resolvedCameraName ?? "No camera found") {
                Picker("Camera", selection: $cam.cameraDeviceID) {
                    Text("Automatic").tag("")
                    ForEach(cam.availableCameras(), id: \.id) { Text($0.name).tag($0.id) }
                }
            }
            hairline
            sourceRow(symbol: "mic.fill", title: "Microphone", current: mic.resolvedInput?.name ?? "No microphone found") {
                Picker("Microphone", selection: $mic.inputDeviceUID) {
                    Text("Automatic").tag("")
                    ForEach(mic.availableInputDevices(), id: \.uid) { Text($0.name).tag($0.uid) }
                }
            }
            hairline
            modelModeHUDRow
        }
        .disabled(recorder.isRecording)

        if micMuted {
            HStack(spacing: 8) {
                Circle().fill(SquelchTheme.red).frame(width: 7, height: 7)
                Text("\(mic.resolvedInput?.name ?? "The microphone") is muted in macOS and records only silence.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Unmute") { mic.unmuteResolvedInput() }
                    .buttonStyle(SquelchQuietButtonStyle())
            }
        }

        liveAttacker

        recordControl

        if !recorder.status.isEmpty {
            Text(recorder.status)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
        }

        if let res = recorder.lastResult {
            hairline
            results(res)
        }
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

            Text("Stored on this Mac only: how each key sounds, how often you pressed it, and counts of letter sequences (up to 3 letters) typed in this window, and how often the attacker guessed right. Your text and the sound recording are not kept. Reset model deletes the sound profiles and letter counts of the long-term model. Test recordings are separate: they save video and sound to your Desktop.")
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

    private var micMuted: Bool { _ = mic.muteRefresh; return mic.resolvedInputMuted }

    /// 1 Record, 2 Protect, 3 Compare: where the test is right now.
    private var currentStep: Int {
        if recorder.analyzing { return 2 }
        if recorder.isRecording { return 1 }
        return recorder.lastResult != nil ? 3 : 1
    }

    private var stepStrip: some View {
        HStack(spacing: 8) {
            stepLabel(1, "Record", "camera and mic")
            stepArrow
            stepLabel(2, "Protect", "Squelch on a copy")
            stepArrow
            stepLabel(3, "Compare", "side by side")
        }
    }

    private var stepArrow: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(Color.white.opacity(0.25))
    }

    private func stepLabel(_ n: Int, _ title: String, _ detail: String) -> some View {
        let active = currentStep == n
        let done = currentStep > n
        return HStack(spacing: 7) {
            ZStack {
                Circle()
                    .fill(active ? SquelchTheme.teal : (done ? SquelchTheme.green.opacity(0.85) : Color.white.opacity(0.10)))
                    .frame(width: 18, height: 18)
                if done {
                    Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.black)
                } else {
                    Text("\(n)").font(.system(size: 10.5, weight: .bold)).foregroundStyle(active ? .black : Color.white.opacity(0.6))
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(.system(size: 12, weight: .semibold))
                Text(detail).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
            }
            .opacity(active || done ? 1 : 0.55)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Record control: one wide capsule that fills up while recording

    private var recordControl: some View {
        let recording = recorder.isRecording
        return ZStack {
            Capsule()
                .fill(Color.white.opacity(hoverRecord && !recording ? 0.11 : 0.07))
            Capsule()
                .stroke(recording ? SquelchTheme.rose.opacity(0.55) : Color.white.opacity(0.14), lineWidth: 1)

            HStack(spacing: 9) {
                Circle()
                    .fill(SquelchTheme.red)
                    .frame(width: 10, height: 10)
                    .opacity(recording ? 0.55 : 1)
                Text(recorder.analyzing ? "Applying Squelch" : (recording ? "Recording" : (recorder.lastResult == nil ? "Start test" : "Start again")))
                    .font(.system(size: 13, weight: .semibold))
                if recording && !recorder.analyzing {
                    Text("\(recorder.elapsedSeconds / 60):\(String(format: "%02d", recorder.elapsedSeconds % 60)) · \(recorder.keystrokeCount) keys")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }

            if recording && !recorder.analyzing {
                HStack(spacing: 14) {
                    Button("Cancel") { recorder.cancelTest() }
                        .buttonStyle(.plain)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.leading, 16)
                    Spacer()
                    Button { recorder.stopTest() } label: {
                        Text("Finish")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 16)
                            .frame(height: 28)
                            .background(Capsule().fill(SquelchTheme.green))
                    }
                    .buttonStyle(.plain)
                    .disabled(recorder.elapsedSeconds < 2)
                    .opacity(recorder.elapsedSeconds < 2 ? 0.4 : 1)
                    .padding(.trailing, 6)
                }
            }
        }
        .frame(height: 40)
        .contentShape(Capsule())
        .onHover { hoverRecord = $0 }
        // One job: it starts a test. Finish is its own button, so a second click here does nothing.
        .onTapGesture { if !recording { recorder.startTest() } }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(recording ? "Recording" : "Start test")
    }

    // MARK: Rows

    private func deviceDot(_ title: String, ready: Bool, protected: Bool, busy: Bool, setUp: @escaping () -> Void) -> some View {
        HStack(spacing: 5) {
            Circle().fill(ready && protected ? SquelchTheme.green : SquelchTheme.red).frame(width: 7, height: 7)
            if ready {
                Text(protected ? title : "\(title) off").font(.system(size: 11.5)).foregroundStyle(.secondary)
            } else {
                Button(busy ? "\(title)…" : "Set up \(title.lowercased())", action: setUp)
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(SquelchTheme.teal)
                    .disabled(busy)
            }
        }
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

    private func sourceRow<Options: View>(symbol: String, title: String, current: String, @ViewBuilder options: () -> Options) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 18)
            Text(title).font(.system(size: 12.5))
            Spacer()
            Menu {
                options().pickerStyle(.inline).labelsHidden()
            } label: {
                Text(current).font(.system(size: 12.5))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 9)
    }

    // MARK: Results: plain-language summary, raw next to Squelch

    private func results(_ res: SquelchCompareRecorder.Result) -> some View {
        let noMic = res.rawZeroPercent >= 99.5
        let highFreqRemovedPct = min(99, max(0, Int(((1.0 - pow(10.0, -res.highFreqAttenuationDB / 10.0)) * 100.0).rounded())))
        let pulseHidden = res.rawBPM == nil || res.squelchBPM == nil || abs((res.rawBPM ?? 0) - (res.squelchBPM ?? 0)) >= 5
        let keysTyped = res.rawKeystrokeScore.loggedKeystrokes
        // Short enough for the column: "29 of 31 heard" next to "0 of 31 heard".
        let keysRaw = keysTyped > 0 ? "\(res.rawKeystrokeScore.matchedKeystrokes) of \(keysTyped) heard" : "None typed"
        let keysProtected = keysTyped > 0 ? "\(res.squelchKeystrokeScore.matchedKeystrokes) of \(keysTyped) heard" : "Type to test"
        let keystrokeDefenseGood = keysTyped == 0
            || res.squelchKeystrokeScore.matchedKeystrokes == 0
            || res.squelchKeystrokeScore.matchedKeystrokes < res.rawKeystrokeScore.matchedKeystrokes
        let audioStrong = !noMic && keystrokeDefenseGood && (highFreqRemovedPct >= 80 || res.squelchZeroPercent >= 15 || keysTyped > 0)
        let allGood = !noMic && pulseHidden && audioStrong

        let pulseRaw: String = res.rawBPM != nil ? "Readable" : "Weak signal"
        let pulseProtected: String = {
            if res.pulseMode == .steadyDecoy {
                if let bpm = res.squelchBPM { return "Fake calm (~\(Int(bpm.rounded())) BPM)" }
                return "Fake calm"
            }
            return pulseHidden ? "Hidden" : "Masked"
        }()

        let highRaw = noMic ? "No mic signal" : "Unfiltered"
        let highProtected = noMic ? "n/a" : "\(highFreqRemovedPct)% removed"

        let pauseRaw = noMic ? "No mic signal" : (res.rawZeroPercent < 5 ? "Room noise" : String(format: "%.0f%% silent", res.rawZeroPercent))
        let pauseProtected: String = {
            if noMic { return "n/a" }
            if res.squelchZeroPercent >= 5 { return String(format: "%.0f%% pure silence", res.squelchZeroPercent) }
            return "Voice active"
        }()

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: allGood ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(allGood ? SquelchTheme.green : SquelchTheme.amber)
                Text(allGood ? "Protection worked — your camera and mic are shielded" : (noMic ? "No microphone audio detected" : "Protection active"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
            }
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 8) {
                GridRow {
                    Text("")
                    Text("Without Squelch").foregroundStyle(.secondary)
                    Text("With Squelch").foregroundStyle(SquelchTheme.teal)
                }
                .font(.system(size: 10.5, weight: .semibold))
                resultRow("Heartbeat in video", raw: pulseRaw, squelch: pulseProtected)
                resultRow("Sharp key & pen sounds", raw: highRaw, squelch: highProtected)
                resultRow("Background pauses", raw: pauseRaw, squelch: pauseProtected)
                resultRow("Keystrokes an attacker hears", raw: keysRaw, squelch: keysProtected)
            }
            if let rawDec = res.rawDecoded, let protDec = res.squelchDecoded, keysTyped > 0 {
                decodedComparisonCard(
                    keysKnown: res.attackerKeysKnown,
                    actual: res.actualTypedText,
                    raw: rawDec,
                    protected: protDec
                )
            }

            if noMic {
                Text("The microphone delivered only silence. Pick another one above and record again.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(SquelchTheme.amber)
            }
            HStack(spacing: 8) {
                Button("Show clips in Finder") { recorder.revealLastResultInFinder() }
                Button("Copy AI test prompt") { recorder.copyLLMPrompt() }
            }
            .buttonStyle(SquelchQuietButtonStyle())
        }
    }

    /// Works on a keyboard it has never heard: each key is guessed from its sound first, then learned.
    private var liveAttacker: some View {
        let trail = calibrator.liveTrail
        let acc = calibrator.liveRecentAccuracy
        return VStack(alignment: .leading, spacing: 6) {
            hairline
            HStack {
                Text("Live attacker")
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
                Text("Type while this window is in front.")
                    .font(.system(size: 11.5)).foregroundStyle(.secondary)
            } else {
                liveRow("You typed", trail.map { _ in SquelchTheme.teal.opacity(0) }, trail.map { $0.typed == " " ? "␣" : $0.typed }, plain: true)
                liveRow("It heard", trail.map { $0.guessed == nil ? Color.white.opacity(0.3) : ($0.guessed == $0.typed ? SquelchTheme.red : Color.white.opacity(0.32)) },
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

    private func decodedComparisonCard(
        keysKnown: Int,
        actual: String,
        raw: KeystrokeClassifier.DecodedClip,
        protected: KeystrokeClassifier.DecodedClip
    ) -> some View {
        // What the attacker knew when it attacked this take, not what it has learned since.
        let trained = keysKnown >= 2
        let knownNow = calibrator.readiness.trainedKeyCount
        let learning = "attacker untrained on this take"
        // When the live attacker ran during the take, its guess-before-learning score is the honest one:
        // the clip-wide reading below comes from a model that had by then heard these clicks.
        let live = recorder.lastTakeLive
        let rawAcc = live.map { "\($0.right) of \($0.of) read live" } ?? raw.characterAccuracyPercent.map { "\(Int($0.rounded()))% right" }
        let protAcc = protected.characterAccuracyPercent.map { "\(Int($0.rounded()))% right" }
        return VStack(alignment: .leading, spacing: 7) {
            Divider().opacity(0.28)
            HStack {
                Text("What an attacker reads from the sound")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            decodeRow(label: "You typed", text: actual.isEmpty ? "(no letters or digits)" : actual, badge: nil, badgeColor: .secondary)
            decodeRow(
                label: "Without Squelch",
                text: trained ? (raw.decodedText.isEmpty ? "(nothing)" : raw.decodedText) : learning,
                badge: (trained || live != nil) ? rawAcc : nil,
                badgeColor: (raw.characterAccuracyPercent ?? 0) >= 40 ? SquelchTheme.red : SquelchTheme.amber
            )
            decodeRow(
                label: "With Squelch",
                text: trained ? (protected.decodedText.isEmpty ? "(nothing)" : protected.decodedText) : learning,
                badge: trained ? protAcc : nil,
                badgeColor: (protected.characterAccuracyPercent ?? 0) <= 10 ? SquelchTheme.green : SquelchTheme.amber
            )
            takeAnalysis
        }
    }

    /// Dense summary of one finished test: how much the attacker read, whether it improved, where it struggled.
    @ViewBuilder private var takeAnalysis: some View {
        if let a = recorder.lastTakeAnalysis {
            let pct = Int((100.0 * Double(a.right) / Double(a.of)).rounded())
            VStack(alignment: .leading, spacing: 5) {
                analysisRow("Read live", "\(a.right) of \(a.of) keys (\(pct)%)")
                analysisRow("First half, second half", "\(a.firstHalfPercent)% → \(a.secondHalfPercent)%")
                if !a.easiest.isEmpty { analysisRow("Easiest keys", a.easiest.joined(separator: "  ")) }
                if !a.hardest.isEmpty { analysisRow("Hardest keys", a.hardest.joined(separator: "  ")) }
                if let c = a.topConfusion { analysisRow("Most confused", c) }
            }
        }
    }

    private func analysisRow(_ label: String, _ value: String) -> some View {
        HStack(spacing: 8) {
            Text(label).font(.system(size: 11)).foregroundStyle(.secondary).frame(width: 150, alignment: .leading)
            Text(value).font(.system(size: 11.5, weight: .medium, design: .monospaced))
            Spacer()
        }
    }

    private func decodeRow(label: String, text: String, badge: String?, badgeColor: Color) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(width: 112, alignment: .leading)
            Text(text)
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer()
            if let badge {
                Text(badge)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(badgeColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(badgeColor.opacity(0.15)))
            }
        }
    }

    private func resultRow(_ label: String, raw: String, squelch: String) -> some View {
        GridRow {
            Text(label).font(.system(size: 12)).foregroundStyle(.secondary)
            Text(raw).font(.system(size: 12))
            Text(squelch).font(.system(size: 12, weight: .semibold)).foregroundStyle(SquelchTheme.teal)
        }
    }
}
