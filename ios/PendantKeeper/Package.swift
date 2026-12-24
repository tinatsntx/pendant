// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PendantKeeper",
    // macOS 15 matches PendantTranscripts, whose pure PendantTodayListing the tests check.
    platforms: [.macOS(.v15)],
    dependencies: [.package(path: "../PendantCore"), .package(path: "../PendantTranscripts")],
    targets: [
        .target(
            name: "PendantKeeper",
            dependencies: [.product(name: "PendantCore", package: "PendantCore")],
            path: "App",
            exclude: ["AboutView.swift", "DiagnosticsView.swift", "Info.plist", "Info-Provisioning.plist", "KeeperViews.swift", "KeeperBluetooth.swift", "KeeperAutomation.swift",
                      "PendantKeeperApp.swift", "RecordingsTab.swift", "RecentConversations.swift", "StorageTrial.swift",
                      "Info-iCloud.plist", "PendantKeeper-iCloud.entitlements",
                      "AISettingsView.swift", "AIServices.swift",
                      "KeeperHandoff.swift", "HandoffViews.swift", "PauseViews.swift", "KeeperShortcuts.swift", "KeeperRetrieval.swift",
                      "KeeperAsk.swift", "AskViews.swift", "AskDictation.swift", "KeeperTodos.swift",
                      "RemindersViews.swift", "RemindersSheets.swift", "KeeperRecaps.swift",
                      "RecapsViews.swift", "RecapsSheets.swift", "KeeperRecapAlerts.swift",
                      "KeeperHistory.swift", "HistoryViews.swift", "HistoryAudioViews.swift"]
        ),
        .testTarget(
            name: "PendantKeeperTests",
            dependencies: ["PendantKeeper", .product(name: "PendantCore", package: "PendantCore"),
                           .product(name: "PendantTodayListing", package: "PendantTranscripts")],
            path: "Tests"
        ),
    ]
)
