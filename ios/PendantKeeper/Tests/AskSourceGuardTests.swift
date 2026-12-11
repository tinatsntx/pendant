import Foundation
import XCTest

/// Regression guards on Keeper's Ask adapter (phase 3b-1), which cannot be compiled or run on Linux. They
/// read the source and fail if Ask stops using the on-device adapters only, reaches the network adapters or
/// the transport module, or gains a copy or share path while export is off (#32).
final class AskSourceGuardTests: XCTestCase {
    private func source(_ name: String) throws -> String {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("App").appendingPathComponent(name)
        return try String(contentsOf: app, encoding: .utf8).replacingOccurrences(of: "\r\n", with: "\n")
    }

    /// The source with its comments removed, so a comment naming what is forbidden can't hide or fake a use.
    private func code(_ name: String) throws -> String {
        Self.strip(try source(name))
    }

    /// Removes comments from Swift source.
    static func strip(_ source: String) -> String {
        source.components(separatedBy: "\n").map { line in
            line.range(of: "//").map { String(line[..<$0.lowerBound]) } ?? line
        }.joined(separator: "\n")
    }

    /// What the Ask screens must never name: copy, share, drag, text selection, links out, hand-off and
    /// Shortcuts paths, and anything that reaches the network (#32 is off, Gate 3c is off).
    static let askScreenForbidden = ["UIPasteboard", "NSPasteboard", "ShareLink", "UIActivityViewController", "textSelection",
                                     "contextMenu", "HandoffComposer", "composer", "ShortcutHandlers", "AskAppsSection",
                                     "AskAppsMenu", "presentHandoff", "openURL", "URLSession", "NetworkAdapters",
                                     "PendantModelsTransport", "KEEPER_AI_NETWORK", "AIServices", ".registry()", "allowCloud",
                                     "allowHomeNetwork", "cloudAsk", "import Network", "http://", "https://"]

    /// Every forbidden name in `code` (comments already removed).
    static func forbidden(in code: String) -> [String] {
        askScreenForbidden.filter(code.contains)
    }

    func testAskUsesTheOnDeviceAdaptersOnly() throws {
        let ask = try code("KeeperAsk.swift")
        XCTAssertTrue(ask.contains("factories: ModelRegistry.builtInFactories"))
        XCTAssertTrue(ask.contains("OnDeviceAskModel(router: router)"))
        XCTAssertTrue(ask.contains("[.ask: .onDeviceOnly]"))
        for forbidden in ["NetworkAdapters", "PendantModelsTransport", "KEEPER_AI_NETWORK", ".registry()", "AIServices",
                          "savedCredentials", "allowCloud", "allowHomeNetwork", "URLSession"] {
            XCTAssertFalse(ask.contains(forbidden), "KeeperAsk.swift uses \(forbidden)")
        }
    }

    func testAskHasNoCopyOrShare() throws {
        let ask = try code("KeeperAsk.swift")
        for forbidden in ["UIPasteboard", "ShareLink", "UIActivityViewController", "HandoffComposer", "composer",
                          "ShortcutHandlers", "openURL"] {
            XCTAssertFalse(ask.contains(forbidden), "KeeperAsk.swift uses \(forbidden)")
        }
    }

    func testAskHistoryLivesInAssistantLibraryAndIsNotACache() throws {
        let ask = try code("KeeperAsk.swift")
        XCTAssertTrue(ask.contains("AssistantStore(support: library.support)"))
        XCTAssertFalse(ask.contains("Assistant Cache"))
        XCTAssertFalse(ask.contains("isExcludedFromBackup"))
    }

    private func occurrences(of needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }

    /// The Ask screens (phase 3b-2): no copy, share, text selection, hand-off or Shortcuts path on Ask text, and
    /// nothing that reaches the network, the network adapters or the transport module (#32 is off, Gate 3c is off).
    func testAskScreensHaveNoCopyShareOrNetworkPath() throws {
        for name in ["AskViews.swift", "AskDictation.swift", "KeeperTabs.swift"] {
            XCTAssertEqual(Self.forbidden(in: try code(name)), [], name)
        }
    }

