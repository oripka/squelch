import AppKit
import SquelchCore
import SwiftUI

enum SquelchTheme {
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
            // It also opens at launch while setup is incomplete, until it was closed once: a menu-bar icon alone is easy to miss.
            .onAppear {
                let args = CommandLine.arguments
                // After this pass, because the question blocks until it is answered.
                if !args.contains("--snapshot") { DispatchQueue.main.async { _ = ApplicationsMover.offer() } }
                SquelchKeystrokeCalibrator.shared.enableAutoLearning()
                if args.contains("--test-window") {
                    openWindow(id: "wizard")
                } else if args.contains("--setup") || !mic.fullyProtected && !UserDefaults.standard.bool(forKey: "squelch.setup.closed") {
                    openWindow(id: "setup")
                }
                // `--measure-key-delay`: count how late key events arrive (counts only, no keys).
                if args.contains("--measure-key-delay") {
                    mic.startDelayMeasurement(savingTo: KeystrokeClassifier.defaultModelURL.deletingLastPathComponent().appendingPathComponent("key-delay.json"))
                }
                // `--snapshot <file.png>` renders the Test window layout to a PNG (UI checks without screen capture).
                if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                        let demo = args.firstIndex(of: "--demo").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
                        let step = demo.flatMap(SquelchSetupView.Step.init(rawValue:))
                        let renderer = ImageRenderer(content: Group { if let step { SquelchSetupView(demo: step) } else { SquelchTestView(demo: demo == "live" ? .example : nil) } }.environment(\.colorScheme, .dark))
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
            SquelchTestView()
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        Window("Set up Squelch", id: "setup") {
            SquelchSetupView()
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        Window("Squelch Calibration", id: "calibrate") {
            SquelchCalibrationView()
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
    /// Holding ⌥ while opening the menu shows the calibration.
    @State private var optionHeld = false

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

            if !mic.fullyProtected {
                Button { show("setup") } label: {
                    Text("Finish setup").font(.system(size: 12.5, weight: .semibold)).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(SquelchTheme.teal)
                .foregroundStyle(.black)
            }

            HStack(spacing: 12) {
                footerButton("Test", "waveform.path.ecg", SquelchTheme.teal) { show("wizard") }
                footerButton("Settings", "gearshape", .primary) { show("settings") }
                if optionHeld { footerButton("Calibrate", "keyboard", .primary) { show("calibrate") } }

                Spacer()

                Button("Quit") {
                    SquelchCompareRecorder.shared.promptCleanupOnWindowClose()
                    mic.stop()
                    // Quit always quits, even if a window refuses to close.
                    DispatchQueue.global().asyncAfter(deadline: .now() + 3) { exit(0) }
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
            optionHeld = NSEvent.modifierFlags.contains(.option)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            optionHeld = NSEvent.modifierFlags.contains(.option)
        }
        .onChange(of: mic.lastKeystrokeDuckAt) { _, _ in
            withAnimation(.easeOut(duration: 0.08)) { duckFlash = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
                withAnimation(.easeOut(duration: 0.18)) { duckFlash = false }
            }
        }
    }

    private func show(_ window: String) {
        NSApp.activate(ignoringOtherApps: true)
        // The dropdown is the key window while its button is clicked: close it, then open.
        NSApp.keyWindow?.close()
        openWindow(id: window)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func footerButton(_ title: String, _ symbol: String, _ color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) { Label(title, systemImage: symbol).font(.system(size: 11.5, weight: .medium)) }
            .buttonStyle(.plain)
            .foregroundStyle(color)
    }

    private var camStatusLine: String {
        if cam.cameraAccessDenied { return "Allow camera access in Settings" }
        if !cam.extensionInstalled { return "Anti-rPPG · needs setup" }
        if !cam.enabled {
            if !cam.passthroughWhenOff { return "Off · camera dark" }
            return cam.isStreaming ? "Passthrough · not protected" : "Passthrough · 0% CPU"
        }
        return cam.isStreaming ? "Scrubbing optical pulse" : "Ready · choose it in your app"
    }

    private var micStatusLine: String {
        if !mic.driverInstalled { return "Anti-keystroke · needs setup" }
        if !mic.enabled { return mic.passthroughWhenOff ? "Passthrough · not protected" : "Off · mic silent" }
        if mic.mutedForPassword { return "Muted · password field active" }
        if mic.missingKeyAccess { return "Keys not silenced yet" }
        return mic.running ? "Active · choose it in your app" : "Driver ready"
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
struct SetupMessage: View {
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

extension SquelchMicHost {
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
                                 ? (cam.isStreaming ? "Streaming" : "Installed · 0% CPU until an app uses it")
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
                Toggle("No power-grid timestamping (hides 100/120 Hz room light flicker)", isOn: $cam.lightFlickerScrubEnabled)
            } header: {
                Text("Camera Shield")
            } footer: {
                Text("Select \"Squelch Camera\" in any app that uses a camera. Applies an imperceptible skin-only chrominance mask (<1% shift).")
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
                                 ? (mic.running ? "Active · choose \"Squelch Mic\" in your app" : "Installed")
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
                Toggle("Silence keystrokes and mute password fields", isOn: $mic.keystrokeDucking)
                if mic.missingKeyAccess {
                    HStack {
                        Text("Keystrokes are not silenced: macOS has not allowed Squelch to see key presses.")
                            .font(.caption)
                            .foregroundStyle(.red)
                        Spacer()
                        Button(mic.askedForKeyAccess ? "Restart Squelch" : "Allow…") {
                            if mic.askedForKeyAccess { ApplicationsMover.restartForSetup() } else { mic.requestKeyAccess() }
                        }
                        .controlSize(.small)
                    }
                } else if mic.mutedForPassword {
                    Text("Muted now: a password field or an app's secure keyboard entry is active.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Toggle("Silence sharp mouse clicks (leaves silent trackpad taps alone)", isOn: $mic.mouseClickDucking)
                Toggle("No power-grid timestamping (hides 50/60 Hz hum)", isOn: $mic.enfScrub)
                Toggle("Cut sound above 7.5 kHz (key clicks, ultrasonic beacons, coil whine)", isOn: $mic.lowPass8kHz)
                Toggle("Hard noise gate (exact 0.0 digital silence when quiet)", isOn: $mic.hardNoiseGate)
            } header: {
                Text("Microphone Shield")
            } footer: {
                Text("Select \"Squelch Mic\" in any app that uses a microphone. Automatically uses your non-Bluetooth physical microphone so speaker/headphone output stays unaffected.")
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

// MARK: - Buttons

/// Quiet capsule button for secondary actions in the dark HUD windows.
struct SquelchQuietButtonStyle: ButtonStyle {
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

/// The one thing to click next.
struct SquelchMainButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(.black)
            .frame(width: 180, height: 38)
            .background(Capsule().fill(SquelchTheme.teal.opacity(!enabled ? 0.4 : (configuration.isPressed ? 0.75 : 1))))
            .contentShape(Capsule())
    }
}
