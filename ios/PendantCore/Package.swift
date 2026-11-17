// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PendantCore",
    platforms: [.iOS(.v18), .macOS(.v13)],
    products: [.library(name: "PendantCore", targets: ["PendantCore"])],
    targets: [
        .target(name: "PendantFileProtection"),
        .target(name: "PendantCore", dependencies: [
            .target(name: "PendantFileProtection", condition: .when(platforms: [.iOS]))
        ]),
        .testTarget(name: "PendantCoreTests", dependencies: ["PendantCore"],
                    resources: [.copy("Fixtures")])
    ]
)
