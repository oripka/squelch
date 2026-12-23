import CoreMediaIO
import Foundation

/// App-specific identifiers for the shared virtual camera and virtual microphone stack,
/// allowing Squelch (standalone) and Podium (integrated) to coexist on the same Mac without collisions.
public struct SquelchIdentity: Sendable, Equatable {
    public let appName: String
    public let appBundleID: String
    public let teamID: String

    // Virtual Camera (CoreMediaIO System Extension)
    public let cameraExtensionBundleID: String
    public let cameraDeviceName: String
    public let cameraLegacyDeviceID: String
    public let cameraDeviceUUIDString: String
    public let cameraActiveClientsSelector: CMIOObjectPropertySelector

    // Virtual Microphone (CoreAudio HAL AudioServerPlugIn)
    public let micDriverBundleName: String
    public let micDriverInstallPath: String
    public let micDeviceUID: String
    public let micDeviceName: String

    public init(
        appName: String,
        appBundleID: String,
        teamID: String,
        cameraExtensionBundleID: String,
        cameraDeviceName: String,
        cameraLegacyDeviceID: String,
        cameraDeviceUUIDString: String,
        cameraActiveClientsSelector: CMIOObjectPropertySelector = 0x7063_6C69,
        micDriverBundleName: String,
        micDriverInstallPath: String,
        micDeviceUID: String,
        micDeviceName: String
    ) {
        self.appName = appName
        self.appBundleID = appBundleID
        self.teamID = teamID
        self.cameraExtensionBundleID = cameraExtensionBundleID
        self.cameraDeviceName = cameraDeviceName
        self.cameraLegacyDeviceID = cameraLegacyDeviceID
        self.cameraDeviceUUIDString = cameraDeviceUUIDString
        self.cameraActiveClientsSelector = cameraActiveClientsSelector
        self.micDriverBundleName = micDriverBundleName
        self.micDriverInstallPath = micDriverInstallPath
        self.micDeviceUID = micDeviceUID
        self.micDeviceName = micDeviceName
    }

    /// Standalone Squelch identity (`ripka.tech/squelch`).
    public static let squelch = SquelchIdentity(
        appName: "Squelch",
        appBundleID: "tech.ripka.squelch",
        teamID: "6CZJ34HW62",
        cameraExtensionBundleID: "tech.ripka.squelch.cameraextension",
        cameraDeviceName: "Squelch Camera",
        cameraLegacyDeviceID: "tech.ripka.squelch.virtualcamera",
        cameraDeviceUUIDString: "9A3E7C20-4D61-4B8F-A219-5C8E3F1A7B64",
        micDriverBundleName: "SquelchMic.driver",
        micDriverInstallPath: "/Library/Audio/Plug-Ins/HAL/SquelchMic.driver",
        micDeviceUID: "tech.ripka.squelch.mic.device",
        micDeviceName: "Squelch Mic"
    )

    /// Integrated Podium identity (`de.oripka.podium`).
    public static let podium = SquelchIdentity(
        appName: "Podium",
        appBundleID: "de.oripka.podium",
        teamID: "6CZJ34HW62",
        cameraExtensionBundleID: "de.oripka.podium.cameraextension",
        cameraDeviceName: "Podium Camera",
        cameraLegacyDeviceID: "de.oripka.podium.virtualcamera",
        cameraDeviceUUIDString: "7E4C9A10-5B82-4D3E-9F14-2A6C8B0E1D42",
        micDriverBundleName: "PodiumMic.driver",
        micDriverInstallPath: "/Library/Audio/Plug-Ins/HAL/PodiumMic.driver",
        micDeviceUID: "de.oripka.podium.mic.device",
        micDeviceName: "Podium Mic"
    )
}
