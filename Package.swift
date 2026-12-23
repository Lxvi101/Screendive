// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Screendive",
    platforms: [.macOS(.v15)],
    dependencies: [// FluidAudio 0.18.8, speech recognition and voice detection only.
        .package(path: "Vendor/FluidAudio", traits: [])],
    targets: [
        .target(name: "Core", dependencies: [.product(name: "FluidAudio", package: "FluidAudio")]),
        .executableTarget(name: "Screendive", dependencies: ["Core"]),
        .testTarget(name: "CoreTests", dependencies: ["Core"]),
    ],
    swiftLanguageModes: [.v5]
)
