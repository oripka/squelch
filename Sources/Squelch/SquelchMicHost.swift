import SquelchCore

/// Standalone Virtual Privacy Microphone controller for Squelch (`Squelch Mic`),
/// backed directly by `SquelchCore.VirtualMicHost`.
typealias SquelchMicHost = VirtualMicHost

extension VirtualMicHost {
    static let shared = VirtualMicHost(
        identity: .squelch,
        defaultsPrefix: "squelch.mic",
        defaultPassthroughWhenOff: true,
        autoStartOnInit: true
    )
}
