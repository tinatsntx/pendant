// swift-tools-version: 6.0
import PackageDescription

// Phases 1a and 1b of docs/keeper-ai-design.md: the model layer and its network adapters.
// PendantModels must never depend on PendantCore or PendantAudio (§5.4). A source test enforces it.
// PendantModels holds no network code. Every networking reference is in Sources/PendantModels/Transport,
// built as its own module, PendantModelsTransport, so the app's linkage check can tell it apart (§4.1).
// A build without the network flag compiles that module empty: see KEEPER_AI_NETWORK_DISABLED in
// Transport/README.md. The PendantAssistant target (retrieval, Ask, suggestions, translation cache)
// arrives with phases 2-4.
let package = Package(
    name: "PendantAssistant",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "PendantModels", targets: ["PendantModels"]),
        .library(name: "PendantModelsTransport", targets: ["PendantModelsTransport"]),
        .library(name: "PendantModelsTesting", targets: ["PendantModelsTesting"]),
    ],
    targets: [
        .target(name: "PendantModels", exclude: ["Transport"], resources: [.copy("Resources/providers.default.json")]),
        .target(name: "PendantModelsTransport", dependencies: ["PendantModels"], path: "Sources/PendantModels/Transport",
                exclude: ["README.md"]),
        .target(name: "PendantModelsTesting", dependencies: ["PendantModels"]),
        .testTarget(name: "PendantModelsTests", dependencies: ["PendantModels", "PendantModelsTesting"]),
        .testTarget(name: "PendantModelsTransportTests",
                    dependencies: ["PendantModels", "PendantModelsTransport", "PendantModelsTesting"],
                    resources: [.copy("Fixtures")]),
    ]
)
