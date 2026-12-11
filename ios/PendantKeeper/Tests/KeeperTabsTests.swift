import Foundation
import XCTest
@testable import PendantKeeper

/// Keeper's tabs (parity plan Phase 3, owner decision [A]): Today · Ask · Recordings · Pendant, with the Sync and
/// Archive screens, unchanged, reachable from Pendant.
final class KeeperTabsTests: XCTestCase {
    private func code(_ name: String) throws -> String {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("App").appendingPathComponent(name)
        return try String(contentsOf: app, encoding: .utf8).replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n").map { line in
                line.range(of: "//").map { String(line[..<$0.lowerBound]) } ?? line
            }.joined(separator: "\n")
    }

    private func occurrences(of needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }

    func testTheTabsAreTodayAskRecordingsPendant() {
        XCTAssertEqual(KeeperTab.allCases, [.today, .ask, .recordings, .pendant])
        XCTAssertEqual(KeeperTab.allCases.map(\.title), ["Today", "Ask", "Recordings", "Pendant"])
        XCTAssertEqual(Set(KeeperTab.allCases.map(\.systemImage)).count, KeeperTab.allCases.count)
        XCTAssertEqual(PendantTabSection.allCases, [.sync, .archive])
        XCTAssertEqual(PendantTabSection.allCases.map(\.title), ["Sync", "Archive"])
    }

    func testSyncAndArchiveAreReachableFromPendant() throws {
        let app = try code("PendantKeeperApp.swift")
        XCTAssertTrue(app.contains("ForEach(KeeperTab.allCases, id: \\.self)"))
        XCTAssertTrue(app.contains("case .today: KeeperLibraryTab(section: .today)"))
        XCTAssertTrue(app.contains("case .ask: AskTab()"))
        XCTAssertTrue(app.contains("case .recordings: KeeperLibraryTab(section: .recordings)"))
        XCTAssertTrue(app.contains("case .pendant: PendantTab()"))
        // Sync and Archive are no longer tabs of their own: only the Pendant tab shows them.
        XCTAssertEqual(occurrences(of: "SyncTab()", in: app), 0)
        XCTAssertEqual(occurrences(of: "ArchiveTab()", in: app), 0)
        let tabs = try code("KeeperTabs.swift")
        XCTAssertTrue(tabs.contains("case .sync: SyncTab()"))
        XCTAssertTrue(tabs.contains("case .archive: ArchiveTab()"))
        // The screens themselves are the ones the Sync and Archive tabs showed.
        let views = try code("KeeperViews.swift")
        XCTAssertEqual(occurrences(of: "struct SyncTab: View {", in: views), 1)
        XCTAssertEqual(occurrences(of: "struct ArchiveTab: View {", in: views), 1)
    }

    /// Today's notes point to the Pendant tab, where Sync now lives.
    func testTodayPointsToPendantSync() {
        XCTAssertTrue(TodayPullToSync.unavailableNote.contains("Pendant › Sync"))
        XCTAssertTrue(TodayPullToSync.choosePendantNote.contains("Pendant › Sync"))
    }
}
