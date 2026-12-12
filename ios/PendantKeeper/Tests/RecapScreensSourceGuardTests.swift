import Foundation
import XCTest

/// Regression guards on Keeper's Recaps screens and recap alerts (phase 4b-2), which cannot be compiled or run on
/// Linux. They read the source and fail if the screens gain a copy, share, link, drag, selection or network path, draw
/// recap text other than verbatim, poll, read off the privacy index's refresh or on the main actor, play a passage
/// other than through `RecapRoute.playing`, edit a prompt in a field with an edit menu, or delete without asking; or if
/// the alerts carry more than a fixed title and counts, ask iOS for permission other than from the owner's tap, are
/// posted from anywhere but a charging wake's recap step, or take over other alerts' taps or foreground behaviour.
final class RecapScreensSourceGuardTests: XCTestCase {
    private func source(_ name: String) throws -> String {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("App").appendingPathComponent(name)
        return try String(contentsOf: app, encoding: .utf8).replacingOccurrences(of: "\r\n", with: "\n")
    }

    /// The source with its comments removed.
    private func code(_ name: String) throws -> String {
        AskSourceGuardTests.strip(try source(name))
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

    private func occurrences(of needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }

    private let screens = ["RecapsViews.swift", "RecapsSheets.swift"]

    /// Permission can suspend while the owner turns alerts off. Read the choice after that suspension.
    func testAWakeChecksTheOwnersChoiceAfterReadingPermission() throws {
        let alerts = try code("KeeperRecapAlerts.swift")
        let delivery = section(alerts, from: "static func announceAfterWake() async {", to: "\n    }\n")
        XCTAssertTrue(delivery.contains("if announcing {"))
        XCTAssertTrue(delivery.contains("wakePending = true"))
        XCTAssertTrue(delivery.contains("defer { announcing = false }"))
        XCTAssertTrue(delivery.contains("} while wakePending && !Task.isCancelled"))
        XCTAssertLessThan(offset(of: "announcing = true", in: delivery), offset(of: "await announcePending()", in: delivery))
        let wake = section(alerts, from: "private static func announcePending() async {", to: "\n    }\n")
        let permission = offset(of: "await readPermission()", in: wake)
        let choice = offset(of: "loadSettings()", in: wake)
        let add = offset(of: "try await UNUserNotificationCenter.current().add(", in: wake)
        XCTAssertTrue(permission < choice && choice < add)
        let refresh = section(alerts, from: "func refreshPermission() async {", to: "\n    }\n")
        XCTAssertTrue(refresh.contains("token == permissionRead"))
        XCTAssertTrue(refresh.contains("if current == .allowed { note = nil }"))
    }

    /// The prompt and name use a UIKit text view. A save can begin while its keyboard is still up.
    func testTheScheduleEditorsTextViewHonorsDisabledFields() throws {
        let sheets = try code("RecapsSheets.swift")
        let editor = section(sheets, from: "struct RecapScheduleEditor: View {", to: "\n}\n")
        XCTAssertTrue(editor.contains(".disabled(working)"))
        let shared = try code("RemindersSheets.swift")
        let update = section(shared, from: "func updateUIView(_ view: KeptTextView, context: Context) {", to: "\n    }\n")
        XCTAssertTrue(update.contains("view.isEditable = context.environment.isEnabled"))
    }

    /// No copy, share, drag, text selection, link out, hand-off or network path, no notification code, no polling and
    /// no logging in the screens; and none of those in the alerts' adapter beyond its one notification.
    func testRecapsScreensHaveNoWayOutAndNoPolling() throws {
        for name in screens + ["KeeperRecapAlerts.swift"] {
            let text = try code(name)
            XCTAssertEqual(AskSourceGuardTests.forbidden(in: text), [], name)
            for word in ["Timer", "Task.sleep", "DispatchQueue", "NSLog", "print(", "os_log", "Logger(", "AttributedString(markdown",
                         "dataDetector", "EventKit", "EKEventStore", "BGTaskScheduler", "BGProcessingTaskRequest"] {
                XCTAssertFalse(text.contains(word), "\(name) names \(word)")
            }
        }
        for name in screens {
            let text = try code(name)
            for word in ["UserNotifications", "UNUserNotification", "UNMutableNotificationContent", "requestAuthorization"] {
                XCTAssertFalse(text.contains(word), "\(name) names \(word)")
            }
            // Only Reminders' protected text view (`RemindersTextEditor`), never a field with an edit menu.
            for field in [#"(?<![A-Za-z0-9_])TextField\s*\("#, #"(?<![A-Za-z0-9_])TextEditor\s*\("#] {
                XCTAssertNil(text.range(of: field, options: .regularExpression), "\(name) uses \(field)")
            }
        }
    }

    /// Recap text, titles, prompts and quotes are drawn verbatim: every `Text` is `Text(verbatim:)`, a fixed literal of
    /// Keeper's own, or a date.
    func testRecapTextIsDrawnVerbatim() throws {
        for name in screens {
            let text = try code(name)
            var rest = text[...]
            while let range = rest.range(of: "Text(") {
                let after = rest[range.upperBound...]
                let previous = range.lowerBound > text.startIndex ? text[text.index(before: range.lowerBound)] : " "
                if !(previous.isLetter || previous.isNumber || previous == "_") {
                    XCTAssertTrue(after.hasPrefix("verbatim:") || after.hasPrefix("\"") || after.hasPrefix("row.date, format:"),
                                  "\(name): Text(\(after.prefix(40))")
                }
                rest = after
            }
        }
        let views = try code("RecapsViews.swift")
        XCTAssertTrue(views.contains("Text(verbatim: text)"))
        XCTAssertTrue(views.contains("Text(verbatim: answer)"))
        XCTAssertTrue(views.contains("Text(verbatim: content.prompt)"))
        XCTAssertTrue(views.contains("Text(verbatim: \"\\u{201C}\\(quote)\\u{201D}\")"))
    }

    /// Recaps are read off the main actor, through the privacy index's shared refresh, and shown only as the read's
    /// privacy revision allows; a change to recaps or leaving the foreground sets the shown read aside.
    func testReadsAreOffTheMainActorAndFollowThePrivacyRevision() throws {
        let views = try code("RecapsViews.swift")
        let reads = section(views, from: "enum RecapReads {", to: "\n}\n")
        XCTAssertEqual(occurrences(of: "Task.detached(priority: .userInitiated)", in: reads), 3)
        XCTAssertTrue(reads.contains("try await book.history(refreshingIndex: KeeperRecaps.refreshPrivacyIndex)"))
        XCTAssertTrue(reads.contains("try await book.lookUp(id, refreshingIndex: KeeperRecaps.refreshPrivacyIndex)"))
        XCTAssertEqual(occurrences(of: "book.history(", in: views), 1)
        XCTAssertEqual(occurrences(of: "book.lookUp(", in: views), 1)
        XCTAssertEqual(occurrences(of: "book.entry(", in: views), 0)
        XCTAssertTrue(views.contains("private var entries: [RecapEntryListing]? { read.shown(revision: aiState.privacyRevision) }"))
        XCTAssertTrue(views.contains("private var screen: RecapEntryScreen { read.screen(revision: aiState.privacyRevision) }"))
        XCTAssertEqual(occurrences(of: ".onChange(of: service.revision) { read.invalidate() }", in: views), 2)
        XCTAssertEqual(occurrences(of: "if phase != .active { read.invalidate(discardPending: true) }", in: views), 2)
        XCTAssertEqual(occurrences(of: "read.isCurrent(token) && generation == service.revision", in: views), 2)
        XCTAssertEqual(occurrences(of: "revision == aiState.privacyRevision && scenePhase == .active", in: views), 2)
        XCTAssertEqual(occurrences(of: "guard current else { return }", in: views), 6)
        let recaps = try code("KeeperRecaps.swift")
        XCTAssertTrue(recaps.contains("static let refreshPrivacyIndex: @Sendable () async -> Void = { await KeeperAutomation.todayPrivacyRefresh.run() }"))
        let sheets = try code("RecapsSheets.swift")
        XCTAssertTrue(sheets.contains("let read = try await RecapReads.schedules(recaps.book)"))
        let load = section(sheets, from: "private func load() async {", to: "\n    }\n")
        XCTAssertTrue(load.contains("token == loadToken && generation == service.revision"))
        XCTAssertEqual(occurrences(of: "guard current else { return }", in: load), 3)
    }

    /// A passage plays only from a source row that may play, through `RecapRoute.playing` and Today's shared
    /// recording view; a prompt no model answered opens Today's phrase search with its words.
    func testPassagesPlayOnlyThroughTheSharedRoute() throws {
        let views = try code("RecapsViews.swift")
        XCTAssertEqual(occurrences(of: ".passage(", in: views), 0)
        XCTAssertEqual(occurrences(of: "RecapRoute.playing(row)", in: views), 1)
        XCTAssertTrue(views.contains("if let route = RecapRoute.playing(row) {\n            NavigationLink(value: route) { label(playable: true) }"))
        XCTAssertTrue(views.contains("NavigationLink(value: RecapRoute.search(query)) {"))
        let tab = try code("RecordingsTab.swift")
        let destination = section(tab, from: ".navigationDestination(for: RecapRoute.self) { route in", to: "\n            } else {")
        XCTAssertTrue(destination.contains("case let .passage(id, offset):\n                            KeeperPassageDestination(recordingID: id, offset: offset)"))
        XCTAssertTrue(destination.contains("TranscriptSearchView(store: store, query: words, onSelect: openPassage)"))
        XCTAssertTrue(destination.contains("case .history, .entry, .schedules:\n                            RecapPage(route: route)"))
    }

    /// Today opens Recaps from its Ask entry; a recap alert's pages go on top of whatever Today shows, never replacing
    /// it, and are taken once. The five tabs stay as they are.
    func testTodayOpensRecapsAndAnAlertsPagesGoOnTop() throws {
        let tab = try code("RecordingsTab.swift")
        XCTAssertTrue(tab.contains("openRecaps: { path.append(RecapRoute.history) })"))
        XCTAssertTrue(tab.contains(".onChange(of: navigation.recapRequest, initial: true) { _, _ in\n                    guard let pages = navigation.takeRecapRequest() else { return }\n                    for page in pages { path.append(page) }\n                }"))
        // The path is never reset: only its declaration sets it.
        XCTAssertEqual(occurrences(of: "path = NavigationPath()", in: tab), 1)
        XCTAssertTrue(tab.contains("@State private var path = NavigationPath()"))
        XCTAssertFalse(tab.contains("path.removeLast"))
        let tabs = try code("KeeperTabs.swift")
        let open = section(tabs, from: "func openRecaps(_ route: RecapAlertRoute) {", to: "\n    }\n")
        XCTAssertTrue(open.contains("RecapRoute.pages(for: route)"))
        XCTAssertTrue(open.contains("tab = .today"))
        XCTAssertTrue(tabs.contains("enum KeeperTab"))
        let ask = try code("AskViews.swift")
        XCTAssertTrue(ask.contains("Button(action: openRecaps) {\n            Label(RecapScreenWording.todayButton, systemImage: \"sun.horizon\")"))
    }

    /// A schedule's name and prompt are edited only in Reminders' protected text view; the editor can't be swiped away
    /// with unsaved edits or mid-write, and Cancel asks before throwing edits away; every delete asks first.
    func testEditingIsProtectedAndDeletesAreConfirmed() throws {
        let sheets = try code("RecapsSheets.swift")
        XCTAssertEqual(occurrences(of: "RemindersTextEditor(", in: sheets), 2)
        XCTAssertTrue(sheets.contains("RemindersTextEditor(text: $draft.title, label: \"Prompt name\")"))
        XCTAssertTrue(sheets.contains("RemindersTextEditor(text: $draft.prompt, label: \"Prompt\")"))
        XCTAssertTrue(sheets.contains(".interactiveDismissDisabled(draft.hasEdits || working)"))
        XCTAssertTrue(sheets.contains("if draft.hasEdits { confirmingDiscard = true } else { dismiss() }"))
        XCTAssertTrue(sheets.contains(".onChange(of: latest) { _, latest in\n                if let latest { draft.follow(latest, in: .current) }"))
        XCTAssertTrue(sheets.contains(".disabled(!canSave)"))
        XCTAssertEqual(occurrences(of: ".confirmationDialog(RecapScreenWording.deleteScheduleTitle", in: sheets), 2)
        XCTAssertEqual(occurrences(of: "service.deleteSchedule(", in: sheets), 2)
        let views = try code("RecapsViews.swift")
        XCTAssertEqual(occurrences(of: ".confirmationDialog(RecapScreenWording.deleteEntryTitle", in: views), 2)
        XCTAssertEqual(occurrences(of: "book.deleteEntry(", in: views), 2)
        // Schedules change only through the service, which queues the next run's charging request.
        for call in ["service.update(", "service.addRecap(", "service.addPrompt(", "service.setEnabled("] {
            XCTAssertTrue(sheets.contains(call), call)
        }
        XCTAssertFalse(sheets.contains("book.update("))
        XCTAssertFalse(sheets.contains("book.addPrompt("))
    }

    /// The alert carries Keeper's name, counts only, a sound, its thread and its route: nothing else. Permission is
    /// asked for only in `setEnabled`, the owner's own tap, and only for alerts and sound.
    func testTheAlertCarriesCountsOnlyAndAsksOnlyOnTheOwnersTap() throws {
        let alerts = try code("KeeperRecapAlerts.swift")
        let assigned = alerts.components(separatedBy: "\n").compactMap { line -> String? in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("content."), let equals = trimmed.range(of: " = ") else { return nil }
            return String(trimmed[..<equals.lowerBound])
        }
        XCTAssertEqual(assigned, ["content.title", "content.body", "content.sound", "content.threadIdentifier", "content.userInfo"])
        XCTAssertTrue(alerts.contains("content.title = KeeperAppName.display"))
        XCTAssertTrue(alerts.contains("content.body = body"))
        XCTAssertTrue(alerts.contains("content.userInfo = route.userInfo as [AnyHashable: Any]"))
        XCTAssertTrue(alerts.contains("if let identifier = plan.identifier, let body = plan.body, let route = plan.route {"))
        XCTAssertTrue(alerts.contains("UNNotificationRequest(identifier: identifier, content: content, trigger: nil)"))
        for word in ["subtitle", "attachments", "targetContentIdentifier", "summaryArgument", "categoryIdentifier", ".title,", "prompt"] {
            XCTAssertFalse(alerts.contains(word), "KeeperRecapAlerts names \(word)")
        }
        XCTAssertEqual(occurrences(of: "requestAuthorization(", in: alerts), 1)
        let enable = section(alerts, from: "func setEnabled(_ on: Bool) async {", to: "\n    }\n")
        XCTAssertTrue(enable.contains("requestAuthorization(options: [.alert, .sound])"))
        // Its log lines are fixed messages: no interpolation and no error text.
        XCTAssertEqual(occurrences(of: "AILog.notice(", in: alerts), 2)
        XCTAssertFalse(alerts.contains("localizedDescription"))
        XCTAssertFalse(alerts.contains("\\("))
        // The owner's choice and the ledger live in their own keys, apart from the sync alerts' settings.
        XCTAssertTrue(alerts.contains("private static let settingsKey = \"keeper.recaps.alerts.v1\""))
        XCTAssertTrue(alerts.contains("private static let ledgerKey = \"keeper.recaps.alerts.delivered.v1\""))
        // Added first and remembered at once, then cleared in the store, then forgotten.
        let announce = section(alerts, from: "private static func announcePending() async {", to: "\n    }\n")
        let add = offset(of: "try await UNUserNotificationCenter.current().add(", in: announce)
        let record = offset(of: "ledger.record(announced)", in: announce)
        let mark = offset(of: "try await book.markAnnounced(cleared)", in: announce)
        let forget = offset(of: "ledger.forget(cleared)", in: announce)
        XCTAssertTrue(add < record && record < mark && mark < forget)
        XCTAssertTrue(announce.contains("let permission = await readPermission()"))
        XCTAssertTrue(announce.contains("RecapAlertPlan.make(pending: pending, settings: loadSettings(), permission: permission,"))
    }

    /// Alerts are posted only after a charging wake's recap step, never from the foreground catch-up or a read.
    func testAlertsComeOnlyFromAChargingWake() throws {
        let automation = try code("KeeperAutomation.swift")
        let write = section(automation, from: "private func writeRecaps(", to: "\n    }\n")
        XCTAssertGreaterThan(offset(of: "await KeeperRecapAlerts.announceAfterWake()", in: write),
                             offset(of: "KeeperRecapsService.shared.changed(made)", in: write))
        XCTAssertEqual(occurrences(of: "announceAfterWake()", in: automation), 1)
        for name in ["KeeperRecaps.swift", "PendantKeeperApp.swift", "RecordingsTab.swift", "KeeperTabs.swift"] + screens {
            XCTAssertFalse(try code(name).contains("announceAfterWake"), name)
        }
    }

    /// The delegate is set at launch, before anything else can deliver a tap, and handles only a recap alert's default
    /// action; it shows nothing while Keeper is in the foreground, as before it existed.
    func testTapsAreRoutedFromLaunchAndOtherAlertsAreLeftAlone() throws {
        let app = try code("PendantKeeperApp.swift")
        let launch = section(app, from: "didFinishLaunchingWithOptions options:", to: "\n    }\n")
        XCTAssertLessThan(offset(of: "KeeperRecapAlerts.routeTaps(to: self)", in: launch),
                          offset(of: "engine.onArchiveNeedsScheduling = automation.schedule(in:)", in: launch))
        XCTAssertEqual(occurrences(of: "routeTaps(to:", in: app), 1)
        XCTAssertTrue(app.contains(".environment(delegate.recapAlerts)"))
        XCTAssertTrue(app.contains(".environment(delegate.recaps)"))
        let alerts = try code("KeeperRecapAlerts.swift")
        let tap = section(alerts, from: "extension KeeperAppDelegate: UNUserNotificationCenterDelegate {", to: "\n}\n")
        XCTAssertTrue(tap.contains("guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,"))
        XCTAssertTrue(tap.contains("let route = RecapAlertRoute(userInfo: response.notification.request.content.userInfo) else { return }"))
        XCTAssertTrue(tap.contains("await MainActor.run { self.navigation.openRecaps(route) }"))
        XCTAssertFalse(alerts.contains("willPresent"))
        XCTAssertFalse(app.contains("willPresent"))
    }
}
