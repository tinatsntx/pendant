// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PendantAudio",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "PendantAudio", targets: ["PendantAudio"]),
        .library(name: "PendantAudioUI", targets: ["PendantAudioUI"])
    ],
    dependencies: [.package(path: "../PendantCore")],
    targets: [
        .target(name: "PendantAudio", dependencies: ["PendantCore"]),
        .target(name: "PendantAudioUI", dependencies: ["PendantAudio", "PendantCore"]),
        .testTarget(name: "PendantAudioTests", dependencies: ["PendantAudio", "PendantAudioUI", "PendantCore"])
    ]
)
