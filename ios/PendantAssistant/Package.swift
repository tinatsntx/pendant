// swift-tools-version: 6.0
import PackageDescription

// Phase 1a of docs/keeper-ai-design.md: the offline model layer.
// PendantModels must never depend on PendantCore or PendantAudio (§5.4). A source test enforces it.
// The PendantAssistant target (retrieval, Ask, suggestions, translation cache) arrives with phases 2-4.
let package = Package(
    name: "PendantAssistant",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "PendantModels", targets: ["PendantModels"]),
        .library(name: "PendantModelsTesting", targets: ["PendantModelsTesting"]),
    ],
    targets: [
        .target(name: "PendantModels", resources: [.copy("Resources/providers.default.json")]),
        .target(name: "PendantModelsTesting", dependencies: ["PendantModels"]),
        .testTarget(name: "PendantModelsTests", dependencies: ["PendantModels", "PendantModelsTesting"]),
    ]
)
