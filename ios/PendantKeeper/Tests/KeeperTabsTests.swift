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

    /// Review round 1 of PR #60, F9: switching the Pendant tab removes the screen not shown, as switching tabs did
    /// (its tasks stop, `onDisappear` runs), and a full backup's iCloud download is held outside the screen, so it
    /// resumes when Archive is shown again rather than being dropped.
    func testAnArchiveDownloadSurvivesSwitchingToSync() throws {
        let tabs = try code("KeeperTabs.swift")
        XCTAssertTrue(tabs.contains("switch selection.section {\n            case .sync: SyncTab()\n            case .archive: ArchiveTab()"))
        let offload = try code("StorageOffloadViews.swift")
        XCTAssertTrue(offload.contains("@State private var download = StorageOffloadDownloadRequest.shared"))
        XCTAssertTrue(offload.contains("nonmutating set { download.active = newValue }"))
        XCTAssertEqual(occurrences(of: "@State private var downloading", in: offload), 0)
        XCTAssertTrue(offload.contains(".task(id: downloading) {"))
    }

    /// Review round 1 of PR #60, Gemini G5: the Sync | Archive switch is drawn by each screen's root, so a page
    /// pushed inside Sync or Archive never shows it.
    func testThePendantSwitchShowsOnEachRootOnly() throws {
        let tabs = try code("KeeperTabs.swift")
        XCTAssertEqual(occurrences(of: ".safeAreaInset", in: tabs), 0)
        XCTAssertTrue(tabs.contains(".environment(selection)"))
        let views = try code("KeeperViews.swift")
        let inset = ".safeAreaInset(edge: .top, spacing: 0) { PendantSectionPicker() }"
        XCTAssertEqual(occurrences(of: inset, in: views), 2)
        for title in [".navigationTitle(KeeperAppName.display)", ".navigationTitle(\"Archive\")"] {
            let root = try XCTUnwrap(views.range(of: title), title)
            let next = try XCTUnwrap(views.range(of: inset, range: root.upperBound..<views.endIndex), title)
            XCTAssertEqual(views[root.upperBound..<next.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines), "",
                           title)
        }
    }

    /// Today's notes point to the Pendant tab, where Sync now lives.
    func testTodayPointsToPendantSync() {
        XCTAssertTrue(TodayPullToSync.unavailableNote.contains("Pendant › Sync"))
        XCTAssertTrue(TodayPullToSync.choosePendantNote.contains("Pendant › Sync"))
    }
}
