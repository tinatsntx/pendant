// swift-tools-version: 6.0
import PackageDescription

// Phases 1a and 1b of docs/keeper-ai-design.md: the model layer and its network adapters.
// PendantModels must never depend on PendantCore or PendantAudio (§5.4). A source test enforces it.
// PendantModels holds no network code. Every networking reference is in Sources/PendantModels/Transport,
// built as its own module, PendantModelsTransport, so the app's linkage check can tell it apart (§4.1).
// A build without the network flag compiles that module empty: see KEEPER_AI_NETWORK_DISABLED in
// Transport/README.md. The PendantAssistant target holds what features build on the model layer: from
// phase 2b the hand-off composer and the Shortcuts handlers; retrieval, Ask and suggestions follow in
// phases 3-4. It depends on PendantModels only and holds no network code: hand-offs leave through
// another app, never through Keeper. PendantAssistantStore (phase 3b-1) is Ask's history,
// Assistant Library/assistant.sqlite3, on Apple platforms only (SQLite3); it ships inside the PendantAssistant
// product, so the Xcode project needs no change, and its tests run on macOS (transcripts-macos.yml).
// PendantHistory (parity plan phase 6a-1) reads `api_export.py` folders read-only and keeps imported Limitless
// history in its own folder, Limitless History/history.sqlite3 and audio/. It depends on PendantModels only, for
// the imported-history source type every outbound check refuses; it ships inside the PendantAssistant product too.
// Its folder reader and audio checks run on Linux as well; its store needs SQLite3 (Apple platforms).
let package = Package(
    name: "PendantAssistant",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "PendantModels", targets: ["PendantModels"]),
        .library(name: "PendantModelsTransport", targets: ["PendantModelsTransport"]),
        .library(name: "PendantModelsTesting", targets: ["PendantModelsTesting"]),
        .library(name: "PendantAssistant", targets: ["PendantAssistant", "PendantAssistantStore", "PendantHistory"]),
    ],
    targets: [
        .target(name: "PendantModels", exclude: ["Transport"], resources: [.copy("Resources/providers.default.json")]),
        .target(name: "PendantModelsTransport", dependencies: ["PendantModels"], path: "Sources/PendantModels/Transport",
                exclude: ["README.md"]),
        .target(name: "PendantModelsTesting", dependencies: ["PendantModels"]),
        .target(name: "PendantAssistant", dependencies: ["PendantModels"]),
        .target(name: "PendantAssistantStore", dependencies: ["PendantAssistant", "PendantModels"]),
        .target(name: "PendantHistory", dependencies: ["PendantModels"]),
        .testTarget(name: "PendantModelsTests", dependencies: ["PendantModels", "PendantModelsTesting"]),
        .testTarget(name: "PendantAssistantTests", dependencies: ["PendantAssistant", "PendantModels", "PendantModelsTesting"]),
        .testTarget(name: "PendantAssistantStoreTests", dependencies: ["PendantAssistantStore", "PendantAssistant", "PendantModels"]),
        .testTarget(name: "PendantHistoryTests", dependencies: ["PendantHistory", "PendantModels"]),
        .testTarget(name: "PendantModelsTransportTests",
                    dependencies: ["PendantModels", "PendantModelsTransport", "PendantModelsTesting", "PendantAssistant"],
                    resources: [.copy("Fixtures")]),
    ]
)