    /// Review round 1 of PR #60, F10: the guard reads past string literals (a URL can't hide what follows it,
    /// and is itself caught), and catches every way out of the screen: links, opening URLs, drag and copy.
    func testTheGuardSeesPastStringsAndCatchesEveryWayOut() {
        let planted = #"let page = "https://example.invalid"; UIPasteboard.general.string = page // a comment"#
        let code = Self.strip(planted)
        XCTAssertTrue(code.contains("https://"), "a URL literal was taken for a comment")
        XCTAssertTrue(code.contains("UIPasteboard"), "code after a URL literal was hidden")
        XCTAssertFalse(code.contains("a comment"))
        // An escaped quote doesn't end the string; a comment after the string is still removed.
        XCTAssertTrue(Self.strip(#"let quote = "a \" // still a string""#).contains("still a string"))
        XCTAssertFalse(Self.strip(#"let quote = "a \" b" // a comment"#).contains("a comment"))
        // Raw strings and block and doc comments.
        XCTAssertTrue(Self.strip(##"let raw = #"x "// still raw" y"#; ShareLink(item: raw)"##).contains("ShareLink"))
        XCTAssertFalse(Self.strip("/* UIPasteboard */ let a = 1").contains("UIPasteboard"))
        XCTAssertFalse(Self.strip("/// UIPasteboard\nlet a = 1").contains("UIPasteboard"))
        XCTAssertTrue(Self.strip("/* a */ UIPasteboard").contains("UIPasteboard"))
        for plant in [#"Link("Open", destination: page)"#, "UIApplication.shared.open(page)", "Text(answer).draggable(answer)",
                      "Text(answer).onDrag { NSItemProvider() }", "Text(answer).copyable([answer])", #"let page = "http://x""#,
                      #"let page = "https://x""#, "UIPasteboard.general.string = answer", "ShareLink(item: answer)",
                      "Text(answer).textSelection(.enabled)"] {
            XCTAssertFalse(Self.forbidden(in: Self.strip(plant)).isEmpty, "the guard missed \(plant)")
        }
    }

    /// Ask is opened in one place, the app's `KeeperAskService`, through the on-device adapter (`KeeperAsk.open`).
    func testAskIsOpenedOnceThroughTheOnDeviceAdapter() throws {
        let views = try code("AskViews.swift")
        XCTAssertEqual(occurrences(of: "KeeperAsk.open()", in: views), 1)
        XCTAssertEqual(occurrences(of: "AskEngine(", in: views), 0)
        XCTAssertEqual(occurrences(of: "KeeperAsk.make(", in: views), 0)
        let app = try code("PendantKeeperApp.swift")
        XCTAssertEqual(occurrences(of: "KeeperAskService()", in: app), 1)
        XCTAssertTrue(app.contains(".environment(delegate.ask)"))
    }

    /// Citations, offered passages and stars open audio through `Destination.passage(recordingID:offset:)`'s
    /// recording view, the one Today and Search use.
    func testCitationsAndStarsOpenTheirPassage() throws {
        let views = try code("AskViews.swift")
        XCTAssertTrue(views.contains("Button { play(citation.link) }"))
        XCTAssertTrue(views.contains("Button { play(PassageLink(recordingID: result.recordingID, offset: result.offset)) }"))
        XCTAssertTrue(views.contains("KeeperPassageDestination(recordingID: id, offset: offset)"))
        XCTAssertTrue(views.contains("Button { onSelect(row.link.recordingID, row.link.offset) }"))
        let tab = try code("RecordingsTab.swift")
        XCTAssertTrue(tab.contains("StarredPassagesView(privacyRevision: aiState.privacyRevision, onSelect: openPassage)"))
        XCTAssertTrue(tab.contains("KeeperPassageDestination(recordingID: id, offset: offset)"))
        // The Starred list shows a star's text only as `AskStars.list()` allowed it (`AskStarRow`).
        XCTAssertTrue(views.contains("rows = try await ask.stars.list().map(AskStarRow.init)"))
        XCTAssertTrue(views.contains("if let text = row.text {"))
    }

    /// Ask text is drawn verbatim: never as Markdown, which could turn model text into a link.
    func testAskTextIsDrawnVerbatim() throws {
        let views = try code("AskViews.swift")
        XCTAssertTrue(views.contains("Text(verbatim: turn.text)"))
        XCTAssertTrue(views.contains("Text(verbatim: turn.question)"))
        XCTAssertTrue(views.contains("Text(verbatim: result.text)"))
        XCTAssertTrue(views.contains("Text(verbatim: text)"))
        XCTAssertFalse(views.contains("Text(turn.text)"))
        XCTAssertFalse(views.contains("AttributedString(markdown"))
    }

    /// The mic dictates on this iPhone only, and is off (saying why) when on-device recognition isn't available.
    func testDictationIsOnDeviceOnly() throws {
        let dictation = try code("AskDictation.swift")
        XCTAssertTrue(dictation.contains("session.request.requiresOnDeviceRecognition = true"))
        XCTAssertFalse(dictation.contains("requiresOnDeviceRecognition = false"))
        XCTAssertEqual(occurrences(of: "recognitionTask(with: request)", in: dictation), 1)
        XCTAssertTrue(dictation.contains("let recognizer = SFSpeechRecognizer(locale: locale), recognizer.supportsOnDeviceRecognition else {"))
        XCTAssertTrue(dictation.contains("onDevice: recognizer?.supportsOnDeviceRecognition ?? false,"))
        let views = try code("AskViews.swift")
        XCTAssertTrue(views.contains(".disabled(!(dictation.availability?.isReady ?? false) && !dictation.listening)"))
        XCTAssertTrue(views.contains("if let reason = dictation.availability?.reason {"))
    }
}
