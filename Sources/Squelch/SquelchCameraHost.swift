import AppKit
import AVFoundation
import CoreMedia
import CoreMediaIO
import CoreVideo
import Foundation
import Observation
import os
import SquelchCore
import SystemExtensions
import VideoToolbox

/// Standalone Virtual Privacy Camera controller for Squelch (`Squelch Camera`).
/// Captures from the selected physical webcam only while a meeting app is reading `Squelch Camera`
/// (0% CPU when idle) and applies `SquelchCore.PulseScrubber` on every outgoing frame.
@Observable
final class SquelchCameraHost: NSObject, OSSystemExtensionRequestDelegate, AVCaptureVideoDataOutputSampleBufferDelegate {
    static let shared = SquelchCameraHost()
    let identity = SquelchIdentity.squelch

    enum Resolution: String, CaseIterable, Identifiable {
        case hd720, fhd1080
        var id: String { rawValue }
        var width: Int { self == .fhd1080 ? 1920 : 1280 }
        var height: Int { self == .fhd1080 ? 1080 : 720 }
        var title: String { self == .fhd1080 ? "1080p Full HD" : "720p HD (enough for most calls)" }
    }

    var enabled = UserDefaults.standard.bool(forKey: "squelch.cam.enabled") {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "squelch.cam.enabled")
            scrubLock.withLock {
                $0.pulseEnabled = enabled && pulseScrubEnabled
                $0.flickerEnabled = enabled && lightFlickerScrubEnabled
            }
            syncLifecycle()
        }
    }
    /// With protection off, keep serving the untouched webcam picture through Squelch Camera,
    /// so meeting apps never have to switch cameras. Off = the virtual camera goes dark instead.
    var passthroughWhenOff = UserDefaults.standard.object(forKey: "squelch.cam.passthrough") as? Bool ?? true {
        didSet { UserDefaults.standard.set(passthroughWhenOff, forKey: "squelch.cam.passthrough"); syncLifecycle() }
    }
    /// The virtual camera delivers frames (protected or passed through).
    var serving: Bool { enabled || passthroughWhenOff }
    var pulseScrubEnabled = UserDefaults.standard.object(forKey: "squelch.cam.pulseScrub") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(pulseScrubEnabled, forKey: "squelch.cam.pulseScrub")
            scrubLock.withLock { $0.pulseEnabled = enabled && pulseScrubEnabled }
        }
    }
    var lightFlickerScrubEnabled = UserDefaults.standard.object(forKey: "squelch.cam.flickerScrub") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(lightFlickerScrubEnabled, forKey: "squelch.cam.flickerScrub")
            scrubLock.withLock { $0.flickerEnabled = enabled && lightFlickerScrubEnabled }
        }
    }
    var pulseScrubMode = PulseScrubber.Mode(rawValue: UserDefaults.standard.string(forKey: "squelch.cam.pulseMode") ?? "") ?? .broadbandMask {
        didSet {
            UserDefaults.standard.set(pulseScrubMode.rawValue, forKey: "squelch.cam.pulseMode")
            scrubLock.withLock { $0.mode = pulseScrubMode }
        }
    }
    var resolution = Resolution(rawValue: UserDefaults.standard.string(forKey: "squelch.cam.resolution") ?? "") ?? .hd720 {
        didSet {
            UserDefaults.standard.set(resolution.rawValue, forKey: "squelch.cam.resolution")
            pipelineLock.withLock { $0.pool = nil; $0.poolW = 0; $0.poolH = 0 }
        }
    }
    var cameraDeviceID = UserDefaults.standard.string(forKey: "squelch.cam.deviceID") ?? "" {
        didSet {
            UserDefaults.standard.set(cameraDeviceID, forKey: "squelch.cam.deviceID")
            if captureRunning { stopCapture(); startCaptureIfNeeded() }
        }
    }

    private(set) var extensionInstalled = false
    private(set) var activeClientCount: UInt32 = 0
    private(set) var installStatus = ""
    private(set) var installing = false
    /// The running request sets the camera up; false when it removes it.
    @ObservationIgnored private var activating = false

    var isStreaming: Bool { serving && extensionInstalled && activeClientCount > 0 }

    @ObservationIgnored private var cmioDeviceID: CMIODeviceID = 0
    @ObservationIgnored private var cmioSinkStreamID: CMIOStreamID = 0
    @ObservationIgnored private var sinkQueue: CMSimpleQueue?
    @ObservationIgnored private var sinkStreamStarted = false
    @ObservationIgnored private var deviceListener: CMIOObjectPropertyListenerBlock?
    @ObservationIgnored private var clientListener: CMIOObjectPropertyListenerBlock?
    @ObservationIgnored private var listenedDeviceID: CMIODeviceID = 0

    @ObservationIgnored private let captureQueue = DispatchQueue(label: "tech.ripka.squelch.cam.capture", qos: .userInteractive)
    @ObservationIgnored private var captureSession: AVCaptureSession?
    @ObservationIgnored private var captureRunning = false
    /// Only used on `captureQueue`.
    @ObservationIgnored private let pulseFilter = PulseFilter()
    @ObservationIgnored private let flickerFilter = LightFlickerFilter()

    private struct ScrubCfg: Sendable { var pulseEnabled: Bool; var flickerEnabled: Bool; var mode: PulseScrubber.Mode }
    @ObservationIgnored private let scrubLock: OSAllocatedUnfairLock<ScrubCfg>

    private struct Pipeline: @unchecked Sendable {
        var pool: CVPixelBufferPool?
        var poolW = 0
        var poolH = 0
        var vt: VTPixelTransferSession?
        var queue: CMSimpleQueue?
    }
    @ObservationIgnored private let pipelineLock = OSAllocatedUnfairLock(initialState: Pipeline())

    private override init() {
        let pe = UserDefaults.standard.object(forKey: "squelch.cam.pulseScrub") as? Bool ?? true
        let fe = UserDefaults.standard.object(forKey: "squelch.cam.flickerScrub") as? Bool ?? true
        let pm = PulseScrubber.Mode(rawValue: UserDefaults.standard.string(forKey: "squelch.cam.pulseMode") ?? "") ?? .broadbandMask
        let on = UserDefaults.standard.bool(forKey: "squelch.cam.enabled")
        self.scrubLock = OSAllocatedUnfairLock(initialState: ScrubCfg(pulseEnabled: on && pe, flickerEnabled: on && fe, mode: pm))
        super.init()
        refreshExtensionPresence()
        if serving { syncLifecycle() }
    }

    var hasEmbeddedExtension: Bool {
        let p = Bundle.main.bundleURL.appendingPathComponent("Contents/Library/SystemExtensions/\(identity.cameraExtensionBundleID).systemextension").path
        return FileManager.default.fileExists(atPath: p)
    }

    var isInApplications: Bool {
        Bundle.main.bundleURL.standardizedFileURL.path.hasPrefix("/Applications/")
    }

    /// Why the camera is not set up yet, for the windows to show; nil when there is nothing to say.
    var setupMessage: String? { extensionInstalled || installStatus.isEmpty ? nil : installStatus }

    func installExtension() {
        guard hasEmbeddedExtension else {
            installStatus = "Build with Squelch provisioning profiles (scripts/build-app.sh --install-system)."
            return
        }
        guard isInApplications else {
            installStatus = "The camera only works from the Applications folder. Quit Squelch, drag it there and open it again."
            DispatchQueue.main.async { _ = ApplicationsMover.offer() }
            return
        }
        // macOS hides every camera, Squelch Camera included, from an app without camera access:
        // ask first, then look for the device; only activate the extension when it is really missing.
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            break
        case .notDetermined:
            installing = true
            installStatus = "Asking for camera access…"
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.installing = false
                    if granted { self.installExtension() } else { self.openCameraPrivacySettings() }
                }
            }
            return
        default:
            openCameraPrivacySettings()
            return
        }
        refreshDiscovery()
        if extensionInstalled {
            installStatus = ""
            return
        }
        installing = true
        activating = true
        installStatus = "Requesting macOS Camera Extension activation…"
        let req = OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: identity.cameraExtensionBundleID, queue: .main)
        req.delegate = self
        OSSystemExtensionManager.shared.submitRequest(req)
    }

    func uninstallExtension() {
        guard isInApplications, hasEmbeddedExtension else { return }
        installing = true
        activating = false
        installStatus = "Deactivating \(identity.cameraDeviceName)…"
        let req = OSSystemExtensionRequest.deactivationRequest(forExtensionWithIdentifier: identity.cameraExtensionBundleID, queue: .main)
        req.delegate = self
        OSSystemExtensionManager.shared.submitRequest(req)
    }

    func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties, withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction { .replace }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        installing = false
        installStatus = Self.switchOnHint
    }

    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        installing = false
        guard result == .completed else {
            installStatus = "Restart your Mac to finish."
            return
        }
        guard activating else {
            installStatus = ""
            refreshDiscovery()
            return
        }
        installing = true
        installStatus = "Waiting for the camera…"
        waitForCamera(until: Date(timeIntervalSinceNow: 5))
    }

    /// macOS reports "completed" even while the extension is switched off in System Settings, and then there is no
    /// camera. So only the camera itself counts; without it, open the page with the switch.
    private func waitForCamera(until deadline: Date) {
        refreshDiscovery()
        if extensionInstalled {
            installing = false
            installStatus = ""
        } else if Date() < deadline {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.waitForCamera(until: deadline) }
        } else {
            installing = false
            installStatus = Self.switchOnHint
            openExtensionSettings()
        }
    }

    /// Installed, but switched off in System Settings.
    var needsSwitch: Bool { !extensionInstalled && installStatus == Self.switchOnHint }

    func openExtensionSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") { NSWorkspace.shared.open(url) }
    }

    private static let switchOnHint = "One step left: in the list of extensions, click ⓘ next to Squelch, switch on Media Extension, enter your password and click Done."

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: any Error) {
        installing = false
        installStatus = "Activation failed: \(error.localizedDescription)"
    }

    var cameraAccessDenied: Bool {
        let st = AVCaptureDevice.authorizationStatus(for: .video)
        return st == .denied || st == .restricted
    }

    func openCameraPrivacySettings() {
        installStatus = "Allow camera access for Squelch in System Settings › Privacy & Security › Camera."
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
            NSWorkspace.shared.open(url)
        }
    }

    func refreshExtensionPresence() {
        extensionInstalled = findDevice() != nil
    }

    /// The webcam Squelch reads from: the one picked in Settings, else the first physical camera.
    var resolvedCameraName: String? {
        let cams = availableCameras()
        return (cams.first(where: { !cameraDeviceID.isEmpty && $0.id == cameraDeviceID }) ?? cams.first)?.name
    }

    func availableCameras() -> [(id: String, name: String)] {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
            mediaType: .video,
            position: .unspecified
        )
        return discovery.devices
            .filter { $0.localizedName != identity.cameraDeviceName && $0.uniqueID != identity.cameraLegacyDeviceID }
            .map { ($0.uniqueID, $0.localizedName) }
    }

    private func syncLifecycle() {
        guard serving else {
            teardown()
            removeDeviceListener()
            removeClientListener()
            refreshExtensionPresence()
            return
        }
        installDeviceListenerIfNeeded()
        refreshDiscovery()
    }

    private func refreshDiscovery() {
        guard let found = findDevice() else {
            extensionInstalled = false
            activeClientCount = 0
            teardown()
            return
        }
        extensionInstalled = true
        if cmioDeviceID != found.deviceID || cmioSinkStreamID != found.sinkStreamID {
            teardown()
            removeClientListener()
            cmioDeviceID = found.deviceID
            cmioSinkStreamID = found.sinkStreamID
            installClientListener(for: found.deviceID)
        }
        activeClientCount = readClientCount(deviceID: found.deviceID)
        syncStreaming()
    }

    private func syncStreaming() {
        guard serving, extensionInstalled, cmioDeviceID != 0, cmioSinkStreamID != 0, activeClientCount > 0 else {
            teardown()
            return
        }
        ensureSinkStarted()
        startCaptureIfNeeded()
    }

    private func ensureSinkStarted() {
        guard !sinkStreamStarted else { return }
        var unmanagedQueue: Unmanaged<CMSimpleQueue>?
        let status = CMIOStreamCopyBufferQueue(cmioSinkStreamID, { _, _, _ in }, nil, &unmanagedQueue)
        guard status == noErr, let q = unmanagedQueue?.takeRetainedValue() else { return }
        guard CMIODeviceStartStream(cmioDeviceID, cmioSinkStreamID) == noErr else { return }
        sinkQueue = q
        sinkStreamStarted = true
        pipelineLock.withLockUnchecked { $0.queue = q }
    }

    private func startCaptureIfNeeded() {
        guard !captureRunning else { return }
        captureRunning = true
        let chosenID = cameraDeviceID
        captureQueue.async { [weak self] in
            guard let self else { return }
            let discovery = AVCaptureDevice.DiscoverySession(
                deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
                mediaType: .video,
                position: .unspecified
            )
            let physical = discovery.devices.filter { $0.localizedName != self.identity.cameraDeviceName }
            guard let dev = physical.first(where: { !chosenID.isEmpty && $0.uniqueID == chosenID }) ?? physical.first,
                  let input = try? AVCaptureDeviceInput(device: dev) else { return }

            let session = AVCaptureSession()
            session.beginConfiguration()
            if session.canAddInput(input) { session.addInput(input) }
            let out = AVCaptureVideoDataOutput()
            out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            out.alwaysDiscardsLateVideoFrames = true
            out.setSampleBufferDelegate(self, queue: self.captureQueue)
            if session.canAddOutput(out) { session.addOutput(out) }
            session.commitConfiguration()
            self.captureSession = session
            session.startRunning()
        }
    }

    private func stopCapture() {
        captureRunning = false
        let s = captureSession
        captureSession = nil
        captureQueue.async { s?.stopRunning() }
    }

    private func teardown() {
        stopCapture()
        if sinkStreamStarted, cmioDeviceID != 0, cmioSinkStreamID != 0 {
            _ = CMIODeviceStopStream(cmioDeviceID, cmioSinkStreamID)
            var cleared: Unmanaged<CMSimpleQueue>?
            _ = CMIOStreamCopyBufferQueue(cmioSinkStreamID, nil, nil, &cleared)
            _ = cleared?.takeRetainedValue()
        }
        if let q = sinkQueue {
            while let leftover = CMSimpleQueueDequeue(q) {
                Unmanaged<AnyObject>.fromOpaque(leftover).release()
            }
        }
        sinkStreamStarted = false
        sinkQueue = nil
        pipelineLock.withLock { state in
            state.queue = nil
            state.pool = nil
            if let vt = state.vt { VTPixelTransferSessionInvalidate(vt) }
            state.vt = nil
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let src = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let targetW = resolution.width
        let targetH = resolution.height
        let transferred = pipelineLock.withLockUnchecked { state -> (CMSimpleQueue, CVPixelBuffer)? in
            guard let queue = state.queue else { return nil }
            let cap = CMSimpleQueueGetCapacity(queue)
            guard cap > 0, CMSimpleQueueGetCount(queue) < cap else { return nil }

            let pool: CVPixelBufferPool
            if let existing = state.pool, state.poolW == targetW, state.poolH == targetH {
                pool = existing
            } else {
                let attrs: [CFString: Any] = [
                    kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey: targetW,
                    kCVPixelBufferHeightKey: targetH,
                    kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
                ]
                var created: CVPixelBufferPool?
                guard CVPixelBufferPoolCreate(kCFAllocatorDefault, [kCVPixelBufferPoolMinimumBufferCountKey: 3] as CFDictionary, attrs as CFDictionary, &created) == kCVReturnSuccess,
                      let created else { return nil }
                state.pool = created; state.poolW = targetW; state.poolH = targetH
                pool = created
            }

            let vt: VTPixelTransferSession
            if let existing = state.vt { vt = existing } else {
                var created: VTPixelTransferSession?
                guard VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &created) == noErr, let created else { return nil }
                VTSessionSetProperty(created, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Trim)
                VTSessionSetProperty(created, key: kVTPixelTransferPropertyKey_RealTime, value: kCFBooleanTrue)
                state.vt = created; vt = created
            }

            var dst: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &dst) == kCVReturnSuccess, let dst else { return nil }
            guard VTPixelTransferSessionTransferImage(vt, from: src, to: dst) == noErr else { return nil }
            return (queue, dst)
        }

        guard let (queue, dst) = transferred else { return }
        let cfg = scrubLock.withLock { $0 }
        let now = CFAbsoluteTimeGetCurrent()
        if cfg.flickerEnabled {
            flickerFilter.process(dst, at: now)
        }
        if cfg.pulseEnabled {
            pulseFilter.process(dst, at: now, mode: cfg.mode)
        }

        var fmt: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: dst, formatDescriptionOut: &fmt) == noErr, let fmt else { return }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30), presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        var outSample: CMSampleBuffer?
        guard CMSampleBufferCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: dst, dataReady: true, makeDataReadyCallback: nil, refcon: nil, formatDescription: fmt, sampleTiming: &timing, sampleBufferOut: &outSample) == noErr, let outSample else { return }
        let retained = Unmanaged.passRetained(outSample).toOpaque()
        if CMSimpleQueueEnqueue(queue, element: retained) != noErr {
            Unmanaged<CMSampleBuffer>.fromOpaque(retained).release()
        }
    }

    // MARK: - CoreMediaIO Discovery

    private func installDeviceListenerIfNeeded() {
        guard deviceListener == nil else { return }
        var prop = CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices), mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal), mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        let block: CMIOObjectPropertyListenerBlock = { [weak self] _, _ in self?.refreshDiscovery() }
        if CMIOObjectAddPropertyListenerBlock(CMIOObjectID(kCMIOObjectSystemObject), &prop, DispatchQueue.main, block) == noErr {
            deviceListener = block
        }
    }

    private func removeDeviceListener() {
        guard let block = deviceListener else { return }
        var prop = CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices), mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal), mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        CMIOObjectRemovePropertyListenerBlock(CMIOObjectID(kCMIOObjectSystemObject), &prop, DispatchQueue.main, block)
        deviceListener = nil
    }

    private func installClientListener(for deviceID: CMIODeviceID) {
        var prop = CMIOObjectPropertyAddress(mSelector: identity.cameraActiveClientsSelector, mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal), mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        guard CMIOObjectHasProperty(deviceID, &prop) else { return }
        let block: CMIOObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, self.cmioDeviceID != 0 else { return }
            self.activeClientCount = self.readClientCount(deviceID: self.cmioDeviceID)
            self.syncStreaming()
        }
        if CMIOObjectAddPropertyListenerBlock(deviceID, &prop, DispatchQueue.main, block) == noErr {
            clientListener = block; listenedDeviceID = deviceID
        }
    }

    private func removeClientListener() {
        guard let block = clientListener, listenedDeviceID != 0 else { clientListener = nil; listenedDeviceID = 0; return }
        var prop = CMIOObjectPropertyAddress(mSelector: identity.cameraActiveClientsSelector, mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal), mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        CMIOObjectRemovePropertyListenerBlock(listenedDeviceID, &prop, DispatchQueue.main, block)
        clientListener = nil; listenedDeviceID = 0
    }

    private func findDevice() -> (deviceID: CMIODeviceID, sinkStreamID: CMIOStreamID)? {
        var prop = CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices), mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal), mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(CMIOObjectID(kCMIOObjectSystemObject), &prop, 0, nil, &size) == noErr, size > 0 else { return nil }
        var devices = [CMIODeviceID](repeating: 0, count: Int(size) / MemoryLayout<CMIODeviceID>.size)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &prop, 0, nil, size, &used, &devices) == noErr else { return nil }
        for dev in devices {
            let uid = cmioString(dev, selector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceUID)) ?? ""
            let name = cmioString(dev, selector: CMIOObjectPropertySelector(kCMIOObjectPropertyName)) ?? ""
            guard uid == identity.cameraLegacyDeviceID || uid == identity.cameraDeviceUUIDString || name == identity.cameraDeviceName else { continue }
            var sProp = CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyStreams), mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal), mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
            var sSize: UInt32 = 0
            guard CMIOObjectGetPropertyDataSize(dev, &sProp, 0, nil, &sSize) == noErr, sSize > 0 else { continue }
            var streams = [CMIOStreamID](repeating: 0, count: Int(sSize) / MemoryLayout<CMIOStreamID>.size)
            var sUsed: UInt32 = 0
            guard CMIOObjectGetPropertyData(dev, &sProp, 0, nil, sSize, &sUsed, &streams) == noErr else { continue }
            for sid in streams {
                var dirProp = CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(kCMIOStreamPropertyDirection), mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal), mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
                var dir: UInt32 = 1
                var dUsed: UInt32 = 0
                if CMIOObjectGetPropertyData(sid, &dirProp, 0, nil, 4, &dUsed, &dir) == noErr, dir == 0 {
                    return (dev, sid)
                }
            }
        }
        return nil
    }

    private func readClientCount(deviceID: CMIODeviceID) -> UInt32 {
        var prop = CMIOObjectPropertyAddress(mSelector: identity.cameraActiveClientsSelector, mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal), mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        var val: UInt32 = 0
        var used: UInt32 = 0
        _ = CMIOObjectGetPropertyData(deviceID, &prop, 0, nil, 4, &used, &val)
        return val
    }

    private func cmioString(_ obj: CMIOObjectID, selector: CMIOObjectPropertySelector) -> String? {
        var prop = CMIOObjectPropertyAddress(mSelector: selector, mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal), mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        var cfStr: Unmanaged<CFString>?
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(obj, &prop, 0, nil, UInt32(MemoryLayout<Unmanaged<CFString>?>.size), &used, &cfStr) == noErr else { return nil }
        return cfStr?.takeRetainedValue() as String?
    }
}
