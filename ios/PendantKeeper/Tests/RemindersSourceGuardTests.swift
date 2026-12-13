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
            // A string literal is a localized key, read as Markdown: never interpolate to-do, list or source text
            // into one (Gemini's review of PR #63, nit).
            for line in text.components(separatedBy: "\n") where line.contains("Text(\"") && line.contains("\\(") {
                for value in ["todo.", "list.", "quote", "row.", "name", ".text"] {
                    XCTAssertFalse(line.contains(value), "a localized Text interpolates \(value): \(line)")
                }
            }
        }
    }

    /// The one editable view of to-do text has no edit menu, refuses copy and cut, can't be dragged, and has Writing
    /// Tools off.
    func testTheEditorIsNeverAWayOut() throws {
        let sheets = try code("RemindersSheets.swift")
        XCTAssertEqual(occurrences(of: "RemindersTextEditor(", in: sheets), 1)
        XCTAssertEqual(occurrences(of: "RemindersTextEditor(text: $draft.text)", in: sheets), 1)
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
        XCTAssertTrue(views.contains(".task(id: Reload(revision: service.revision, privacy: aiState.privacyRevision, active: scenePhase == .active,"))
        XCTAssertTrue(views.contains("if read.loaded(snapshot, token: token, revision: revision) {"))
        let load = section(views, from: "private func load() async {", to: "\n    }\n")
        XCTAssertTrue(load.contains("let snapshot = try await todos.book.remindersSnapshot(refreshingIndex: KeeperTodos.refreshPrivacyIndex)"))
        XCTAssertLessThan(offset(of: "remindersSnapshot(refreshingIndex:", in: load), offset(of: "if read.loaded(snapshot, token: token, revision: revision) {", in: load))
        let sheets = try code("RemindersSheets.swift")
        XCTAssertTrue(sheets.contains("} else if let rows = sources.shown(revision: privacyRevision, hidden: hidden) {"))
        XCTAssertTrue(sheets.contains(".task(id: SourceReload(privacy: privacyRevision, revision: service.revision, sources: todo.sources, active: scenePhase == .active,\n                                   hidden: hidden, archive: sources.waitsForMarks ? automation.media?.refreshID ?? -1 : nil)) {\n                guard scenePhase == .active else { return }\n                await loadSources()\n            }"))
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
        let recent = section(automation, from: "private func processRecent(", to: "\n    }\n")
        XCTAssertGreaterThan(offset(of: "KeeperRemindersService.shared.changed()", in: recent),
                             offset(of: "try await todos.run(until: deadline, onlyDays: days)", in: recent))
        XCTAssertEqual(occurrences(of: "KeeperRemindersService.shared.changed()", in: automation), 2)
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
        XCTAssertTrue(sheets.contains("Text(RemindersWording.deleteListMessage(list, defaultList: currentDefault))"))
        // The confirmation names Keeper's own list as last read in the sheet, so after a rename made there too.
        XCTAssertTrue(sheets.contains("private var currentDefault: TodoList { shown.first(where: \\.isDefault) ?? defaultList }"))
        XCTAssertTrue(sheets.contains("if !list.isDefault {\n                                Button(\"Delete\", systemImage: \"trash\", role: .destructive) { deleting = list }"))
        XCTAssertTrue(sheets.contains("guard !list.isDefault, let todos = await service.open() else { return }"))
        XCTAssertEqual(occurrences(of: "apply(.delete,", in: sheets), 1)
        XCTAssertEqual(occurrences(of: "deleteList(", in: sheets), 1)
    }

    // MARK: Review round 1 of PR #63

    /// R1/R2: the list-name alert hands its request to its button, which passes it, and the name typed, to
    /// `saveName`. SwiftUI clears the alert's presentation (and with it `naming`) as the button's action returns,
    /// before the save's task runs, so a save that read `naming` itself found nil and did nothing.
    func testNamingAListSurvivesTheAlertClosing() throws {
        let sheets = try code("RemindersSheets.swift")
        let lists = section(sheets, from: "struct RemindersListsSheet: View {", to: "\n}\n")
        XCTAssertTrue(lists.contains("presenting: naming) { request in"))
        XCTAssertTrue(lists.contains("let typed = name\n                    Task { await saveName(request, name: typed) }"))
        let save = section(lists, from: "private func saveName(", to: "\n    }\n")
        XCTAssertTrue(save.hasPrefix("private func saveName(_ request: Naming, name: String) async {"))
        XCTAssertFalse(save.contains("guard let naming"))
        XCTAssertFalse(save.contains("self.naming"))
        // Nor the state's name in any form, such as `naming ?? request` (the Mac's mutation M10).
        XCTAssertNil(save.range(of: "\\bnaming\\b", options: .regularExpression), "saveName reads naming")
        XCTAssertEqual(occurrences(of: "saveName(", in: lists), 2)
    }

    /// R3: a row action's failure is kept apart from the tab's read problem, so the reload the action triggers
    /// doesn't clear it as soon as it shows.
    func testARowActionsFailureOutlivesTheReloadItTriggers() throws {
        let views = try code("RemindersViews.swift")
        let load = section(views, from: "private func load() async {", to: "\n    }\n")
        XCTAssertFalse(load.contains("problem = nil"))
        XCTAssertTrue(load.contains("problems.readSucceeded()"))
        XCTAssertFalse(load.contains("actionSucceeded"))
        let apply = section(views, from: "private func apply(_ action: RemindersAction, to todo: Todo) async {", to: "\n    }\n")
        XCTAssertTrue(apply.contains("problems.actionFailed(RemindersWording.couldNotSave)"))
        XCTAssertTrue(apply.contains("problems.actionSucceeded()"))
        XCTAssertEqual(occurrences(of: "@State private var problem:", in: views), 0)
    }

    /// R4: an open detail sheet reads its sources again after a change here or in a charging run and when Keeper
    /// comes back to the foreground, and shows them with their time only from the moment either happens until then.
    func testAnOpenDetailSheetReadsItsSourcesAgain() throws {
        let sheets = try code("RemindersSheets.swift")
        XCTAssertTrue(sheets.contains(".task(id: SourceReload(privacy: privacyRevision, revision: service.revision, sources: todo.sources, active: scenePhase == .active,"))
        XCTAssertTrue(sheets.contains(".onChange(of: service.revision) { sources.invalidate() }"))
        XCTAssertTrue(sheets.contains(".onChange(of: scenePhase) { _, phase in\n                if phase != .active { sources.invalidate() }"))
        XCTAssertEqual(occurrences(of: ".task(id: privacyRevision)", in: sheets), 0)
    }

    /// R6: the tab's rows never draw a source's quote; only the detail sheet does, from `TodoBook.sources(of:)` as
    /// `RemindersSourceRow` allows it.
    func testTheRowsNeverDrawAQuote() throws {
        let views = try code("RemindersViews.swift")
        XCTAssertEqual(occurrences(of: "quote", in: views), 0)
        XCTAssertEqual(occurrences(of: "sources.first", in: views), 1)
        XCTAssertTrue(views.contains("return \"Heard \" + first.date.formatted("))
    }

    /// R7: a source's play button sets the route, the sheet closes, and only its dismissal opens the recording.
    func testClosingTheSheetOpensTheChosenRecording() throws {
        let views = try code("RemindersViews.swift")
        XCTAssertTrue(views.contains(".sheet(item: $selected, onDismiss: openPendingRoute) { selection in"))
        XCTAssertTrue(views.contains("play: { pendingRoute = $0 }"))
        XCTAssertTrue(views.contains("private func openPendingRoute() {\n        guard let route = pendingRoute else { return }\n        pendingRoute = nil\n        path.append(route)\n    }"))
        XCTAssertEqual(occurrences(of: "openPendingRoute", in: views), 2)
    }

    // MARK: Gemini's review of PR #63

    /// GM2: the tab, its badge and the detail sheet's sources read through `TodoBook`'s refreshing reads, which bring
    /// the privacy index up to date first while the marks can't judge (as Today's cards, a hand-off, a Shortcut and
    /// the Private-suggestion removal do), through the refresh Today's pages share; and while the last read's marks
    /// couldn't judge, the tab reads again when the archive opens or changes.
    func testTheTabBringsThePrivacyIndexUpToDateBeforeItReads() throws {
        let views = try code("RemindersViews.swift")
        let sheets = try code("RemindersSheets.swift")
        XCTAssertEqual(occurrences(of: "try await todos.book.remindersSnapshot(refreshingIndex: KeeperTodos.refreshPrivacyIndex)", in: views), 2)
        XCTAssertTrue(sheets.contains("let rows = await todos.book.remindersSources(of: todo, refreshingIndex: KeeperTodos.refreshPrivacyIndex)"))
        for text in [views, sheets] {
            XCTAssertEqual(occurrences(of: "remindersSnapshot()", in: text), 0)
            XCTAssertEqual(occurrences(of: ".sources(of:", in: text), 0)
        }
        let todos = try code("KeeperTodos.swift")
        XCTAssertTrue(todos.contains("static let refreshPrivacyIndex: @Sendable () async -> Void = { await KeeperAutomation.todayPrivacyRefresh.run() }"))
        XCTAssertTrue(views.contains("archive: read.value?.privacyKnown == false ? automation.media?.refreshID ?? -1 : nil)) {"))
    }

    /// GM3: the detail sheet finds its to-do in the whole read, not the filtered board; a stale read hides a
    /// suggestion's words but keeps the sheet and its edits; it closes only when a read under the current marks no
    /// longer lists the to-do; untouched fields follow a charging run's update and are never written back over it;
    /// and its sources are read again when the to-do's sources change.
    func testTheDetailSheetOutlivesStaleReadsFiltersAndChargingRuns() throws {
        let views = try code("RemindersViews.swift")
        XCTAssertTrue(views.contains("switch sheetMemory.content(for: selection.id, in: read, revision: aiState.privacyRevision) {"))
        XCTAssertTrue(views.contains("RemindersDetailSheet(todo: todo, hidden: hidden, lists: read.value?.lists ?? [], privacyRevision: aiState.privacyRevision,"))
        XCTAssertTrue(views.contains(".onChange(of: selectionGone) { _, gone in\n            if gone { selected = nil }"))
        XCTAssertTrue(views.contains("selected.map { read.sheet(for: $0.id, revision: aiState.privacyRevision) == .gone } ?? false"))
        XCTAssertEqual(occurrences(of: "board.todo(", in: views), 0)
        XCTAssertEqual(occurrences(of: "board?.todos.map(", in: views), 0)
        let sheets = try code("RemindersSheets.swift")
        let detail = section(sheets, from: "struct RemindersDetailSheet: View {", to: "\n}\n")
        XCTAssertTrue(detail.contains("@State private var draft: RemindersDraft"))
        XCTAssertFalse(detail.contains("@State private var text: String"))
        XCTAssertTrue(detail.contains("try await todos.book.save(draft, onto: todo, in: .current)"))
        XCTAssertEqual(occurrences(of: ".save(", in: detail), 1)
        XCTAssertTrue(detail.contains(".onChange(of: todo) { _, latest in draft.follow(latest, in: .current) }"))
        XCTAssertTrue(detail.contains(".task(id: SourceReload(privacy: privacyRevision, revision: service.revision, sources: todo.sources, active: scenePhase == .active,"))
        XCTAssertTrue(detail.contains(".onChange(of: todo.sources) { sources.invalidate() }"))
        XCTAssertTrue(detail.contains("if hidden {\n                        Text(RemindersWording.checkingSuggestion).foregroundStyle(.secondary)\n                    } else {\n                        RemindersTextEditor(text: $draft.text)"))
        XCTAssertTrue(detail.contains("private var canSave: Bool { !hidden && "))
    }

    /// GM5: the badge shows only a count read under the current Private marks, hides after a read that failed,
    /// and drops a read whose task was cancelled.
    func testTheBadgeHidesWhileItsCountIsStale() throws {
        let views = try code("RemindersViews.swift")
        XCTAssertTrue(views.contains("var badge: Int { badgeRead.badge(revision: KeeperAIState.shared.privacyRevision) }"))
        XCTAssertFalse(views.contains("private(set) var badge = 0"))
        let refresh = section(views, from: "func refreshBadge() async {", to: "\n    }\n")
        XCTAssertTrue(refresh.contains("let revision = KeeperAIState.shared.privacyRevision"))
        XCTAssertTrue(refresh.contains("guard !Task.isCancelled else { return }\n            badgeRead.loaded(RemindersBoard.badgeRead(snapshot), token: token, revision: revision)"))
        XCTAssertTrue(refresh.contains("if !Task.isCancelled, badgeRead.isCurrent(token) { badgeRead.invalidate() }"))
        XCTAssertTrue(views.contains("service.showBadge(RemindersBoard.badgeRead(snapshot), readUnder: revision)"))
    }

    /// GM6: a time-only source and the held-back note say Private only as far as the marks could tell; the words
    /// are the model's (`RemindersSourceRow.note`, `RemindersBoard.heldBackNote`).
    func testTimeOnlyRowsSayPrivateOnlyAsFarAsTheMarksTell() throws {
        let views = try code("RemindersViews.swift")
        let sheets = try code("RemindersSheets.swift")
        XCTAssertEqual(occurrences(of: "RemindersWording.privateSource", in: sheets), 0)
        XCTAssertEqual(occurrences(of: "RemindersWording.heldBack", in: views), 0)
        XCTAssertTrue(sheets.contains("if let note = row.note {\n                                    Text(note).font(.footnote).foregroundStyle(.secondary)"))
        XCTAssertEqual(occurrences(of: "board.heldBackNote", in: views), 2)
    }

    /// GM7: the list picker shows the board's filter, which falls back to All when its list is deleted, and the tab's
    /// filter follows it.
    func testThePickerFollowsTheBoardsFilter() throws {
        let views = try code("RemindersViews.swift")
        XCTAssertTrue(views.contains("filter: Binding(get: { board.filter }, set: { filter = $0 }),"))
        XCTAssertTrue(views.contains(".onChange(of: board?.filter) { _, shown in\n            if let shown, shown != filter { filter = shown }"))
        XCTAssertEqual(occurrences(of: "filter: $filter", in: views), 0)
    }

    /// GM8: Dismiss in the detail sheet saves no edit first and is disabled only while a write runs; Delete waits for
    /// a write under way.
    func testDismissSavesNothingFirst() throws {
        let sheets = try code("RemindersSheets.swift")
        XCTAssertTrue(sheets.contains(".disabled(action.savesEditsFirst ? !canSave : working)"))
        XCTAssertTrue(sheets.contains("if action.savesEditsFirst {\n            await saveThen(action)\n        } else {\n            await applyOnly(action)\n        }"))
        let only = section(sheets, from: "private func applyOnly(_ action: RemindersAction) async {", to: "\n    }\n")
        XCTAssertTrue(only.contains("try await todos.book.apply(action, to: todo.id)"))
        XCTAssertFalse(only.contains("save("))
        let delete = section(sheets, from: "private func delete() async {", to: "\n    }\n")
        XCTAssertTrue(delete.contains("guard !working else { return }\n        working = true\n        defer { working = false }"))
    }

    // MARK: Codex's review of 0518cf5

    /// P2 (r4892752235): while a read can't say whether the open sheet's suggestion is still there (its marks
    /// couldn't judge, so it left the suggestion out), the sheet stays mounted with the to-do it last showed, its
    /// words and its sources' quotes hidden, so its draft survives; it never swaps to another view meanwhile.
    func testTheDetailSheetKeepsItsDraftWhileItsToDoIsWithheld() throws {
        let views = try code("RemindersViews.swift")
        XCTAssertTrue(views.contains("switch sheetMemory.content(for: selection.id, in: read, revision: aiState.privacyRevision) {"))
        XCTAssertTrue(views.contains(".onChange(of: sheetNow, initial: true) { _, now in\n            sheetMemory.remember(now)\n        }"))
        XCTAssertTrue(views.contains("selected.map { read.sheet(for: $0.id, revision: aiState.privacyRevision) }"))
        XCTAssertEqual(occurrences(of: "switch read.sheet(for:", in: views), 0)
        let sheets = try code("RemindersSheets.swift")
        XCTAssertTrue(sheets.contains("} else if let rows = sources.shown(revision: privacyRevision, hidden: hidden) {"))
    }

    // MARK: Review round 2 of PR #63

    /// S1/S3/S5/S6: an open sheet's sources read while the marks couldn't judge are read again when the archive
    /// opens or changes (as the tab is), and when its to-do's words show again, so they don't stay time-only once
    /// the marks can judge.
    func testAnOpenSheetsSourcesReadAgainOnceTheMarksCanJudge() throws {
        let sheets = try code("RemindersSheets.swift")
        XCTAssertTrue(sheets.contains(".task(id: SourceReload(privacy: privacyRevision, revision: service.revision, sources: todo.sources, active: scenePhase == .active,\n                                   hidden: hidden, archive: sources.waitsForMarks ? automation.media?.refreshID ?? -1 : nil)) {"))
        XCTAssertTrue(sheets.contains("@Environment(KeeperAutomation.self) private var automation"))
    }

    /// S2/S4/S7: a badge read whose marks couldn't judge is no count at all (hidden, not a real zero), and the badge
    /// reads again when the archive opens or changes, whichever tab is shown.
    func testTheBadgeReadsAgainOnceTheMarksCanJudge() throws {
        let views = try code("RemindersViews.swift")
        XCTAssertEqual(occurrences(of: "RemindersBoard.badge(snapshot)", in: views), 0)
        XCTAssertEqual(occurrences(of: "RemindersBoard.badgeRead(snapshot)", in: views), 2)
        XCTAssertTrue(views.contains("var badgeWaitsForMarks: Bool { badgeRead.waitsForMarks }"))
        let app = try code("PendantKeeperApp.swift")
        XCTAssertTrue(app.contains("archive: reminders.badgeWaitsForMarks ? automation.media?.refreshID ?? -1 : nil)) {"))
    }

    /// S8: an action's failure line, which reads and other screens' writes leave alone, has a dismiss control.
    func testAnActionsFailureLineCanBeDismissed() throws {
        let views = try code("RemindersViews.swift")
        XCTAssertTrue(views.contains("dismissProblem: problems.action == nil ? nil : { problems.dismissAction() },"))
        XCTAssertTrue(views.contains("Button(\"Dismiss\", systemImage: \"xmark.circle.fill\", action: dismissProblem)"))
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
