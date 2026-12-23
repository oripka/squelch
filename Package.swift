// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Squelch",
    platforms: [.macOS(.v15)],
    products: [
        /// Shared anti-rPPG & audio-privacy DSP + virtual device engines, imported by both Squelch and Podium.
        .library(name: "SquelchCore", targets: ["SquelchCore"]),
        .executable(name: "Squelch", targets: ["Squelch"]),
        .executable(name: "SquelchCameraExtension", targets: ["SquelchCameraExtension"]),
    ],
    targets: [
        .target(
            name: "SquelchCore",
            path: "Sources/SquelchCore"
        ),
        .executableTarget(
            name: "Squelch",
            dependencies: ["SquelchCore"],
            path: "Sources/Squelch"
        ),
        .executableTarget(
            name: "SquelchCameraExtension",
            path: "Sources/SquelchCameraExtension"
        ),
        .testTarget(
            name: "SquelchTests",
            dependencies: ["SquelchCore"],
            path: "Tests/SquelchTests"
        ),
    ],
    swiftLanguageModes: [.v5]
)
