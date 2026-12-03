// swift-tools-version: 6.2
// asrbench: run saved WAV files through a FluidAudio recognizer and write one JSON line per clip.
// It is a separate package so a benchmark never links, starts or touches the Flow app.
import PackageDescription

let package = Package(
    name: "asrbench",
    platforms: [.macOS("15.0")],
    dependencies: [
        // Same pin as Flow's Package.swift, so numbers describe the engine Flow ships.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.3"),
    ],
    targets: [
        .executableTarget(
            name: "asrbench",
            dependencies: [.product(name: "FluidAudio", package: "FluidAudio")],
            path: "Sources/asrbench"
        ),
    ],
    swiftLanguageModes: [.v5]
)
