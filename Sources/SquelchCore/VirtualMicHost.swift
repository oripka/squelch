import AppKit
import AudioToolbox
import Carbon
import CoreAudio
import Foundation
import Observation

/// Shared CoreAudio HAL virtual privacy microphone host used by both `Squelch` (`Squelch Mic`)
/// and `Podium` (`Podium Mic`), parameterized by `SquelchIdentity` and a UserDefaults key prefix.
///
/// Features shared across both apps:
/// - 60 ms look-ahead keystroke ducking on both key-down and key-up (`MicPrivacyDSP`)
/// - 7.5 kHz 4th-order Butterworth low-pass + -42 dBFS hard noise gate
/// - Optional `passthroughWhenOff` so Zoom/Teams never lose audio when protection is toggled off
/// - Bluetooth HFP avoidance (prefers wired/USB/built-in mics so AirPods stay in A2DP)
/// - Restores the system default output device after `killall -9 coreaudiod` during driver install
/// - Excludes both `Squelch Mic` and `Podium Mic` from physical mic selection (never feedback-loops)
@Observable
public final class VirtualMicHost {
    public let identity: SquelchIdentity
    private let defaultsPrefix: String
    @ObservationIgnored private let externalMute: (@Sendable () -> Bool)?

    public var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "\(defaultsPrefix).enabled")
            bypassDSP = !enabled
            syncEngine()
            syncKeyMonitors()
            // macOS shows its prompt once; afterwards the menu and Settings keep the warning.
            if missingKeyAccess { _ = CGRequestListenEventAccess() }
        }
    }

    /// With protection off, keep feeding the untouched microphone through the virtual mic so
    /// meeting apps never have to switch microphones. Off = virtual mic stops (0% CPU).
    public var passthroughWhenOff: Bool {
        didSet {
            UserDefaults.standard.set(passthroughWhenOff, forKey: "\(defaultsPrefix).passthrough")
            syncEngine()
        }
    }

    /// True whenever the virtual mic should actively bridge audio (protected or passed through).
    public var serving: Bool { enabled || passthroughWhenOff }

    /// Read on the audio thread: skip DSP processing while passing through untouched audio.
    @ObservationIgnored private var bypassDSP: Bool

    public var keystrokeDucking: Bool {
        didSet {
            UserDefaults.standard.set(keystrokeDucking, forKey: "\(defaultsPrefix).keystrokeDucking")
            dsp.keystrokeDucking = keystrokeDucking
            syncKeyMonitors()
        }
    }

    public var mouseClickDucking: Bool {
        didSet {
            UserDefaults.standard.set(mouseClickDucking, forKey: "\(defaultsPrefix).mouseClickDucking")
            dsp.mouseClickDucking = mouseClickDucking
            syncKeyMonitors()
        }
    }

    public var lowPass8kHz: Bool {
        didSet {
            UserDefaults.standard.set(lowPass8kHz, forKey: "\(defaultsPrefix).lowPass8kHz")
            dsp.lowPass8kHz = lowPass8kHz
        }
    }

    public var hardNoiseGate: Bool {
        didSet {
            UserDefaults.standard.set(hardNoiseGate, forKey: "\(defaultsPrefix).hardNoiseGate")
            dsp.hardNoiseGate = hardNoiseGate
        }
    }

    public var enfScrub: Bool {
        didSet {
            UserDefaults.standard.set(enfScrub, forKey: "\(defaultsPrefix).enfScrub")
            dsp.enfScrub = enfScrub
        }
    }

    public var inputDeviceUID: String {
        didSet {
            UserDefaults.standard.set(inputDeviceUID, forKey: "\(defaultsPrefix).inputDeviceUID")
            if running { stop(); syncEngine() }
        }
    }

    public private(set) var driverInstalled = false
    public private(set) var running = false
    public private(set) var status = ""
    public private(set) var installing = false
    public private(set) var lastKeystrokeDuckAt: Date?
    /// A password field is active somewhere: macOS hides the keys, so the mic is silent.
    public private(set) var mutedForPassword = false
    /// Whether macOS lets this app see key events. Without it no keystroke is ever silenced.
    public private(set) var canSeeKeys = VirtualMicHost.keyAccessGranted()
    /// The settings page was opened from here. macOS applies the switch only after a restart of the app.
    public private(set) var askedForKeyAccess = false
    public var missingKeyAccess: Bool { enabled && keystrokeDucking && !canSeeKeys }
    /// Protection is on and nothing it depends on is missing.
    public var fullyProtected: Bool { enabled && driverInstalled && !missingKeyAccess }
    /// Bumped so SwiftUI views re-read `resolvedInputMuted` after an unmute action.
    public private(set) var muteRefresh = 0

    @ObservationIgnored public let dsp = MicPrivacyDSP(sampleRate: 48_000)
    @ObservationIgnored private let ring = AudioRingBuffer(capacity: 32_768)
    @ObservationIgnored private var inputUnit: AudioComponentInstance?
    @ObservationIgnored private var outputUnit: AudioComponentInstance?
    @ObservationIgnored private var captureScratch: UnsafeMutablePointer<Float>?
    @ObservationIgnored private var captureScratchCapacity: Int = 0
    @ObservationIgnored private var globalKeyMonitor: Any?
    @ObservationIgnored private var localKeyMonitor: Any?
    @ObservationIgnored private var globalMouseMonitor: Any?
    @ObservationIgnored private var localMouseMonitor: Any?
    @ObservationIgnored private var keyTap: KeyTap?
    @ObservationIgnored private var passwordTimer: DispatchSourceTimer?
    @ObservationIgnored private var delayMeter: KeyDelayMeter?
    @ObservationIgnored private var delayTimer: Timer?
    @ObservationIgnored private var deviceListListener: AudioObjectPropertyListenerBlock?

    public init(
        identity: SquelchIdentity,
        defaultsPrefix: String,
        defaultPassthroughWhenOff: Bool = true,
        autoStartOnInit: Bool = false,
        externalMute: (@Sendable () -> Bool)? = nil
    ) {
        self.identity = identity
        self.defaultsPrefix = defaultsPrefix
        self.externalMute = externalMute

        let d = UserDefaults.standard
        let initEnabled = d.bool(forKey: "\(defaultsPrefix).enabled")
        self.enabled = initEnabled
        self.bypassDSP = !initEnabled
        self.passthroughWhenOff = d.object(forKey: "\(defaultsPrefix).passthrough") as? Bool ?? defaultPassthroughWhenOff
        self.keystrokeDucking = d.object(forKey: "\(defaultsPrefix).keystrokeDucking") as? Bool ?? true
        self.mouseClickDucking = d.object(forKey: "\(defaultsPrefix).mouseClickDucking") as? Bool ?? true
        self.lowPass8kHz = d.object(forKey: "\(defaultsPrefix).lowPass8kHz") as? Bool ?? true
        self.hardNoiseGate = d.object(forKey: "\(defaultsPrefix).hardNoiseGate") as? Bool ?? true
        self.enfScrub = d.object(forKey: "\(defaultsPrefix).enfScrub") as? Bool ?? true
        self.inputDeviceUID = d.string(forKey: "\(defaultsPrefix).inputDeviceUID") ?? ""

        dsp.keystrokeDucking = keystrokeDucking
        dsp.mouseClickDucking = mouseClickDucking
        dsp.lowPass8kHz = lowPass8kHz
        dsp.hardNoiseGate = hardNoiseGate
        dsp.enfScrub = enfScrub

        installDeviceListListener()
        if autoStartOnInit {
            refreshDriverPresence()
        }
    }

    public var embeddedDriverURL: URL {
        Bundle.main.bundleURL
            .appendingPathComponent("Contents/Library/Audio/Plug-Ins/HAL", isDirectory: true)
            .appendingPathComponent(identity.micDriverBundleName, isDirectory: true)
    }

    public var hasEmbeddedDriver: Bool {
        FileManager.default.fileExists(atPath: embeddedDriverURL.path)
    }

    private func installDeviceListListener() {
        guard deviceListListener == nil else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.refreshDriverPresence()
        }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, DispatchQueue.main, block) == noErr {
            deviceListListener = block
        }
    }

    public func refreshDriverPresence() {
        driverInstalled = Self.audioDeviceID(forUID: identity.micDeviceUID) != nil
        if serving { syncEngine() } else if running { stop() }
    }

    public func installDriver() {
        guard !installing else { return }
        guard hasEmbeddedDriver else {
            status = "Embedded \(identity.micDriverBundleName) not found in app bundle."
            return
        }
        let src = embeddedDriverURL.path
        let dst = identity.micDriverInstallPath
        let savedOutputUID = Self.defaultDeviceUID(selector: kAudioHardwarePropertyDefaultOutputDevice)
        installing = true
        status = "Installing \(identity.micDeviceName) driver…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let cmd = "mkdir -p '/Library/Audio/Plug-Ins/HAL' && rm -rf \(Self.sq(dst)) && cp -R \(Self.sq(src)) \(Self.sq(dst)) && chown -R root:wheel \(Self.sq(dst)) && killall -9 coreaudiod"
            let err = Self.runPrivileged(cmd)
            DispatchQueue.main.async {
                guard let self else { return }
                if let err { self.installing = false; self.status = err; return }
                self.status = "Waiting for CoreAudio to register \(self.identity.micDeviceName)…"
                self.pollAfterRestart(expectInstalled: true, attempt: 0, restoreOutputUID: savedOutputUID)
            }
        }
    }

    public func uninstallDriver() {
        guard !installing else { return }
        stop()
        installing = true
        let dst = identity.micDriverInstallPath
        let savedOutputUID = Self.defaultDeviceUID(selector: kAudioHardwarePropertyDefaultOutputDevice)
        status = "Removing \(identity.micDeviceName) driver…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let err = Self.runPrivileged("rm -rf \(Self.sq(dst)) && killall -9 coreaudiod")
            DispatchQueue.main.async {
                guard let self else { return }
                if let err { self.installing = false; self.status = err; return }
                self.pollAfterRestart(expectInstalled: false, attempt: 0, restoreOutputUID: savedOutputUID)
            }
        }
    }

    private func pollAfterRestart(expectInstalled: Bool, attempt: Int, restoreOutputUID: String?) {
        DispatchQueue.main.asyncAfter(deadline: .now() + (attempt == 0 ? 1.5 : 1.0)) { [weak self] in
            guard let self else { return }
            if let uid = restoreOutputUID, let dev = Self.audioDeviceID(forUID: uid) {
                Self.setDefaultDevice(dev, selector: kAudioHardwarePropertyDefaultOutputDevice)
            }
            self.refreshDriverPresence()
            if self.driverInstalled == expectInstalled || attempt >= 5 {
                self.installing = false
                self.status = expectInstalled
                    ? (self.driverInstalled ? "\(self.identity.micDeviceName) ready." : "Installed. CoreAudio is still reloading.")
                    : (self.driverInstalled ? "Driver still registered in CoreAudio." : "\(self.identity.micDeviceName) removed.")
            } else {
                self.pollAfterRestart(expectInstalled: expectInstalled, attempt: attempt + 1, restoreOutputUID: restoreOutputUID)
            }
        }
    }

    public func syncEngine() {
        guard serving else { stop(); status = ""; return }
        driverInstalled = Self.audioDeviceID(forUID: identity.micDeviceUID) != nil
        guard driverInstalled else {
            stop()
            status = "Install \(identity.micDeviceName) driver to enable audio scrubbing."
            return
        }
        if !running { start() }
    }

    public func start() {
        guard !running else { return }
        guard let outputDeviceID = Self.audioDeviceID(forUID: identity.micDeviceUID),
              let inputDeviceID = resolvePhysicalInputDeviceID() else {
            status = "Select a physical microphone and install the driver first."
            return
        }
        ring.reset()
        dsp.reset()
        dsp.keystrokeDucking = keystrokeDucking
        dsp.lowPass8kHz = lowPass8kHz
        dsp.hardNoiseGate = hardNoiseGate

        let scratchFloats = 4096 * 2
        if captureScratch == nil {
            captureScratch = .allocate(capacity: scratchFloats)
            captureScratch?.initialize(repeating: 0, count: scratchFloats)
            captureScratchCapacity = scratchFloats
        }

        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )

        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let comp = AudioComponentFindNext(nil, &desc) else { status = "AUHAL unavailable."; return }

        var inUnit: AudioComponentInstance?
        var outUnit: AudioComponentInstance?
        guard AudioComponentInstanceNew(comp, &inUnit) == noErr, let inUnit,
              AudioComponentInstanceNew(comp, &outUnit) == noErr, let outUnit else {
            if let inUnit { AudioComponentInstanceDispose(inUnit) }
            status = "Could not create CoreAudio HAL units."
            return
        }

        var one: UInt32 = 1
        var zero: UInt32 = 0
        var inDev = inputDeviceID
        var outDev = outputDeviceID
        let refcon = Unmanaged.passUnretained(self).toOpaque()

        var inCB = AURenderCallbackStruct(inputProc: Self.inputCallback, inputProcRefCon: refcon)
        var outCB = AURenderCallbackStruct(inputProc: Self.outputCallback, inputProcRefCon: refcon)

        let ok =
            AudioUnitSetProperty(inUnit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &one, 4) == noErr &&
            AudioUnitSetProperty(inUnit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &zero, 4) == noErr &&
            AudioUnitSetProperty(inUnit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &inDev, 4) == noErr &&
            AudioUnitSetProperty(inUnit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &asbd, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)) == noErr &&
            AudioUnitSetProperty(inUnit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &inCB, UInt32(MemoryLayout<AURenderCallbackStruct>.size)) == noErr &&
            AudioUnitSetProperty(outUnit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &one, 4) == noErr &&
            AudioUnitSetProperty(outUnit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &zero, 4) == noErr &&
            AudioUnitSetProperty(outUnit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &outDev, 4) == noErr &&
            AudioUnitSetProperty(outUnit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &asbd, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)) == noErr &&
            AudioUnitSetProperty(outUnit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &outCB, UInt32(MemoryLayout<AURenderCallbackStruct>.size)) == noErr &&
            AudioUnitInitialize(inUnit) == noErr &&
            AudioUnitInitialize(outUnit) == noErr &&
            AudioOutputUnitStart(outUnit) == noErr &&
            AudioOutputUnitStart(inUnit) == noErr

        guard ok else {
            AudioOutputUnitStop(inUnit); AudioOutputUnitStop(outUnit)
            AudioUnitUninitialize(inUnit); AudioUnitUninitialize(outUnit)
            AudioComponentInstanceDispose(inUnit); AudioComponentInstanceDispose(outUnit)
            status = "Failed to start audio bridge (check Microphone permission in System Settings)."
            return
        }

        inputUnit = inUnit
        outputUnit = outUnit
        running = true
        status = "Active · Select \"\(identity.micDeviceName)\" in your app"
        syncKeyMonitors()
    }

    public func stop() {
        removeKeyMonitors()
        if let u = inputUnit {
            AudioOutputUnitStop(u); AudioUnitUninitialize(u); AudioComponentInstanceDispose(u)
            inputUnit = nil
        }
        if let u = outputUnit {
            AudioOutputUnitStop(u); AudioUnitUninitialize(u); AudioComponentInstanceDispose(u)
            outputUnit = nil
        }
        running = false
    }

    private func syncKeyMonitors() {
        removeKeyMonitors()
        guard running else { return }
        let dsp = self.dsp, meter = delayMeter

        // Mouse-click monitors need zero extra macOS permissions across all apps.
        if enabled, mouseClickDucking {
            let mouseMask: NSEvent.EventTypeMask = [
                .leftMouseDown, .leftMouseUp,
                .rightMouseDown, .rightMouseUp,
                .otherMouseDown, .otherMouseUp,
            ]
            globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: mouseMask) { _ in
                dsp.triggerMouseClick()
            }
            localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: mouseMask) { event in
                dsp.triggerMouseClick()
                return event
            }
        }

        guard keystrokeDucking else { return }
        keyTap = KeyTap { [weak self] type, isRepeat, timestamp in
            if type == .keyDown, !isRepeat {
                meter?.keyPressed(at: timestamp, now: ProcessInfo.processInfo.systemUptime)
            }
            dsp.triggerKeystroke()
            DispatchQueue.main.async { self?.lastKeystrokeDuckAt = Date() }
        }
        canSeeKeys = keyTap != nil || AXIsProcessTrusted()
        if enabled { startPasswordWatch() }
        guard keyTap == nil else { return }
        // Without the tap: our own windows always work, other apps only with Accessibility.
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] _ in
            self?.dsp.triggerKeystroke()
            self?.lastKeystrokeDuckAt = Date()
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            self?.dsp.triggerKeystroke()
            self?.lastKeystrokeDuckAt = Date()
            return event
        }
    }

    /// The key tap needs Input Monitoring; the `NSEvent` fallback for other apps needs Accessibility.
    private static func keyAccessGranted() -> Bool { AXIsProcessTrusted() || CGPreflightListenEventAccess() }

    /// Asks macOS for the permission and opens the settings page where it is granted.
    public func requestKeyAccess() {
        askedForKeyAccess = true
        _ = CGRequestListenEventAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
    }

    /// There is no notification for password entry, so it is polled. 20 ms plus one audio block is well
    /// inside the 60 ms look-ahead: the audio is still in the delay line when the mute lands.
    private func startPasswordWatch() {
        let queue = DispatchQueue(label: "tech.ripka.squelch.password-watch", qos: .userInteractive)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let dsp = self.dsp
        var last = false
        var tick = 0
        var hadAccess = Self.keyAccessGranted()
        timer.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(3))
        timer.setEventHandler { [weak self] in
            let now = IsSecureEventInputEnabled()
            if now != last {
                last = now
                dsp.passwordEntry = now
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.passwordTimer != nil else { return }
                    self.mutedForPassword = now
                }
            }
            // Every 2 s: has the permission been granted or withdrawn?
            if tick % 100 == 0 {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    let granted = Self.keyAccessGranted()
                    guard granted != hadAccess else { return }
                    hadAccess = granted
                    self.syncKeyMonitors()
                }
            }
            tick += 1
        }
        passwordTimer = timer
        timer.resume()
    }

    /// Development only, see `KeyDelayMeter`. Call before the engine starts.
    public func startDelayMeasurement(savingTo url: URL) {
        guard delayMeter == nil else { return }
        let wasRunning = running
        if wasRunning { stop() }
        let meter = KeyDelayMeter(url: url)
        delayMeter = meter
        delayTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { _ in
            meter.notes = [
                "accessibility": AXIsProcessTrusted(),
                "inputMonitoring": CGPreflightListenEventAccess(),
                "passwordEntryActive": IsSecureEventInputEnabled(),
            ]
            meter.save()
        }
        if wasRunning { syncEngine() }
    }

    private func removeKeyMonitors() {
        keyTap?.stop()
        keyTap = nil
        if let timer = passwordTimer {
            timer.cancel()
            passwordTimer = nil
            dsp.passwordEntry = false
            mutedForPassword = false
        }
        if let m = globalKeyMonitor { NSEvent.removeMonitor(m); globalKeyMonitor = nil }
        if let m = localKeyMonitor { NSEvent.removeMonitor(m); localKeyMonitor = nil }
        if let m = globalMouseMonitor { NSEvent.removeMonitor(m); globalMouseMonitor = nil }
        if let m = localMouseMonitor { NSEvent.removeMonitor(m); localMouseMonitor = nil }
    }

    private static let inputCallback: AURenderCallback = { inRefCon, ioActionFlags, inTimeStamp, inBusNumber, inNumberFrames, _ in
        let host = Unmanaged<VirtualMicHost>.fromOpaque(inRefCon).takeUnretainedValue()
        guard let unit = host.inputUnit, let scratch = host.captureScratch else { return noErr }
        let sampleCount = Int(inNumberFrames) * 2
        guard sampleCount <= host.captureScratchCapacity else { return noErr }
        var abl = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(sampleCount * MemoryLayout<Float>.size), mData: scratch)
        )
        let st = AudioUnitRender(unit, ioActionFlags, inTimeStamp, inBusNumber, inNumberFrames, &abl)
        guard st == noErr else { return st }
        if let meter = host.delayMeter {
            meter.audioBlock(startingAt: Double(AudioConvertHostTimeToNanos(inTimeStamp.pointee.mHostTime)) / 1e9)
        }
        if host.externalMute?() == true {
            scratch.initialize(repeating: 0.0, count: sampleCount)
        } else if !host.bypassDSP {
            host.dsp.process(samples: scratch, frameCount: Int(inNumberFrames), channels: 2)
        }
        host.ring.write(scratch, count: sampleCount)
        return noErr
    }

    private static let outputCallback: AURenderCallback = { inRefCon, _, _, _, inNumberFrames, ioData in
        guard let ioData else { return noErr }
        let host = Unmanaged<VirtualMicHost>.fromOpaque(inRefCon).takeUnretainedValue()
        let buf = ioData.pointee.mBuffers
        guard let raw = buf.mData else { return noErr }
        let floats = raw.assumingMemoryBound(to: Float.self)
        host.ring.read(floats, count: Int(inNumberFrames) * 2)
        return noErr
    }

    // MARK: - CoreAudio Device Discovery

    public static func availableInputDevices(excluding excludedUIDs: Set<String> = [
        SquelchIdentity.squelch.micDeviceUID,
        SquelchIdentity.podium.micDeviceUID,
    ]) -> [(uid: String, name: String)] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var devices = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devices) == noErr else { return [] }
        return devices.compactMap { dev in
            guard inputChannelCount(for: dev) > 0,
                  let uid = stringProp(kAudioDevicePropertyDeviceUID, on: dev),
                  !excludedUIDs.contains(uid),
                  let name = stringProp(kAudioObjectPropertyName, on: dev), !name.isEmpty else { return nil }
            return (uid: uid, name: name)
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    public func availableInputDevices() -> [(uid: String, name: String)] {
        Self.availableInputDevices(excluding: [
            identity.micDeviceUID,
            SquelchIdentity.squelch.micDeviceUID,
            SquelchIdentity.podium.micDeviceUID,
        ])
    }

    /// The real microphone being read right now: the one picked in Settings, else the macOS default
    /// input when it is neither virtual nor Bluetooth, else the first wired or built-in microphone.
    public var resolvedInput: (uid: String, name: String)? {
        guard let dev = resolvePhysicalInputDeviceID(),
              let uid = Self.stringProp(kAudioDevicePropertyDeviceUID, on: dev) else { return nil }
        return (uid, Self.stringProp(kAudioObjectPropertyName, on: dev) ?? uid)
    }

    /// macOS can mute an input at device level; it then delivers pure silence to every app.
    public var resolvedInputMuted: Bool {
        guard let dev = resolvePhysicalInputDeviceID() else { return false }
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
        var muted: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &muted) == noErr && muted != 0
    }

    /// Unmutes the resolved physical microphone. Only ever called from an explicit button.
    public func unmuteResolvedInput() {
        guard let dev = resolvePhysicalInputDeviceID() else { return }
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
        var off: UInt32 = 0
        AudioObjectSetPropertyData(dev, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &off)
        muteRefresh += 1
    }

    private func resolvePhysicalInputDeviceID() -> AudioDeviceID? {
        let excluded: Set<String> = [
            identity.micDeviceUID,
            SquelchIdentity.squelch.micDeviceUID,
            SquelchIdentity.podium.micDeviceUID,
        ]
        if !inputDeviceUID.isEmpty,
           !excluded.contains(inputDeviceUID),
           let id = Self.audioDeviceID(forUID: inputDeviceUID), Self.inputChannelCount(for: id) > 0 {
            return id
        }
        // Prefer current default physical mic if it is not a virtual mic and not Bluetooth HFP
        // (opening a Bluetooth mic forces headphones into HFP mode and cuts A2DP output audio).
        if let uid = Self.defaultDeviceUID(selector: kAudioHardwarePropertyDefaultInputDevice),
           !excluded.contains(uid),
           let dev = Self.audioDeviceID(forUID: uid),
           !Self.isBluetoothDevice(dev) {
            return dev
        }
        // Otherwise prefer wired/USB/built-in microphones over Bluetooth.
        let candidates = availableInputDevices().compactMap { Self.audioDeviceID(forUID: $0.uid) }
        if let nonBT = candidates.first(where: { !Self.isBluetoothDevice($0) }) {
            return nonBT
        }
        return candidates.first
    }

    private static func isBluetoothDevice(_ device: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &transport) == noErr else { return false }
        return transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    private static func defaultDeviceUID(selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dev = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev) == noErr,
              dev != AudioDeviceID(kAudioObjectUnknown) else { return nil }
        return stringProp(kAudioDevicePropertyDeviceUID, on: dev)
    }

    private static func setDefaultDevice(_ device: AudioDeviceID, selector: AudioObjectPropertySelector) {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dev = device
        _ = AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &dev)
    }

    public static func audioDeviceID(forUID targetUID: String) -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr, size > 0 else { return nil }
        var devices = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devices) == noErr else { return nil }
        return devices.first { stringProp(kAudioDevicePropertyDeviceUID, on: $0) == targetUID }
    }

    private static func inputChannelCount(for device: AudioDeviceID) -> Int {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func stringProp(_ selector: AudioObjectPropertySelector, on device: AudioDeviceID) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &cfStr) == noErr else { return nil }
        return cfStr?.takeRetainedValue() as String?
    }

    private static func sq(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func runPrivileged(_ command: String) -> String? {
        let escaped = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        var errDict: NSDictionary?
        guard let script = NSAppleScript(source: "do shell script \"\(escaped)\" with administrator privileges") else {
            return "Could not construct installer AppleScript."
        }
        script.executeAndReturnError(&errDict)
        if let errDict {
            if let num = errDict[NSAppleScript.errorNumber] as? Int, num == -128 { return "Cancelled." }
            return (errDict[NSAppleScript.errorBriefMessage] as? String) ?? "Installation failed."
        }
        return nil
    }
}
