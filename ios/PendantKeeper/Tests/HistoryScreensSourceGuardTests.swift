import Foundation
import XCTest

/// Regression guards on Keeper's read-only Limitless history (phase 6a-2), whose screens cannot be compiled or run on
/// Linux. They read the source and fail if the history gains a copy, share, link, drag, selection, export, model,
/// Ask, recap, reminder, notification, Shortcuts or network path; draws imported text other than verbatim; polls or
/// logs; keeps or bookmarks the chosen folder, or leaves its access unbalanced; opens more than one store or creates
/// one by looking; shows an item without the on-device source check; reads during an import; or if Today loses its
/// five tabs, gains a toolbar button, or stops showing the history's days and pages. Since phase 6a-3 the history's
/// audio plays on its own page; the guards then fail if anything but the store's checked file can reach the one player,
/// if a second player, a file, a URL or Apple's audio APIs appear in the app's history files, if anything plays without
/// the owner's tap, or if leaving the page, an import, the app leaving the screen or a lock stops closing or pausing it.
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

    private let files = ["HistoryViews.swift", "KeeperHistory.swift", "HistoryAudioViews.swift"]
    private let viewFiles = ["HistoryViews.swift", "HistoryAudioViews.swift"]

    /// No way out of the phone or the screen, no export, model or other feature path, no polling and no logging. Audio
    /// reaches the app only as the one player: no Apple audio API, file, URL, recording export or second player here.
    func testTheHistoryHasNoWayOutAndNoOtherUse() throws {
        for name in files {
            let text = try code(name)
            XCTAssertEqual(AskSourceGuardTests.forbidden(in: text), [], name)
            for word in ["Timer", "Task.sleep", "DispatchQueue", "NSLog", "print(", "os_log", "Logger(", "AttributedString",
                         "markdown", "dataDetector", "LocalizedStringKey", "AVFoundation", "AVAudioPlayer", "AVPlayer",
                         "AVAudioEngine", "AVAudioFile", "AVAudioSession", "AVAsset", "MPNowPlaying", "MPRemoteCommand",
                         "HistoryAudioClip", ".verify(", "fileURL", "Data(contentsOf", "FileHandle", "FileManager.default.copyItem",
                         "OggOpusStream", "OggOpusEngineOutput", "exportOgg", "exportM4A", "exportWAV", "RecordingDetailView",
                         "RecordingIndex", "UserNotifications", "UNUserNotification",
                         "AppIntents", "KeeperAskService", "openAsk", "AskRoute", "RecapRoute", "KeeperRecaps", "KeeperTodos",
                         "TodoBook", "SourceDestination.offPhone", ".offPhone", "fileExporter", "UIDocumentPicker",
                         "TextField", "TextEditor", "contextMenu", "textSelection", ".onDrag", ".draggable"] {
                XCTAssertFalse(text.contains(word), "\(name) names \(word)")
            }
        }
        for name in viewFiles {
            XCTAssertFalse(try code(name).contains("clips("), "\(name) reads audio itself")
        }
    }

    /// The one player plays only a file the store opened and checked in full (`playbackAudio(for:)`), read through the
    /// one byte source, which has no URL or path. Nothing plays but the owner's Play; the page closes its player when it
    /// goes, an import closes it, and the app leaving the screen or the iPhone locking pauses it.
    func testAudioPlaysOnlyTheStoresCheckedFileAndOnlyOnTheOwnersTap() throws {
        let history = try code("KeeperHistory.swift")
        let audio = try code("HistoryAudioViews.swift")
        let all = try FileManager.default.contentsOfDirectory(atPath: app.path).filter { $0.hasSuffix(".swift") }
        var players = 0
        var sources = 0
        for name in all {
            let text = try code(name)
            players += occurrences(of: "OggOpusPlayer(", in: text)
            sources += occurrences(of: "OggOpusByteSource", in: text)
            if !files.contains(name) {
                for word in ["OggOpus", "HistoryPlaybackAudio", "HistoryAudioLink", "HistoryAudioRow", "playbackAudio("] {
                    XCTAssertFalse(text.contains(word), "\(name) names \(word)")
                }
            }
        }
        XCTAssertEqual(players, 1, "one player, made by KeeperHistory")
        XCTAssertTrue(history.contains("let audio = OggOpusPlayer()"))
        XCTAssertEqual(sources, 1, "one byte source")
        XCTAssertTrue(history.contains("private struct HistoryClipBytes: OggOpusByteSource {\n    let audio: HistoryPlaybackAudio\n"))
        XCTAssertEqual(occurrences(of: "audio.prepare {", in: history), 1)
        XCTAssertEqual(occurrences(of: "HistoryClipBytes(audio: try await store.playbackAudio(for: link))", in: history), 1)
        XCTAssertEqual(occurrences(of: "store.clips(", in: history), 2, "a day's and an entry's windows")
        // Only the owner's Play button starts playback.
        for name in files where name != "HistoryAudioViews.swift" {
            XCTAssertFalse(try code(name).contains(".play()"), name)
        }
        XCTAssertEqual(occurrences(of: ".play()", in: audio), 1)
        XCTAssertTrue(audio.contains("if player.isPlaying { player.pause() } else { player.play() }"))
        // Closing and pausing.
        XCTAssertEqual(occurrences(of: ".onDisappear", in: audio), 1)
        XCTAssertTrue(audio.contains(".onDisappear { history.closeAudio(owner: audioOwner) }"))
        XCTAssertFalse(audio.contains("stopImport"))
        XCTAssertTrue(audio.contains("guard scenePhase == .active, !history.isImporting else { return }"))
        let start = section(history, from: "func startImport(_ folder: URL) {", to: "\n    }\n")
        XCTAssertTrue(start.contains("closeAudio()"))
        let ended = section(history, from: "private func importEnded(_ ticket: Int, _ outcome: HistoryImportOutcome) {", to: "\n    }\n")
        XCTAssertTrue(ended.contains("closeAudio()"))
        let open = section(history, from: "func openAudio(_ link: HistoryAudioLink, owner: UUID) {", to: "\n    }\n")
        XCTAssertTrue(open.contains("guard !isImporting else { return }"))
        let watch = section(history, from: "private func watchAudio() {", to: "\n    }\n")
        XCTAssertTrue(watch.contains("UIApplication.didEnterBackgroundNotification"))
        XCTAssertTrue(watch.contains("UIApplication.protectedDataWillBecomeUnavailableNotification"))
        XCTAssertTrue(watch.contains("self?.audio.suspend()"))
        // Errors shown are fixed text: the store's refusals or Keeper's own words.
        XCTAssertTrue(open.contains("throw OggOpusFailure(refusal.message)"))
        XCTAssertTrue(open.contains("throw OggOpusFailure(HistoryWording.audioUnavailable)"))
        XCTAssertFalse(open.contains("localizedDescription"))
        // Window times are labelled with dates where needed, and positions are counted from the window's start.
        XCTAssertTrue(audio.contains("HistoryDates.window(row, zone)"))
        XCTAssertTrue(audio.contains("Text(verbatim: HistoryWording.audioFooter)"))
    }

    /// Imported text, titles, speakers and Keeper's own words are drawn verbatim: every `Text` is `Text(verbatim:)` or
    /// a fixed literal of Keeper's, never a variable read as a localized, Markdown string.
    func testHistoryTextIsDrawnVerbatim() throws {
        for name in viewFiles {
            let text = try code(name)
            var rest = text[...]
            var checked = 0
            while let range = rest.range(of: "Text(") {
                let after = rest[range.upperBound...]
                let previous = range.lowerBound > text.startIndex ? text[text.index(before: range.lowerBound)] : " "
                if !(previous.isLetter || previous.isNumber || previous == "_") {
                    XCTAssertTrue(after.hasPrefix("verbatim:") || after.hasPrefix("\""), "\(name): Text(\(after.prefix(40))")
                    checked += 1
                }
                rest = after
            }
            XCTAssertGreaterThan(checked, name == "HistoryViews.swift" ? 20 : 8, name)
        }
        let views = try code("HistoryViews.swift")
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
        // The entry page, and on-device Ask's check of an answer it quoted (phase 6a-4).
        XCTAssertEqual(occurrences(of: "store.entry(", in: history), 2)
        // The history's own search, Today's day list and on-device Ask (phase 6a-4); all pass their hits through the check.
        XCTAssertEqual(occurrences(of: "store.search(", in: history), 3)
        let ask = section(history, from: "struct KeeperHistoryAskSource: ImportedHistoryReading {", to: "\n}\n")
        XCTAssertTrue(ask.contains("return await HistoryOnDevice.hits(found).compactMap(Self.segment)"))
        XCTAssertTrue(ask.contains("guard let entry = await HistoryOnDevice.entry(try await store.entry(id: id)) else { return nil }"))
        // Ask reads only while no import runs, and never makes the store.
        XCTAssertTrue(ask.contains("return history.isImporting ? nil : history.storeIfPresent()"))
        XCTAssertTrue(ask.contains("if history.isImporting { return .importing }"))
        XCTAssertFalse(ask.contains("makeStore("))
        XCTAssertFalse(ask.contains("LimitlessHistoryStore("))
        // Text only: no audio reaches Ask.
        for word in ["clips(", "playbackAudio(", "audio", "Clip"] {
            XCTAssertFalse(ask.contains(word), "Ask's history source names \(word)")
        }
        for read in ["func overview(", "func entries(", "func page(", "func search(", "func days(matching"] {
            XCTAssertTrue(history.contains("nonisolated static " + read), read)
        }
        for name in viewFiles {
            let text = try code(name)
            for word in ["store.entries(", "store.entry(", "store.search(", "store.dayNames(", "store.imports(", "store.clips(",
                         "store.audioDayNames(", "store.historyDayNames(", "store.playbackAudio("] {
                XCTAssertFalse(text.contains(word), "the views read only through KeeperHistory: \(name) \(word)")
            }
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

    func testTodayAndHistoryListTheSameAudioDays() throws {
        let history = try code("KeeperHistory.swift")
        let overview = section(history, from: "nonisolated static func overview(", to: "\n    }\n")
        let today = section(history, from: "nonisolated static func days(matching", to: "await shared.rememberTodayDays(")
        for read in [overview, today] {
            let combined = read.contains("let days = try await store.historyDayNames(timeZone: zone)")
            let separate = read.contains("store.dayNames(timeZone: zone)") && read.contains("store.audioDayNames(timeZone: zone)")
            XCTAssertTrue(combined || separate, "Unfiltered days must include audio as well as entries")
        }
    }

    func testAHistoryDayClearsItsAudioWhenTheStoreDisappears() throws {
        let views = try code("HistoryViews.swift")
        let day = section(views, from: "private struct HistoryDayPage:", to: "private struct HistoryEntryRow:")
        let missing = section(day, from: "guard let store = history.storeIfPresent() else {", to: "return")
        XCTAssertTrue(missing.contains("entries = []"))
        XCTAssertTrue(missing.contains("audioRows = []"))
    }

    func testAudioSliderUsesTheActualDurationEvenUnderOneSecond() throws {
        let audio = try code("HistoryAudioViews.swift")
        let slider = section(audio, from: "Slider(value:", to: "onEditingChanged:")
        XCTAssertTrue(slider.contains("in: 0...player.duration)"))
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
            // Phase 6a-4: Ask reads the history only through `KeeperHistoryAskSource` (AskSourceGuardTests), so that one
            // name is set aside here; nothing else of the history's may appear.
            let text = try code(name).replacingOccurrences(of: "KeeperHistoryAskSource", with: "")
            for word in ["KeeperHistory", "HistoryOnDevice", "LimitlessHistory", "HistoryRoute"] {
                XCTAssertFalse(text.contains(word), "\(name) names \(word)")
            }
        }
    }

    /// Ask and Today can show the same window. The departing page must not close the new page's player.
    func testOnlyTheCurrentAudioPageCanCloseItsWindow() throws {
        let audio = try code("HistoryAudioViews.swift")
        let history = try code("KeeperHistory.swift")
        XCTAssertTrue(audio.contains("@State private var audioOwner = UUID()"))
        XCTAssertTrue(audio.contains("history.audioLink == link && history.audioOwner == audioOwner"))
        XCTAssertTrue(audio.contains("history.openAudio(link, owner: audioOwner)"))
        XCTAssertTrue(audio.contains(".onDisappear { history.closeAudio(owner: audioOwner) }"))
        let load = section(audio, from: ".task(id: Reload(", to: ".task(id: player.isPlaying)")
        XCTAssertTrue(load.contains("guard !Task.isCancelled else { return }"))
        let open = section(history, from: "func openAudio(", to: "\n    }\n")
        XCTAssertTrue(open.contains("audioOwner = owner"))
        let close = section(history, from: "func closeAudio(", to: "\n    }\n")
        XCTAssertTrue(close.contains("if let owner, owner != audioOwner { return }"))
        XCTAssertTrue(close.contains("audioOwner = nil"))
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
