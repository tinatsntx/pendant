import Foundation
import XCTest

/// Regression guards on the Reminders tab (phase 4a-2), whose SwiftUI files cannot be compiled or run on Linux.
/// They read the source and fail if the tab gains a copy, share, drag, text-selection, context-menu or link path on
/// to-do text or excerpts (#32 is off), reaches the network, Apple Reminders (EventKit) or notifications, draws
/// to-do text as Markdown, stops playing a source through the shared recording view, or starts polling.
final class RemindersSourceGuardTests: XCTestCase {
    private static let views = ["RemindersViews.swift", "RemindersSheets.swift"]

    private func source(_ name: String) throws -> String {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("App").appendingPathComponent(name)
        return try String(contentsOf: app, encoding: .utf8).replacingOccurrences(of: "\r\n", with: "\n")
    }

    private func code(_ name: String) throws -> String { AskSourceGuardTests.strip(try source(name)) }

    private func occurrences(of needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }

    /// No copy, share, drag, text selection, context menu, link out or network path, as for Ask's screens.
    func testTheRemindersScreensHaveNoCopyShareOrNetworkPath() throws {
        for name in Self.views {
            XCTAssertEqual(AskSourceGuardTests.forbidden(in: try code(name)), [], name)
        }
    }

    /// No Apple Reminders (decision 6 waits for phase 6b), no notification, no background task, no store or
    /// conversation module of its own: the to-dos are reached only through `KeeperTodos`.
    func testNoEventKitNotificationsOrStoreOfTheirOwn() throws {
        for name in Self.views {
            let text = try code(name)
            for forbidden in ["EventKit", "EKEventStore", "EKReminder", "NSReminders", "UNUserNotification", "UserNotifications",
                              "BGTaskScheduler", "PendantAssistantStore", "AssistantStore(", "PendantConversations", "TodoGenerator",
                              "NSLog", "print(", "Logger("] {
                XCTAssertFalse(text.contains(forbidden), "\(name) names \(forbidden)")
            }
            let imports = text.components(separatedBy: "\n").filter { $0.hasPrefix("import ") }
            XCTAssertEqual(Set(imports).subtracting(["import Foundation", "import Observation", "import PendantAssistant",
                                                     "import PendantModels", "import SwiftUI", "import UIKit"]), [], name)
        }
        // No usage string for Reminders in any Info.plist.
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("App")
        for plist in ["Info.plist", "Info-Provisioning.plist", "Info-iCloud.plist"] {
            let text = try String(contentsOf: app.appendingPathComponent(plist), encoding: .utf8)
            XCTAssertFalse(text.contains("NSReminders"), plist)
        }
    }

    /// To-do text, list names and excerpts are drawn verbatim, never as Markdown.
    func testToDoTextIsDrawnVerbatim() throws {
        let views = try code("RemindersViews.swift")
        XCTAssertTrue(views.contains("Text(verbatim: todo.text)"))
        XCTAssertTrue(views.contains("Text(verbatim: list.name)"))
        XCTAssertFalse(views.contains("Text(todo.text)"))
        let sheets = try code("RemindersSheets.swift")
        XCTAssertTrue(sheets.contains("Text(verbatim: \"\\u{201C}\\(quote)\\u{201D}\")"))
        XCTAssertFalse(sheets.contains("Text(quote)"))
        for text in [views, sheets] {
            XCTAssertFalse(text.contains("AttributedString(markdown"))
            XCTAssertFalse(text.contains("LocalizedStringKey(todo"))
        }
    }

    /// The one editable view of to-do text has no edit menu, refuses copy and cut, can't be dragged, and has Writing
    /// Tools off.
    func testTheEditorIsNeverAWayOut() throws {
        let sheets = try code("RemindersSheets.swift")
        XCTAssertEqual(occurrences(of: "RemindersTextEditor(text: $text)", in: sheets), 1)
        XCTAssertTrue(sheets.contains("editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {\n            UIMenu(children: [])\n        }"))
        XCTAssertTrue(sheets.contains("view.textDragInteraction?.isEnabled = false"))
        XCTAssertTrue(sheets.contains("view.writingToolsBehavior = .none"))
        XCTAssertTrue(sheets.contains("view.dataDetectorTypes = []"))
        let allowed = section(sheets, from: "override func canPerformAction(", to: "\n        }\n")
        XCTAssertTrue(allowed.contains("return allowed.contains(action) && super.canPerformAction(action, withSender: sender)"))
        for refused in ["copy(_:)", "cut(_:)", "share", "lookup", "translate"] {
            XCTAssertFalse(allowed.contains(refused), "the editor allows \(refused)")
        }
        // The only other text field is New's, for text the owner types.
        XCTAssertEqual(occurrences(of: "TextField(", in: sheets), 2)
        XCTAssertTrue(sheets.contains("TextField(\"What needs doing?\", text: $text, axis: .vertical)"))
        XCTAssertTrue(sheets.contains("TextField(\"Name\", text: $name)"))
        XCTAssertEqual(occurrences(of: "TextField(", in: try code("RemindersViews.swift")), 0)
    }

