import CoreGraphics
import CoreMedia
import CoreMediaIO
import CoreVideo
import Foundation
import os

// MARK: - Constants (mirrored in VirtualCameraConstants in the host app)

private enum ExtConst {
    static let deviceName = "Squelch Camera"
    static let manufacturer = "Ripka Technologies"
    static let model = "Squelch Privacy Camera"
    static let legacyDeviceID = "tech.ripka.squelch.virtualcamera"
    static let deviceUUID = UUID(uuidString: "9A3E7C20-4D61-4B8F-A219-5C8E3F1A7B64")!
    static let sourceStreamUUID = UUID(uuidString: "9A3E7C21-4D61-4B8F-A219-5C8E3F1A7B64")!
    static let sinkStreamUUID = UUID(uuidString: "9A3E7C22-4D61-4B8F-A219-5C8E3F1A7B64")!
    /// Custom read-only 4cc global property reporting active source-stream consumer count (`UInt32`)
    /// so `Squelch.app` wakes via `CMIOObjectAddPropertyListenerBlock` with zero polling.
    static let activeClientsProperty = CMIOExtensionProperty(rawValue: "4cc_pcli_glob_0000")
}

private let logger = Logger(subsystem: "tech.ripka.squelch.cameraextension", category: "extension")

// MARK: - Device Source

final class PodiumCameraDeviceSource: NSObject, CMIOExtensionDeviceSource {
    private(set) var device: CMIOExtensionDevice!
    private var sourceStreamSource: PodiumSourceStreamSource!
    private var sinkStreamSource: PodiumSinkStreamSource!

    private let stateLock = OSAllocatedUnfairLock(initialState: State())
    private struct State {
        var activeSourceClients: UInt32 = 0
        var lastSinkFrameNanoseconds: UInt64 = 0
    }

    private var standbyTimer: DispatchSourceTimer?
    private let timerQueue = DispatchQueue(label: "de.oripka.podium.cameraextension.standby", qos: .utility)
    private var standbyBuffers: [Int: CVPixelBuffer] = [:]

    let formats: [CMIOExtensionStreamFormat]

    init(localizedName: String) {
        var builtFormats: [CMIOExtensionStreamFormat] = []
        for (w, h) in [(1280, 720), (1920, 1080)] {
            var desc: CMFormatDescription?
            CMVideoFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                codecType: kCVPixelFormatType_32BGRA,
                width: Int32(w),
                height: Int32(h),
                extensions: nil,
                formatDescriptionOut: &desc
            )
            if let desc {
                builtFormats.append(CMIOExtensionStreamFormat(
                    formatDescription: desc,
                    maxFrameDuration: CMTime(value: 1, timescale: 1),
                    minFrameDuration: CMTime(value: 1, timescale: 30),
                    validFrameDurations: nil
                ))
            }
        }
        self.formats = builtFormats
        super.init()

        device = CMIOExtensionDevice(
            localizedName: localizedName,
            deviceID: ExtConst.deviceUUID,
            legacyDeviceID: ExtConst.legacyDeviceID,
            source: self
        )

        sourceStreamSource = PodiumSourceStreamSource(
            localizedName: ExtConst.deviceName,
            streamID: ExtConst.sourceStreamUUID,
            formats: formats,
            deviceSource: self
        )
        sinkStreamSource = PodiumSinkStreamSource(
            localizedName: "Squelch Camera Sink",
            streamID: ExtConst.sinkStreamUUID,
            formats: formats,
            deviceSource: self
        )

