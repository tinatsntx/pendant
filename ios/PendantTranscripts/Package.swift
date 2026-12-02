// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PendantTranscripts",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "PendantTranscripts", targets: ["PendantTranscripts"]),
        .library(name: "PendantTranscriptsUI", targets: ["PendantTranscriptsUI"]),
    ],
    targets: [
        .target(name: "PendantTranscripts"),
        .target(name: "PendantTranscriptsUI", dependencies: ["PendantTranscripts"]),
        .testTarget(name: "PendantTranscriptsTests", dependencies: ["PendantTranscripts", "PendantTranscriptsUI"]),
    ]
)
