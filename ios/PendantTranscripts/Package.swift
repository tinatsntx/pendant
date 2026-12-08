// swift-tools-version: 6.0
import PackageDescription

// Set to [] to compile out the Apple speech model download in both libraries and their tests.
let speechAssetSettings: [SwiftSetting] = [.define("PENDANT_ALLOW_SPEECH_ASSET_INSTALL")]

let package = Package(
    name: "PendantTranscripts",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "PendantTranscripts", targets: ["PendantTranscripts"]),
        .library(name: "PendantTranscriptsUI", targets: ["PendantTranscriptsUI"]),
        // Pure, with no dependencies, so Linux tests can check what Today shows for a day.
        .library(name: "PendantTodayListing", targets: ["PendantTodayListing"]),
    ],
    targets: [
        .target(name: "PendantTranscripts", swiftSettings: speechAssetSettings),
        .target(name: "PendantTodayListing"),
        .target(name: "PendantTranscriptsUI", dependencies: ["PendantTranscripts", "PendantTodayListing"], swiftSettings: speechAssetSettings),
        .testTarget(name: "PendantTranscriptsTests", dependencies: ["PendantTranscripts", "PendantTranscriptsUI"],
                    swiftSettings: speechAssetSettings),
    ]
)