        do {
            try device.addStream(sourceStreamSource.stream)
            try device.addStream(sinkStreamSource.stream)
        } catch {
            logger.error("Failed to attach CMIO streams: \(error.localizedDescription, privacy: .public)")
        }
    }

    var availableProperties: Set<CMIOExtensionProperty> {
        [.deviceTransportType, .deviceModel, ExtConst.activeClientsProperty]
    }

    func deviceProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionDeviceProperties {
        let props = CMIOExtensionDeviceProperties(dictionary: [:])
        if properties.contains(.deviceTransportType) {
            // kIOAudioDeviceTransportTypeVirtual ('virt' = 0x76697274)
            props.transportType = 0x7669_7274
        }
        if properties.contains(.deviceModel) {
            props.model = ExtConst.model
        }
        if properties.contains(ExtConst.activeClientsProperty) {
            props.setPropertyState(activeClientsPropertyState(), forProperty: ExtConst.activeClientsProperty)
        }
        return props
    }

    func setDeviceProperties(_ deviceProperties: CMIOExtensionDeviceProperties) throws {}

    private func activeClientsPropertyState() -> CMIOExtensionPropertyState<AnyObject> {
        var count = stateLock.withLock { $0.activeSourceClients }
        let data = Data(bytes: &count, count: MemoryLayout<UInt32>.size) as NSData
        return CMIOExtensionPropertyState(
            value: data,
            attributes: CMIOExtensionPropertyAttributes<AnyObject>.readOnlyPropertyAttribute
        )
    }

    fileprivate func sourceClientChanged(delta: Int) {
        let count = stateLock.withLock { state -> UInt32 in
            let next = max(0, Int(state.activeSourceClients) + delta)
            state.activeSourceClients = UInt32(next)
            return state.activeSourceClients
        }
        device.notifyPropertiesChanged([ExtConst.activeClientsProperty: activeClientsPropertyState()])
        timerQueue.async { [weak self] in
            self?.syncStandbyTimer(clientCount: count)
        }
    }

    fileprivate func forwardSinkSample(_ sampleBuffer: CMSampleBuffer) {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let hasClients = stateLock.withLock { state -> Bool in
            state.lastSinkFrameNanoseconds = nowNs
            return state.activeSourceClients > 0
        }
        guard hasClients else { return }
        sourceStreamSource.stream.send(
            sampleBuffer,
            discontinuity: [],
            hostTimeInNanoseconds: UInt64(CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer)) * Double(NSEC_PER_SEC))
        )
    }

    // MARK: - 1 fps Zero-Alloc Standby Frame (only when Zoom has Podium Camera open while Podium.app is closed/off)

    private func syncStandbyTimer(clientCount: UInt32) {
        if clientCount > 0 {
            guard standbyTimer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: timerQueue)
            timer.schedule(deadline: .now() + .milliseconds(250), repeating: .seconds(1), leeway: .milliseconds(250))
            timer.setEventHandler { [weak self] in
                self?.emitStandbyFrameIfNeeded()
            }
            standbyTimer = timer
            timer.resume()
        } else {
            standbyTimer?.cancel()
            standbyTimer = nil
        }
    }

    private func emitStandbyFrameIfNeeded() {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let shouldSend = stateLock.withLock { state -> Bool in
            guard state.activeSourceClients > 0 else { return false }
            // Stay completely silent whenever Podium.app pushed a frame within the last 1.4 seconds.
            return (nowNs &- state.lastSinkFrameNanoseconds) > 1_400_000_000
        }
        guard shouldSend else { return }

        let idx = sourceStreamSource.activeFormatIndex
        guard formats.indices.contains(idx) else { return }
        let dims = CMVideoFormatDescriptionGetDimensions(formats[idx].formatDescription)
        let key = Int(dims.width) * 10_000 + Int(dims.height)
        let buffer: CVPixelBuffer
        if let cached = standbyBuffers[key] {
            buffer = cached
        } else if let created = Self.makeStandbyPixelBuffer(width: Int(dims.width), height: Int(dims.height)) {
            standbyBuffers[key] = created
            buffer = created
        } else {
            return
        }

        var formatDesc: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: buffer,
            formatDescriptionOut: &formatDesc
        ) == noErr, let formatDesc else { return }

        let pts = CMClockGetTime(CMClockGetHostTimeClock())
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 1),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: buffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDesc,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        ) == noErr, let sampleBuffer else { return }

        sourceStreamSource.stream.send(
            sampleBuffer,
            discontinuity: [],
            hostTimeInNanoseconds: UInt64(CMTimeGetSeconds(pts) * Double(NSEC_PER_SEC))
        )
    }

    /// Pre-draws a calm `#07090c` standby frame with Podium's signature 3 px teal-to-rose accent rule once.
    private static func makeStandbyPixelBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        ]
        var pb: CVPixelBuffer?
        guard CVPixelBufferCreate(
            kCFAllocatorDefault, width, height,
            kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb
        ) == kCVReturnSuccess, let pb else { return nil }

        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return pb }
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        let cs = CGColorSpaceCreateDeviceRGB()
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let cg = CGContext(data: base, width: width, height: height, bitsPerComponent: 8, bytesPerRow: bpr, space: cs, bitmapInfo: info) else {
            return pb
        }
        cg.setFillColor(red: 0.027, green: 0.035, blue: 0.047, alpha: 1.0)
        cg.fill(CGRect(x: 0, y: 0, width: width, height: height))

        // Subtle centered 3 px teal-to-rose bar so it reads cleanly as Podium standby, not a broken webcam.
        let barW = CGFloat(width) * 0.08
        let barH = max(2.0, CGFloat(height) / 360.0)
        let barRect = CGRect(x: (CGFloat(width) - barW) * 0.5, y: (CGFloat(height) - barH) * 0.5, width: barW, height: barH)
        if let grad = CGGradient(
            colorsSpace: cs,
            colors: [
                CGColor(srgbRed: 0.176, green: 0.831, blue: 0.749, alpha: 0.85),
                CGColor(srgbRed: 0.957, green: 0.247, blue: 0.498, alpha: 0.75),
            ] as CFArray,
            locations: [0, 1]
        ) {
            cg.saveGState()
            cg.clip(to: barRect)
            cg.drawLinearGradient(grad, start: CGPoint(x: barRect.minX, y: barRect.midY), end: CGPoint(x: barRect.maxX, y: barRect.midY), options: [])
            cg.restoreGState()
        }
        return pb
    }
}

