import Foundation
import XCTest

/// Regression guards on Keeper's read-only Limitless history (phase 6a-2), whose screens cannot be compiled or run on
/// Linux. They read the source and fail if the history gains a copy, share, link, drag, selection, playback, model,
/// Ask, recap, reminder, notification, Shortcuts or network path; draws imported text other than verbatim; polls or
/// logs; keeps or bookmarks the chosen folder, or leaves its access unbalanced; opens more than one store or creates
/// one by looking; shows an item without the on-device source check; reads during an import; or if Today loses its
/// five tabs, gains a toolbar button, or stops showing the history's days and pages.
final class HistoryScreensSourceGuardTests: XCTestCase {
    private var app: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("App")
    }

    private func source(_ name: String) throws -> String {
        try String(contentsOf: app.appendingPathComponent(name), encoding: .utf8).replacingOccurrences(of: "\r\n", with: "\n")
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

    private func occurrences(of needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }

    private let files = ["HistoryViews.swift", "KeeperHistory.swift"]

    /// No way out of the phone or the screen, no playback, model or other feature path, no polling and no logging.
    func testTheHistoryHasNoWayOutAndNoOtherUse() throws {
        for name in files {
            let text = try code(name)
            XCTAssertEqual(AskSourceGuardTests.forbidden(in: text), [], name)
            for word in ["Timer", "Task.sleep", "DispatchQueue", "NSLog", "print(", "os_log", "Logger(", "AttributedString",
                         "markdown", "dataDetector", "LocalizedStringKey", "AVFoundation", "AVAudioPlayer", "AVPlayer",
                         "HistoryAudioClip", "clips(", ".verify(", "fileURL", "UserNotifications", "UNUserNotification",
                         "AppIntents", "KeeperAskService", "openAsk", "AskRoute", "RecapRoute", "KeeperRecaps", "KeeperTodos",
                         "TodoBook", "SourceDestination.offPhone", ".offPhone", "fileExporter", "UIDocumentPicker",
                         "TextField", "TextEditor", "contextMenu", "textSelection", ".onDrag", ".draggable"] {
                XCTAssertFalse(text.contains(word), "\(name) names \(word)")
            }
        }
    }

    /// Imported text, titles, speakers and Keeper's own words are drawn verbatim: every `Text` is `Text(verbatim:)` or
    /// a fixed literal of Keeper's, never a variable read as a localized, Markdown string.
    func testHistoryTextIsDrawnVerbatim() throws {
        let views = try code("HistoryViews.swift")
        var rest = views[...]
        var checked = 0
        while let range = rest.range(of: "Text(") {
            let after = rest[range.upperBound...]
            let previous = range.lowerBound > views.startIndex ? views[views.index(before: range.lowerBound)] : " "
            if !(previous.isLetter || previous.isNumber || previous == "_") {
                XCTAssertTrue(after.hasPrefix("verbatim:") || after.hasPrefix("\""), "Text(\(after.prefix(40))")
                checked += 1
            }
            rest = after
        }
        XCTAssertGreaterThan(checked, 20)
        for drawn in ["Text(verbatim: row.text)", "Text(verbatim: hit.segment.text)", "Text(verbatim: details)"] {
            XCTAssertTrue(views.contains(drawn), drawn)
        }
        // Imported text is never a Markdown literal or a link.
        XCTAssertEqual(occurrences(of: "Text(\"\\(", in: views), 0)
    }

    /// The folder is chosen only by the owner, in Files, as a folder; its access is held for the import and ended on
    /// every path by `HistoryImportRun`; it is never kept, bookmarked or remembered.
    func testTheFolderIsChosenByTheOwnerAndNeverKept() throws {
        let views = try code("HistoryViews.swift")
        XCTAssertEqual(occurrences(of: ".fileImporter(", in: views), 1)
        XCTAssertTrue(views.contains(".fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in"))
        XCTAssertFalse(views.contains("allowsMultipleSelection"))
        XCTAssertEqual(occurrences(of: "choosing = true", in: views), 1, "only the owner's tap opens Files")
        XCTAssertTrue(views.contains("history.startImport(folder)"))
        let history = try code("KeeperHistory.swift")
        let all = try FileManager.default.contentsOfDirectory(atPath: app.path).filter { $0.hasSuffix(".swift") }
        for name in all {
            let text = try code(name)
            for word in ["startAccessingSecurityScopedResource", "stopAccessingSecurityScopedResource"] where name != "KeeperHistory.swift" {
                XCTAssertFalse(text.contains(word), "\(name) names \(word)")
            }
        }
        XCTAssertEqual(occurrences(of: "startAccessingSecurityScopedResource()", in: history), 1)
        XCTAssertEqual(occurrences(of: "stopAccessingSecurityScopedResource()", in: history), 1)
        XCTAssertTrue(history.contains("private struct ChosenFolderAccess: HistoryFolderAccess {"))
        XCTAssertTrue(history.contains("await HistoryImportRun.run(folder: folder, access: access) { url in\n                try await store.importFolder(at: url)\n            }"))
        for name in files {
            let text = try code(name)
            for word in ["bookmarkData", "bookmarkDataIsStale", "URL(resolvingBookmarkData", "UserDefaults", "@AppStorage",
                         "SceneStorage", "lastFolder", "savedFolder"] {
                XCTAssertFalse(text.contains(word), "\(name) names \(word)")
            }
        }
        // No stored URL property: the folder lives only for its import.
        XCTAssertNil(history.range(of: #"(?m)^\s*(?:@\w+\s+)*(?:private(?:\(set\))?\s+)?var\s+\w+\s*:\s*URL\b"#, options: .regularExpression))
    }

    /// One store for the app, made only by `KeeperHistory`, and never by looking: until the owner imports, a read
    /// needs the history file to exist already.
    func testOneLazyStoreThatLookingNeverCreates() throws {
        let all = try FileManager.default.contentsOfDirectory(atPath: app.path).filter { $0.hasSuffix(".swift") }
        var made = 0
        for name in all {
            made += occurrences(of: "LimitlessHistoryStore(", in: try code(name))
        }
        XCTAssertEqual(made, 1, "only KeeperHistory.makeStore makes the store")
        let history = try code("KeeperHistory.swift")
        XCTAssertTrue(history.contains("let made = LimitlessHistoryStore(support: support)"))
        XCTAssertTrue(history.contains("static let shared = KeeperHistory()"))
        XCTAssertTrue(history.contains("private init() {}"))
        let present = section(history, from: "func storeIfPresent() -> LimitlessHistoryStore? {", to: "\n    }\n")
        let exists = present.range(of: "guard FileManager.default.fileExists(atPath: file.path) else { return nil }")
        let make = present.range(of: "return makeStore(support)")
        XCTAssertNotNil(exists)
        let reuse = present.range(of: "if let store { return store }")
        if let exists, let reuse {
            XCTAssertTrue(exists.lowerBound < reuse.lowerBound, "A refused import can cache a store before its file exists")
        }
        XCTAssertNotNil(make)
        if let exists, let make { XCTAssertTrue(exists.lowerBound < make.lowerBound) }
        XCTAssertEqual(occurrences(of: "makeStore(support)", in: history), 2, "storeIfPresent and startImport only")
        XCTAssertTrue(section(history, from: "func startImport(_ folder: URL) {", to: "\n    }\n").contains("guard let ticket = slot.begin() else { return }"))
        // Nothing else in the app reaches the history.
        for name in all where !files.contains(name) {
            let text = try code(name)
            XCTAssertFalse(text.contains("import PendantHistory"), name)
            XCTAssertFalse(text.contains("LimitlessHistoryStore"), name)
        }
    }

    /// Every item a screen draws passed the on-device source check, and every read runs off the main actor on the
    /// store's actor.
    func testEveryReadPassesTheOnDeviceCheck() throws {
        let history = try code("KeeperHistory.swift")
        XCTAssertTrue(history.contains("return await HistoryOnDevice.entries(found)"))
        XCTAssertTrue(history.contains("guard let entry = await HistoryOnDevice.entry(found) else { return nil }"))
        XCTAssertTrue(history.contains("return await HistoryOnDevice.hits(found)"))
        XCTAssertTrue(history.contains("let hits = await HistoryOnDevice.hits(try await store.search(phrase: words, limit: 500))"))
        XCTAssertEqual(occurrences(of: "store.entries(", in: history), 1)
        XCTAssertEqual(occurrences(of: "store.entry(", in: history), 1)
        // The history's own search and Today's day list; both pass their hits through the check above.
        XCTAssertEqual(occurrences(of: "store.search(", in: history), 2)
        for read in ["func overview(", "func entries(", "func page(", "func search(", "func days(matching"] {
            XCTAssertTrue(history.contains("nonisolated static " + read), read)
        }
        let views = try code("HistoryViews.swift")
        for word in ["store.entries(", "store.entry(", "store.search(", "store.dayNames(", "store.imports("] {
            XCTAssertFalse(views.contains(word), "the views read only through KeeperHistory: \(word)")
        }
    }

    /// Screens never read while an import holds the history, take only their latest read, and read again when an
    /// import ends or Keeper returns to the foreground. Nothing polls.
    func testReadsWaitForTheImportAndDropStaleResults() throws {
        let views = try code("HistoryViews.swift")
        XCTAssertEqual(occurrences(of: "guard scenePhase == .active, !history.isImporting else { return }", in: views), 3)
        XCTAssertEqual(occurrences(of: "let ticket = reads.begin()", in: views), 3)
        let current = "guard reads.accepts(ticket), !Task.isCancelled, !history.isImporting, history.revision == revision else { return }"
        XCTAssertEqual(occurrences(of: current, in: views), 6, "both success and failure in all three loaders")
        XCTAssertEqual(occurrences(of: ".onChange(of: history.revision) { reads.historyChanged() }", in: views), 3)
        XCTAssertEqual(occurrences(of: ".task(id: Reload(revision: history.revision, importing: history.isImporting, active: scenePhase == .active,", in: views), 3)
        let searchTask = section(views, from: ".task(id: SearchKey(", to: "await runSearch()")
        XCTAssertTrue(searchTask.contains("active: scenePhase == .active"))
        XCTAssertTrue(views.contains("search.found(hits, for: ticket)"))
        XCTAssertTrue(views.contains("guard !history.isImporting else { return }"))
        let history = try code("KeeperHistory.swift")
        let days = section(history, from: "nonisolated static func days(matching", to: "private func rememberTodayDays(")
        XCTAssertTrue(days.contains("guard !Task.isCancelled, !history.isImporting, let store = history.storeIfPresent() else {"))
        XCTAssertTrue(days.contains("return (nil, cached, nil)"))
        XCTAssertTrue(days.contains("guard let store else { return trimmed.isEmpty ? cached : [] }"))
        XCTAssertTrue(days.contains("await shared.rememberTodayDays(days, zone: zone, ticket: ticket)"))
    }

    func testHistorySearchAndTodayIgnoreSupersededReads() throws {
        let views = try code("HistoryViews.swift")
        XCTAssertTrue(views.contains("if HistorySearchState.normalized(query) == nil"))
        let search = section(views, from: "private func runSearch(", to: "static func message(")
        XCTAssertTrue(search.contains("!Task.isCancelled"))
        XCTAssertTrue(search.contains("history.revision == revision"))
        let history = try code("KeeperHistory.swift")
        XCTAssertTrue(history.contains("todayClock.begin()"))
        XCTAssertTrue(history.contains("todayClock.historyChanged()"))
        let remember = section(history, from: "private func rememberTodayDays(", to: "todayDays = Set(days)")
        XCTAssertTrue(remember.contains("!Task.isCancelled"))
        XCTAssertTrue(remember.contains("todayClock.accepts(ticket)"))
        XCTAssertTrue(history.contains("UIApplication.protectedDataDidBecomeAvailableNotification"))
    }

    func testSummaryProblemsAreSeparateAndEntryTimesFollowThePhone() throws {
        let views = try code("HistoryViews.swift")
        let summary = section(views, from: "struct HistoryImportSummaryView:", to: "struct HistoryHitRow:")
        XCTAssertTrue(summary.contains(".accessibilityElement(children: .contain)"))
        let entry = section(views, from: "struct HistoryEntryScreen:", to: "struct HistoryEntryHeading:")
        XCTAssertTrue(entry.contains(#"@Environment(\.timeZone) private var zone"#))
    }

    /// The import belongs to `KeeperHistory`, not a screen: Stop, a lock and the end of background time cancel its task,
    /// which the store honours between days.
    func testTheImportOutlivesTheScreenAndStopsBetweenDays() throws {
        let history = try code("KeeperHistory.swift")
        let stop = section(history, from: "func stopImport(_ cause: HistoryImportStopCause = .owner) {", to: "\n    }\n")
        XCTAssertTrue(stop.contains("guard slot.stop(cause) else { return }"))
        XCTAssertTrue(stop.contains("importTask?.cancel()"))
        XCTAssertTrue(history.contains("MainActor.assumeIsolated { self?.stopImport(.locked) }"))
        XCTAssertTrue(history.contains("self?.stopImport(.background)"))
        XCTAssertTrue(history.contains("UIApplication.protectedDataWillBecomeUnavailableNotification"))
        XCTAssertTrue(history.contains("UIApplication.didEnterBackgroundNotification"))
        let ended = section(history, from: "private func importEnded(_ ticket: Int, _ outcome: HistoryImportOutcome) {", to: "\n    }\n")
        XCTAssertTrue(ended.contains("guard slot.finish(ticket, outcome) else { return }"))
        XCTAssertTrue(ended.contains("stopWatching()"))
        XCTAssertTrue(ended.contains("revision += 1"))
        let views = try code("HistoryViews.swift")
        XCTAssertFalse(views.contains("importTask"))
        XCTAssertTrue(views.contains("history.stopImport()"))
        XCTAssertFalse(views.contains(".onDisappear"), "leaving a screen never stops the import")
    }

    /// Today shows the history without a new tab or toolbar button: a History button beside Starred and Recaps, the
    /// history's days in its list (days with no recordings included), a link on those days' pages, and the history's
    /// pages on its own stack. Ask, recaps, reminders, Shortcuts and hand-offs never read the history.
    func testTodayShowsTheHistoryWithoutCrowdingIt() throws {
        let tab = try code("RecordingsTab.swift")
        XCTAssertTrue(tab.contains(".limitlessHistoryPages()"))
        XCTAssertTrue(tab.contains("openHistory: { path.appendLimitlessHistory() },"))
        XCTAssertTrue(tab.contains("let historyDays = await KeeperHistory.days(matching: phrase, zone: store.timeZone)"))
        XCTAssertTrue(tab.contains("extrasRevision: aiState.revision &+ history.revision"))
        XCTAssertEqual(occurrences(of: "HistoryDaySection(day: listed.day)", in: tab), 1)
        XCTAssertEqual(occurrences(of: "HistoryDaySection(day: day)", in: tab), 1)
        XCTAssertEqual(occurrences(of: "ToolbarItem(", in: tab), 1, "Today's toolbar gains nothing")
        let ask = try code("AskViews.swift")
        let entry = section(ask, from: "struct TodayAskEntry: View {", to: "\n}\n")
        XCTAssertTrue(entry.contains("TodayHistoryButton(action: openHistory)"))
        XCTAssertFalse(entry.contains("toolbar"))
        let views = try code("HistoryViews.swift")
        XCTAssertFalse(views.contains("ToolbarItem"))
        XCTAssertTrue(views.contains(".accessibilityLabel(Text(verbatim: HistoryWording.todayButtonAccessibility))"))
        let tabs = try code("KeeperTabs.swift")
        XCTAssertFalse(tabs.contains("History"), "the five tabs stay as they are")
        for name in ["KeeperAsk.swift", "AskViews.swift", "KeeperRecaps.swift", "RecapsViews.swift", "KeeperTodos.swift",
                     "RemindersViews.swift", "KeeperAutomation.swift", "KeeperShortcuts.swift", "KeeperHandoff.swift",
                     "HandoffViews.swift", "KeeperRetrieval.swift"] {
            let text = try code(name)
            for word in ["KeeperHistory", "HistoryOnDevice", "LimitlessHistory", "HistoryRoute"] {
                XCTAssertFalse(text.contains(word), "\(name) names \(word)")
            }
        }
    }

    /// The screens say plainly what the history is, that it stays here, and what Private switches cover.
    func testTheScreensExplainTheSourceAndPrivateMarks() throws {
        let views = try code("HistoryViews.swift")
        XCTAssertTrue(views.contains("Text(verbatim: HistoryWording.onDevice + \" \" + HistoryWording.privateMarks)"))
        XCTAssertTrue(views.contains("Text(verbatim: HistoryWording.todayFooter)"))
        XCTAssertTrue(views.contains("Text(verbatim: HistoryWording.privateMarks)"))
        XCTAssertTrue(views.contains("hit.sourceLabel"))
        XCTAssertTrue(views.contains("entry.sourceLabel"))
        XCTAssertTrue(views.contains("page.sourceLabel"))
        XCTAssertTrue(views.contains(".navigationTitle(Text(verbatim: HistoryWording.title))"))
    }
}
