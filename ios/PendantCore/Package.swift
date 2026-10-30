// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PendantCore",
    products: [.library(name: "PendantCore", targets: ["PendantCore"])],
    targets: [
        .target(name: "PendantCore"),
        .testTarget(name: "PendantCoreTests", dependencies: ["PendantCore"],
                    resources: [.copy("Fixtures")])
    ]
)
