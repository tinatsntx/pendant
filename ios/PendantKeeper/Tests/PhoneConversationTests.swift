import Foundation
import XCTest

final class PhoneConversationTests: XCTestCase {
    private func app(_ file: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("App/" + file), encoding: .utf8)
    }

    func testMeetingSetupHasWorkingDestinationsAndSeparateTVControls() throws {
        let today = try app("RecentConversations.swift")
        XCTAssertFalse(today.contains("ChatGPT & TV mode"))
        XCTAssertFalse(today.contains("Settings → Apple Intelligence & Siri → ChatGPT"))
        let guide = try app("MeetingSetup.swift")
        XCTAssertTrue(guide.contains("UIApplication.openSettingsURLString"))
        XCTAssertTrue(guide.contains("shortcuts://create-shortcut"))
        XCTAssertTrue(guide.contains("AppleOnDeviceProvider.systemAvailability()"))
        XCTAssertTrue(guide.contains("Set Up Extensions"))
        XCTAssertTrue(guide.contains("Set Keeper TV Mode"))
        XCTAssertTrue(guide.contains("Get Next Keeper Meeting"))
        XCTAssertTrue(guide.contains("Save Keeper Meeting Notes"))
        for forbidden in ["App-Prefs:", "prefs:", "run-shortcut", "UIPasteboard", "MeetingHandoff", "KeeperTranscripts"] {
            XCTAssertFalse(guide.contains(forbidden), forbidden)
        }
    }

    func testAnOpenConversationFollowsItsPassageAsEarlierClipsArrive() throws {
        let screen = try app("RecentConversations.swift")
        XCTAssertTrue(screen.contains("MeetingRoute(day: row.day, anchor: anchor)"))
        XCTAssertTrue(screen.contains("$0.notes != nil && $0.passages.contains { $0.anchor == route.anchor }"))
    }

    func testPhoneCanProcessNewSpeechWithoutAChargerOrAnOpenTab() throws {
        let app = try app("PendantKeeperApp.swift")
        let automation = try self.app("KeeperAutomation.swift")
        let worker = try self.app("KeeperAutoTranscription.swift")
        XCTAssertTrue(automation.contains("request.requiresExternalPower = false"))
        XCTAssertTrue(automation.contains("request.requiresNetworkConnectivity = false"))
        XCTAssertTrue(automation.contains("scheduler.register(forTaskWithIdentifier: recentID"))
        XCTAssertTrue(automation.contains("try await automation.onRecentProcessing("))
        XCTAssertTrue(automation.contains("try requestRecent()"))
        XCTAssertTrue(app.contains("automation.updateRecentWork("))
        XCTAssertTrue(automation.contains("background.begin(expiration:"))
        XCTAssertTrue(automation.contains("defer { background.end() }"))
        XCTAssertTrue(worker.contains("olderLimit:"))
        XCTAssertFalse(worker.contains("-4 * 3600"))
        XCTAssertTrue(automation.contains("try await cards.run(until:"))
        XCTAssertTrue(automation.contains("try await todos.run(until:"))
        for file in ["Info.plist", "Info-Provisioning.plist", "Info-iCloud.plist"] {
            let data = Data(try self.app(file).utf8)
            let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            let ids = try XCTUnwrap(plist?["BGTaskSchedulerPermittedIdentifiers"] as? [String])
            XCTAssertTrue(ids.contains("com.tinatsntx.pendantkeeper.recent"), file)
        }
    }
}
