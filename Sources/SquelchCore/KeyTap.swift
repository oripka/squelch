import CoreGraphics
import Foundation

/// Listen-only tap on key presses and releases in all apps. Needs Input Monitoring; `NSEvent` global monitors
/// stay silent with only that permission. Runs on its own thread, so a busy main thread cannot delay it.
final class KeyTap: @unchecked Sendable {
    typealias Handler = @Sendable (_ type: CGEventType, _ isRepeat: Bool, _ timestamp: Double) -> Void

    private let handler: Handler
    private var port: CFMachPort?
    private var runLoop: CFRunLoop?

    /// Nil when macOS refuses the tap, which means the permission is missing.
    init?(handler: @escaping Handler) {
        self.handler = handler
        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue) | CGEventMask(1 << CGEventType.keyUp.rawValue)
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly, eventsOfInterest: mask,
            callback: { _, type, event, info in
                if let info { Unmanaged<KeyTap>.fromOpaque(info).takeUnretainedValue().received(type, event) }
                return Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return nil }
        self.port = port

        let ready = DispatchSemaphore(value: 0)
        // The thread keeps `self` alive until `stop()` ends its run loop.
        let thread = Thread { [self] in
            runLoop = CFRunLoopGetCurrent()
            CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes)
            CGEvent.tapEnable(tap: port, enable: true)
            CFRunLoopPerformBlock(CFRunLoopGetCurrent(), CFRunLoopMode.commonModes.rawValue) { ready.signal() }
            CFRunLoopRun()
        }
        thread.name = "Squelch key tap"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
    }

    private func received(_ type: CGEventType, _ event: CGEvent) {
        switch type {
        case .keyDown, .keyUp:
            handler(type, event.getIntegerValueField(.keyboardEventAutorepeat) != 0, Double(event.timestamp) / 1e9)
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            // macOS switches slow taps off; without this every later key would go unsilenced.
            if let port { CGEvent.tapEnable(tap: port, enable: true) }
        default:
            break
        }
    }

    func stop() {
        guard let port else { return }
        CGEvent.tapEnable(tap: port, enable: false)
        CFMachPortInvalidate(port)
        if let runLoop { CFRunLoopStop(runLoop) }
        self.port = nil
    }
}