// MARK: - Source Stream (Zoom / Webex / Teams reads this)

final class PodiumSourceStreamSource: NSObject, CMIOExtensionStreamSource {
    private(set) var stream: CMIOExtensionStream!
    let formats: [CMIOExtensionStreamFormat]
    private weak var deviceSource: PodiumCameraDeviceSource?
    private let lock = OSAllocatedUnfairLock(initialState: 0)

    var activeFormatIndex: Int {
        get { lock.withLock { $0 } }
        set { lock.withLock { $0 = newValue } }
    }

    init(localizedName: String, streamID: UUID, formats: [CMIOExtensionStreamFormat], deviceSource: PodiumCameraDeviceSource) {
        self.formats = formats
        self.deviceSource = deviceSource
        super.init()
        stream = CMIOExtensionStream(
            localizedName: localizedName,
            streamID: streamID,
            direction: .source,
            clockType: .hostTime,
            source: self
        )
    }

    var availableProperties: Set<CMIOExtensionProperty> {
        [.streamActiveFormatIndex, .streamFrameDuration]
    }

    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let props = CMIOExtensionStreamProperties(dictionary: [:])
        if properties.contains(.streamActiveFormatIndex) {
            props.activeFormatIndex = activeFormatIndex
        }
        if properties.contains(.streamFrameDuration) {
            props.frameDuration = CMTime(value: 1, timescale: 24)
        }
        return props
    }

    func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {
        if let idx = streamProperties.activeFormatIndex, formats.indices.contains(idx) {
            activeFormatIndex = idx
        }
    }

    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool { true }

    func startStream() throws {
        deviceSource?.sourceClientChanged(delta: 1)
    }

    func stopStream() throws {
        deviceSource?.sourceClientChanged(delta: -1)
    }
}

// MARK: - Sink Stream (Podium.app pushes IOSurface-backed frames here)

final class PodiumSinkStreamSource: NSObject, CMIOExtensionStreamSource {
    private(set) var stream: CMIOExtensionStream!
    let formats: [CMIOExtensionStreamFormat]
    private weak var deviceSource: PodiumCameraDeviceSource?
    private let stateLock = OSAllocatedUnfairLock(initialState: SinkState())

