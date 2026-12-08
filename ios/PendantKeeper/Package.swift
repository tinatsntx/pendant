// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PendantKeeper",
    platforms: [.macOS(.v14)],
    dependencies: [.package(path: "../PendantCore")],
    targets: [
        .target(
            name: "PendantKeeper",
            dependencies: [.product(name: "PendantCore", package: "PendantCore")],
            path: "App",
            exclude: ["AboutView.swift", "DiagnosticsView.swift", "Info.plist", "Info-Provisioning.plist", "KeeperViews.swift", "KeeperBluetooth.swift", "KeeperAutomation.swift",
                      "PendantKeeperApp.swift", "RecordingsTab.swift", "StorageTrial.swift",
                      "Info-iCloud.plist", "PendantKeeper-iCloud.entitlements",
                      "AISettingsView.swift", "AIServices.swift",
                      "KeeperHandoff.swift", "HandoffViews.swift", "KeeperShortcuts.swift"]
        ),
        .testTarget(
            name: "PendantKeeperTests",
            dependencies: ["PendantKeeper", .product(name: "PendantCore", package: "PendantCore")],
            path: "Tests"
        ),
    ]
)
