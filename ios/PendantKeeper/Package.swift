// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PendantKeeper",
    platforms: [.macOS(.v13)],
    dependencies: [.package(path: "../PendantCore")],
    targets: [
        .target(
            name: "PendantKeeper",
            dependencies: [.product(name: "PendantCore", package: "PendantCore")],
            path: "App",
            exclude: ["InactiveBluetooth.swift", "Info.plist", "Info-Provisioning.plist", "PendantKeeperApp.swift", "StorageTrial.swift"]
        ),
        .testTarget(
            name: "PendantKeeperTests",
            dependencies: ["PendantKeeper", .product(name: "PendantCore", package: "PendantCore")],
            path: "Tests"
        ),
    ]
)