    private struct SinkState {
        var activeFormatIndex: Int = 0
        var streaming = false
        var activeClient: CMIOExtensionClient?
    }

    init(localizedName: String, streamID: UUID, formats: [CMIOExtensionStreamFormat], deviceSource: PodiumCameraDeviceSource) {
        self.formats = formats
        self.deviceSource = deviceSource
        super.init()
        stream = CMIOExtensionStream(
            localizedName: localizedName,
            streamID: streamID,
            direction: .sink,
            clockType: .hostTime,
            source: self
        )
    }

    var availableProperties: Set<CMIOExtensionProperty> {
        [.streamActiveFormatIndex, .streamFrameDuration, .streamSinkBufferQueueSize, .streamSinkBuffersRequiredForStartup]
    }

    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let props = CMIOExtensionStreamProperties(dictionary: [:])
        if properties.contains(.streamActiveFormatIndex) {
            props.activeFormatIndex = stateLock.withLock { $0.activeFormatIndex }
        }
        if properties.contains(.streamFrameDuration) {
            props.frameDuration = CMTime(value: 1, timescale: 24)
        }
        if properties.contains(.streamSinkBufferQueueSize) {
            props.sinkBufferQueueSize = 2
        }
        if properties.contains(.streamSinkBuffersRequiredForStartup) {
            props.sinkBuffersRequiredForStartup = 1
        }
        return props
    }

    func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {
        if let idx = streamProperties.activeFormatIndex, formats.indices.contains(idx) {
            stateLock.withLock { $0.activeFormatIndex = idx }
        }
    }

    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool {
        stateLock.withLock { $0.activeClient = client }
        return true
    }

    func startStream() throws {
        let client = stateLock.withLock { state -> CMIOExtensionClient? in
            state.streaming = true
            return state.activeClient
        }
        if let client {
            consumeNext(from: client)
        }
    }

    func stopStream() throws {
        stateLock.withLock { state in
            state.streaming = false
            state.activeClient = nil
        }
    }

    private func consumeNext(from client: CMIOExtensionClient) {
        guard stateLock.withLock({ $0.streaming }) else { return }
        stream.consumeSampleBuffer(from: client) { [weak self] sampleBuffer, seq, _, _, error in
            guard let self else { return }
            if error != nil { return }
            if let sampleBuffer {
                self.deviceSource?.forwardSinkSample(sampleBuffer)
                let output = CMIOExtensionScheduledOutput(sequenceNumber: seq, hostTimeInNanoseconds: DispatchTime.now().uptimeNanoseconds)
                self.stream.notifyScheduledOutputChanged(output)
            }
            if self.stateLock.withLock({ $0.streaming }) {
                self.consumeNext(from: client)
            }
        }
    }
}

// MARK: - Provider & Entry Point

final class PodiumCameraProviderSource: NSObject, CMIOExtensionProviderSource {
    private(set) var provider: CMIOExtensionProvider!
    private let deviceSource: PodiumCameraDeviceSource

    init(clientQueue: DispatchQueue?) {
        deviceSource = PodiumCameraDeviceSource(localizedName: ExtConst.deviceName)
        super.init()
        provider = CMIOExtensionProvider(source: self, clientQueue: clientQueue)
        do {
            try provider.addDevice(deviceSource.device)
        } catch {
            logger.error("Failed to register Podium Camera device: \(error.localizedDescription, privacy: .public)")
        }
    }

    func connect(to client: CMIOExtensionClient) throws {}
    func disconnect(from client: CMIOExtensionClient) {}

    var availableProperties: Set<CMIOExtensionProperty> { [.providerManufacturer] }

    func providerProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionProviderProperties {
        let props = CMIOExtensionProviderProperties(dictionary: [:])
        if properties.contains(.providerManufacturer) {
            props.manufacturer = ExtConst.manufacturer
        }
        return props
    }

    func setProviderProperties(_ providerProperties: CMIOExtensionProviderProperties) throws {}
}

let providerSource = PodiumCameraProviderSource(clientQueue: nil)
CMIOExtensionProvider.startService(provider: providerSource.provider)
CFRunLoopRun()