    /// A source's play button opens `Destination.passage(recordingID:offset:)` through the recording view Today,
    /// Search and Ask's citations use (`KeeperPassageDestination`, which also brings back an offloaded recording),
    /// and the tab builds a passage's page only from `RemindersRoute.playing` (tested in PendantAssistant).
    func testSourcesPlayThroughTheSharedRecordingView() throws {
        let views = try code("RemindersViews.swift")
        XCTAssertTrue(views.contains("case let .passage(id, offset):\n                        KeeperPassageDestination(recordingID: id, offset: offset)"))
        XCTAssertEqual(occurrences(of: "path.append(", in: views), 1)
        XCTAssertTrue(views.contains("path.append(route)"))
        XCTAssertEqual(occurrences(of: ".passage(recordingID:", in: views), 0)
        let sheets = try code("RemindersSheets.swift")
        XCTAssertTrue(sheets.contains("play(row.route)\n                        dismiss()"))
        XCTAssertEqual(occurrences(of: ".passage(recordingID:", in: sheets), 0)
        XCTAssertEqual(occurrences(of: "RemindersRoute.playing", in: sheets), 0)
    }

    /// Source rows show their quote only as `RemindersSourceRow` allows under the current privacy revision; the
    /// board shows suggestions only from a read under the current revision; both read again as soon as a Private
    /// mark is asked for.
    func testPrivateMarksHideSuggestionsAndQuotesAtOnce() throws {
        let views = try code("RemindersViews.swift")
        XCTAssertTrue(views.contains("read.shown(revision: aiState.privacyRevision).map { RemindersBoard.make($0, today: today, filter: filter) }"))
        XCTAssertTrue(views.contains(".task(id: Reload(revision: service.revision, privacy: aiState.privacyRevision, active: scenePhase == .active))"))
        XCTAssertTrue(views.contains("if read.loaded(snapshot, token: token, revision: revision) {"))
        XCTAssertTrue(views.contains("try await todos.book.remindersSnapshot()"))
        let sheets = try code("RemindersSheets.swift")
        XCTAssertTrue(sheets.contains("} else if let rows = sources.shown(revision: privacyRevision) {"))
        XCTAssertTrue(sheets.contains(".task(id: privacyRevision) { await loadSources() }"))
        XCTAssertEqual(occurrences(of: "source.quote", in: sheets), 0)
        XCTAssertEqual(occurrences(of: ".quote", in: sheets), 1)
        XCTAssertTrue(sheets.contains("if let quote = row.quote {"))
    }

    /// The tab reads again after a charging run's to-do step, on appearing and in the foreground, and at a significant
    /// time change, with no polling loop.
    func testTheTabReloadsOnEventsNotATimer() throws {
        let views = try code("RemindersViews.swift")
        for polling in ["Task.sleep", "Timer", "while !Task.isCancelled"] {
            XCTAssertFalse(views.contains(polling), "the Reminders tab uses \(polling)")
        }
        XCTAssertTrue(views.contains("UIApplication.significantTimeChangeNotification"))
        XCTAssertTrue(views.contains("guard scenePhase == .active else { return }\n            await load()"))
        let automation = try code("KeeperAutomation.swift")
        let pull = section(automation, from: "private func pullTodos(", to: "\n    }\n")
        let step = offset(of: "await KeeperTodos.chargeStep(", in: pull)
        let reload = offset(of: "KeeperRemindersService.shared.changed()", in: pull)
        XCTAssertGreaterThan(reload, step)
        XCTAssertEqual(occurrences(of: "KeeperRemindersService.shared.changed()", in: automation), 1)
        // The badge never creates the store's file.
        XCTAssertTrue(views.contains("let exists = await Task.detached(priority: .utility) { KeeperTodos.storeExists() }.value\n        guard exists, let todos = await open() else {"))
        // The to-dos are opened in one place, through the adapter.
        XCTAssertEqual(occurrences(of: "KeeperTodos.open()", in: views), 1)
        XCTAssertEqual(occurrences(of: "KeeperTodos.open()", in: try code("RemindersSheets.swift")), 0)
        XCTAssertEqual(occurrences(of: "TodoBook(", in: views + (try code("RemindersSheets.swift"))), 0)
    }

    /// Deleting a to-do or a list asks first, and the list's confirmation says where its to-dos go; Keeper's own list
    /// offers no delete.
    func testDeletionsAskFirst() throws {
        let sheets = try code("RemindersSheets.swift")
        XCTAssertTrue(sheets.contains("Text(RemindersWording.deleteMessage(todo))"))
        XCTAssertTrue(sheets.contains("Text(RemindersWording.deleteListMessage(list, defaultList: defaultList))"))
        XCTAssertTrue(sheets.contains("if !list.isDefault {\n                                Button(\"Delete\", systemImage: \"trash\", role: .destructive) { deleting = list }"))
        XCTAssertTrue(sheets.contains("guard !list.isDefault, let todos = await service.open() else { return }"))
        XCTAssertEqual(occurrences(of: "apply(.delete,", in: sheets), 1)
        XCTAssertEqual(occurrences(of: "deleteList(", in: sheets), 1)
    }

    private func section(_ text: String, from start: String, to end: String,
                         file: StaticString = #filePath, line: UInt = #line) -> String {
        guard let lower = text.range(of: start) else {
            XCTFail("Missing \(start)", file: file, line: line)
            return ""
        }
        guard let upper = text.range(of: end, range: lower.upperBound..<text.endIndex) else {
            XCTFail("Missing \(end) after \(start)", file: file, line: line)
            return ""
        }
        return String(text[lower.lowerBound..<upper.lowerBound])
    }

    private func offset(of needle: String, in text: String, file: StaticString = #filePath, line: UInt = #line) -> Int {
        guard let range = text.range(of: needle) else {
            XCTFail("Missing \(needle)", file: file, line: line)
            return -1
        }
        return text.distance(from: text.startIndex, to: range.lowerBound)
    }
}
