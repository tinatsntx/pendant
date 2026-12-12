import Foundation
import XCTest
@testable import PendantKeeper

/// Keeper's tabs (parity plan §4, owner decision [A]): Today · Ask · Reminders · Recordings · Pendant, with the Sync
/// and Archive screens, unchanged, reachable from Pendant. Reminders joined in phase 4a-2.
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

    func testTheTabsAreTodayAskRemindersRecordingsPendant() {
        XCTAssertEqual(KeeperTab.allCases, [.today, .ask, .reminders, .recordings, .pendant])
        XCTAssertEqual(KeeperTab.allCases.map(\.title), ["Today", "Ask", "Reminders", "Recordings", "Pendant"])
        // Every tab has its own symbol; Reminders' is a checklist.
        XCTAssertEqual(Set(KeeperTab.allCases.map(\.systemImage)).count, KeeperTab.allCases.count)
        XCTAssertEqual(KeeperTab.reminders.systemImage, "checklist")
        XCTAssertEqual(PendantTabSection.allCases, [.sync, .archive])
        XCTAssertEqual(PendantTabSection.allCases.map(\.title), ["Sync", "Archive"])
    }

    func testSyncAndArchiveAreReachableFromPendant() throws {
        let app = try code("PendantKeeperApp.swift")
        XCTAssertTrue(app.contains("ForEach(KeeperTab.allCases, id: \\.self)"))
        XCTAssertTrue(app.contains("case .today: KeeperLibraryTab(section: .today)"))
        XCTAssertTrue(app.contains("case .ask: AskTab()"))
        XCTAssertTrue(app.contains("case .reminders: RemindersTab()"))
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
    /// pushed inside Sync or Archive never shows it. Mac verify of c87a9b2: it is the first section of each root's
    /// list, not a top safe-area inset inside the navigation stack, which smeared the large title above it.
    func testThePendantSwitchShowsOnEachRootOnly() throws {
        let tabs = try code("KeeperTabs.swift")
        XCTAssertEqual(occurrences(of: ".safeAreaInset", in: tabs), 0)
        XCTAssertTrue(tabs.contains(".environment(selection)"))
        // The switch is a list section of its own, never an inset or bar over the stack.
        XCTAssertTrue(tabs.contains("Section {\n            PendantSectionPicker()\n"))
        XCTAssertEqual(occurrences(of: "PendantSectionPicker()", in: tabs), 1)
        XCTAssertEqual(occurrences(of: ".background(.bar)", in: tabs), 0)
        let views = try code("KeeperViews.swift")
        XCTAssertEqual(occurrences(of: ".safeAreaInset", in: views), 0)
        XCTAssertEqual(occurrences(of: "PendantSectionPicker()", in: views), 0)
        // Each root's list starts with it, so it scrolls under that root's large title and pushed pages never show it.
        let first = "NavigationStack {\n            List {\n                PendantSectionPickerSection()\n"
        XCTAssertEqual(occurrences(of: "PendantSectionPickerSection()", in: views), 2)
        XCTAssertEqual(occurrences(of: first, in: views), 2)
        for (root, title) in [("struct SyncTab: View {", ".navigationTitle(KeeperAppName.display)"),
                              ("struct ArchiveTab: View {", ".navigationTitle(\"Archive\")")] {
            let start = try XCTUnwrap(views.range(of: root), root)
            let stack = try XCTUnwrap(views.range(of: first, range: start.upperBound..<views.endIndex), root)
            let named = try XCTUnwrap(views.range(of: title, range: start.upperBound..<views.endIndex), title)
            XCTAssertLessThan(stack.lowerBound, named.lowerBound, root)
        }
    }

    /// Phase 4a-2: the Reminders tab's badge counts the suggestions waiting for a decision and hides at zero; it is
    /// read once the library is open, in the foreground, and again after a change or a Private mark, never polled.
    func testTheRemindersTabHasItsBadge() throws {
        let app = try code("PendantKeeperApp.swift")
        XCTAssertTrue(app.contains(".badge(tab == .reminders ? reminders.badge : 0)"))
        XCTAssertTrue(app.contains(".environment(delegate.reminders)"))
        XCTAssertTrue(app.contains("let reminders = KeeperRemindersService.shared"))
        XCTAssertTrue(app.contains("guard scenePhase == .active, automation.media != nil else { return }\n            await reminders.refreshBadge()"))
        XCTAssertEqual(occurrences(of: "Task.sleep", in: app), 0)
    }

    /// Today's notes point to the Pendant tab, where Sync now lives.
    func testTodayPointsToPendantSync() {
        XCTAssertTrue(TodayPullToSync.unavailableNote.contains("Pendant › Sync"))
        XCTAssertTrue(TodayPullToSync.choosePendantNote.contains("Pendant › Sync"))
    }
}
