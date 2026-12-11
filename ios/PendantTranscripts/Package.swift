// swift-tools-version: 6.0
import PackageDescription

// Set to [] to compile out the Apple speech model download in both libraries and their tests.
let speechAssetSettings: [SwiftSetting] = [.define("PENDANT_ALLOW_SPEECH_ASSET_INSTALL")]

let package = Package(
    name: "PendantTranscripts",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        // PendantConversations ships inside the PendantTranscripts product, so the app reaches it through
        // the product it already links and the Xcode project needs no change (Phase 2a).
        .library(name: "PendantTranscripts", targets: ["PendantTranscripts", "PendantConversations"]),
        .library(name: "PendantTranscriptsUI", targets: ["PendantTranscriptsUI"]),
        // Pure, with no dependencies, so Linux tests can check what Today shows for a day.
        .library(name: "PendantTodayListing", targets: ["PendantTodayListing"]),
        .library(name: "PendantConversations", targets: ["PendantConversations"]),
    ],
    // For PendantConversations only: the model layer (on-device provider, Private marks). PendantModels
    // depends on no other package and holds no network code (docs/keeper-ai-design.md §4.1, §5.4).
    dependencies: [.package(path: "../PendantAssistant")],
    targets: [
        .target(name: "PendantTranscripts", swiftSettings: speechAssetSettings),
        .target(name: "PendantTodayListing"),
        // Today's conversation cards (Phase 2b) read through PendantConversations' read API only.
        .target(name: "PendantTranscriptsUI", dependencies: ["PendantTranscripts", "PendantTodayListing", "PendantConversations"],
                swiftSettings: speechAssetSettings),
        // Phase 2a conversation cards: segmentation, the rebuildable Assistant Cache store and the charge run.
        // It reads TranscriptStore's read API only and writes nothing but Assistant Cache.
        .target(name: "PendantConversations", dependencies: [
            "PendantTranscripts", .product(name: "PendantModels", package: "PendantAssistant"),
        ]),
        .testTarget(name: "PendantTranscriptsTests", dependencies: [
            "PendantTranscripts", "PendantTranscriptsUI", "PendantConversations", "PendantTodayListing",
            .product(name: "PendantModels", package: "PendantAssistant"),
            .product(name: "PendantModelsTesting", package: "PendantAssistant"),
            // Phase 3a: retrieval run end to end over a real store and FTS5 index.
            .product(name: "PendantAssistant", package: "PendantAssistant"),
        ], swiftSettings: speechAssetSettings),
    ]
)
