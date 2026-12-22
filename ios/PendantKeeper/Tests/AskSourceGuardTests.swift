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

    /// Removes comments from Swift source, leaving string literals whole (review round 1 of PR #60, F10): a
    /// "//" inside a string is not a comment, so a URL literal is seen, and so is the code after it.
    static func strip(_ source: String) -> String {
        var scanner = SwiftCommentScanner(Array(source))
        scanner.code(untilParen: false)
        return scanner.out
    }

    /// What the Ask screens must never name: copy, share, drag, text selection, links out, hand-off and
    /// Shortcuts paths, and anything that reaches the network (#32 is off, Gate 3c is off).
    static let askScreenForbidden = ["UIPasteboard", "NSPasteboard", "ShareLink", "UIActivityViewController", "textSelection",
                                     "contextMenu", "HandoffComposer", "composer", "ShortcutHandlers", "AskAppsSection",
                                     "AskAppsMenu", "presentHandoff", "openURL", "UIApplication.shared.open", ".draggable",
                                     ".onDrag", ".copyable", ".onCopyCommand", ".pasteDestination", "URLSession",
                                     "NetworkAdapters", "PendantModelsTransport", "KEEPER_AI_NETWORK", "AIServices",
                                     ".registry()", "allowCloud", "allowHomeNetwork", "cloudAsk", "import Network", "http://",
                                     "https://"]
    /// SwiftUI's `Link`, but not `PassageLink(` or `NavigationLink(`.
    static let askScreenForbiddenPatterns = [#"(?<![A-Za-z0-9_])Link\s*\("#]

    /// Every forbidden name in `code` (comments already removed).
    static func forbidden(in code: String) -> [String] {
        askScreenForbidden.filter(code.contains)
            + askScreenForbiddenPatterns.filter { code.range(of: $0, options: .regularExpression) != nil }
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

    func testAskAndStarredRefreshThePrivacyIndexBeforeReading() throws {
        XCTAssertTrue(try code("KeeperAsk.swift").contains("engine.refreshPrivacyIndex = { await KeeperAutomation.todayPrivacyRefresh.run() }"))
        let views = try code("AskViews.swift")
        let refresh = try XCTUnwrap(views.range(of: "await ask.engine.preparePrivacyIndex()"))
        let read = try XCTUnwrap(views.range(of: "try await ask.stars.list()"))
        XCTAssertLessThan(refresh.lowerBound, read.lowerBound)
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
        // Every play button plays its `AskTurnContent` row's link, and the Ask tab builds a passage's page only
        // with `AskRoute.playing` (both tested in PendantAssistant; review round 1 of PR #60, Mac verify V1).
        XCTAssertEqual(occurrences(of: "Button { play(row.link) }", in: views), 2)
        XCTAssertEqual(occurrences(of: "play(", in: views), occurrences(of: "play(row.link)", in: views) + 1)
        XCTAssertTrue(views.contains("private func play(_ link: AskSourceLink) {\n        path.append(AskRoute.opening(link))\n    }"))
        XCTAssertEqual(occurrences(of: ".passage(recordingID:", in: views), 0)
        XCTAssertEqual(occurrences(of: "path.append(", in: views), 3)
        XCTAssertTrue(views.contains("KeeperPassageDestination(recordingID: id, offset: offset)"))
        XCTAssertTrue(views.contains("Button { onSelect(row.link.recordingID, row.link.offset) }"))
        let tab = try code("RecordingsTab.swift")
        XCTAssertTrue(tab.contains("StarredPassagesView(privacyRevision: aiState.privacyRevision, onSelect: openPassage)"))
        XCTAssertTrue(tab.contains("KeeperPassageDestination(recordingID: id, offset: offset)"))
        // The Starred list shows a star's text only as `AskStars.list()` allowed it (`AskStarRow`), and only
        // under the privacy revision it was read under (`AskStarredList`, review round 1 of PR #60, F6).
        XCTAssertTrue(views.contains("let read = try await ask.stars.list().map(AskStarRow.init)"))
        XCTAssertTrue(views.contains("list.loaded(read, token: token, revision: revision)"))
        XCTAssertTrue(views.contains("private var rows: [AskStarRow]? { list.shown(revision: privacyRevision) }"))
        XCTAssertTrue(views.contains("if let text = row.text {"))
        XCTAssertEqual(occurrences(of: "row.text", in: views), 1)
        // A passage opened while the archive can't open says why, as the Recordings tab does (F8).
        let passage = section(tab, from: "struct KeeperPassageDestination: View {", to: "\n}\n")
        XCTAssertTrue(passage.contains("} else if automation.media == nil {\n            KeeperLibraryUnavailable()"))
    }

    /// Phase 6a-4: an imported Limitless history citation or offered passage opens only the history's own entry page at
    /// its segment, on the Ask tab's stack, never a recording; it has no star; and its row says where it came from.
    func testImportedHistoryCitationsOpenTheirEntryAndHaveNoStar() throws {
        let views = try code("AskViews.swift")
        XCTAssertEqual(occurrences(of: "ImportedHistoryCitationPage(", in: views), 1)
        XCTAssertTrue(views.contains("case .history(let link):\n                        ImportedHistoryCitationPage(entryID: link.entryID, segment: link.segment, segmentHash: link.segmentHash)"))
        XCTAssertTrue(views.contains(".limitlessHistoryPages()"))
        // The star button is drawn only for a recording's citation.
        XCTAssertEqual(occurrences(of: "Button { star(row.citation) }", in: views), 1)
        let star = try XCTUnwrap(views.range(of: "Button { star(row.citation) }"))
        let guarded = try XCTUnwrap(views.range(of: "if let passage = row.link.passage {"))
        XCTAssertLessThan(guarded.lowerBound, star.lowerBound)
        XCTAssertFalse(views.contains("starred.contains(row.link)"))
        // Rows name their source.
        XCTAssertEqual(occurrences(of: "Self.source(row.sourceLabel)", in: views), 2)
        XCTAssertEqual(occurrences(of: ".accessibilityHint(Self.hint(row.sourceLabel))", in: views), 2)
        XCTAssertTrue(views.contains("AskChatWording.historyNote"))
        // The page lives with the history's views and builds its link only from a well-formed imported ID.
        let history = try code("HistoryViews.swift")
        let page = section(history, from: "struct ImportedHistoryCitationPage: View {", to: "\n}\n")
        XCTAssertTrue(page.contains("if let link = HistoryEntryLink(entryID: entryID, segment: segment, segmentHash: segmentHash) {\n            HistoryEntryScreen(link: link)"))
        XCTAssertFalse(page.contains("KeeperPassageDestination"))
    }

    /// A cited entry can push its own HistoryRoute.audio onto the same stack as the AskRoute chat and citation.
    func testAskStackAcceptsHistoryAudioFromACitation() throws {
        let tab = section(try code("AskViews.swift"), from: "struct AskTab: View {", to: "\n}\n")
        XCTAssertTrue(tab.contains("@State private var path = NavigationPath()"))
        XCTAssertTrue(tab.contains("NavigationStack(path: $path)"))
        XCTAssertTrue(tab.contains(".navigationDestination(for: AskRoute.self)"))
        XCTAssertTrue(tab.contains(".limitlessHistoryPages()"))
        let history = try code("HistoryViews.swift")
        XCTAssertTrue(history.contains("navigationDestination(for: HistoryRoute.self)"))
        let entry = section(history, from: "struct HistoryEntryScreen: View {", to: "\n}\n")
        XCTAssertTrue(entry.contains("HistoryAudioSection(rows: audioRows, zone: zone)"))
        let audio = try code("HistoryAudioViews.swift")
        XCTAssertTrue(audio.contains("NavigationLink(value: HistoryRoute.audio(row.link))"))
    }

    /// Phase 6a-4: Ask reads the imported history only through `KeeperHistoryAskSource`, made once, in `KeeperAsk.make`,
    /// beside the on-device model; nothing else in the app hands the history to Ask, a hand-off, Shortcuts, recaps or
    /// reminders, or any model source.
    func testAskReadsTheHistoryOnlyThroughItsOnDeviceSource() throws {
        let ask = try code("KeeperAsk.swift")
        XCTAssertEqual(occurrences(of: "importedHistory: KeeperHistoryAskSource()", in: ask), 1)
        XCTAssertEqual(occurrences(of: "KeeperHistoryAskSource", in: ask), 2, "the engine's source and the presence check")
        XCTAssertTrue(ask.contains("guard KeeperHistoryAskSource.isPresent() else { return nil }"))
        XCTAssertTrue(ask.contains("OnDeviceAskModel(router: router)"))
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("App")
        let all = try FileManager.default.contentsOfDirectory(atPath: app.path).filter { $0.hasSuffix(".swift") }
        for name in all where !["KeeperAsk.swift", "KeeperHistory.swift"].contains(name) {
            let text = try code(name)
            for word in ["KeeperHistoryAskSource", "ImportedHistoryReading", "ImportedHistoryRetriever", "importedHistory:",
                         "ImportedSegment"] {
                XCTAssertFalse(text.contains(word), "\(name) names \(word)")
            }
        }
    }

    /// The same Ask sessions and stars must see the first transcript even if Ask opened for history alone.
    func testHistoryOnlyAskCanReadTheFirstTranscriptWithoutRelaunch() throws {
        let ask = try code("KeeperAsk.swift")
        XCTAssertFalse(ask.contains("EmptyPassageIndex("))
        XCTAssertTrue(ask.contains("let index = KeeperPassageIndex(store: transcripts)"))
        XCTAssertTrue(ask.contains("KeeperPhraseSearch(index: index)"))
        XCTAssertTrue(ask.contains("AskStars(history: history, index: index,"))
        XCTAssertEqual(occurrences(of: "try index.currentStore()", in: ask), 2)
        let index = try code("KeeperRetrieval.swift")
        XCTAssertTrue(index.contains("KeeperTranscripts.existingStore()"))
        XCTAssertEqual(occurrences(of: "try currentStore()", in: index), 3)
        XCTAssertTrue(index.contains("try? currentStore()"))
    }

    private func section(_ text: String, from start: String, to end: String) -> String {
        guard let from = text.range(of: start) else { return "" }
        let rest = text[from.lowerBound...]
        guard let to = rest.range(of: end) else { return String(rest) }
        return String(rest[..<to.upperBound])
    }

    /// Review round 1 of PR #60: a chat screen uses the chat's live session (F1), takes questions only once its
    /// history is shown (F5), and its star buttons act on the stored star and follow stars changed elsewhere (F7).
    func testAChatScreenUsesItsLiveSessionAndStoredStars() throws {
        let views = try code("AskViews.swift")
        XCTAssertTrue(views.contains("guard model == nil, let session = await service.session(chatID: chatID) else { return }"))
        XCTAssertEqual(occurrences(of: "AskChatSession(engine:", in: views), 0)
        XCTAssertTrue(views.contains("return sessions.session(chatID: chatID)"))
        XCTAssertTrue(views.contains("service.forget(chat.id)"))
        XCTAssertTrue(views.contains("accepting: state.acceptsQuestions"))
        XCTAssertTrue(views.contains(".disabled(!accepting ||"))
        XCTAssertTrue(views.contains("_ = try? await ask.stars.toggle(citation)"))
        XCTAssertTrue(views.contains("try await ask.stars.toggle(passage)"))
        XCTAssertTrue(views.contains(".task(id: service.revision) { await loadStars() }"))
        XCTAssertFalse(views.contains("starred.contains(citation.link) {"))
        XCTAssertFalse(views.contains("starred.contains(passage.startOffset) {"))
    }

    /// Review round 1 of PR #60, F2 and F3: every dictation callback carries its dictation's token and goes
    /// through `AskDictationState`, and a start checks its token after each permission prompt.
    func testDictationCallbacksCarryTheirToken() throws {
        let dictation = try code("AskDictation.swift")
        XCTAssertTrue(dictation.contains("onResult: Self.resultHandler(for: self, token: token)"))
        XCTAssertTrue(dictation.contains("target.value?.received(token, text: text, isFinal: isFinal, failed: failed)"))
        XCTAssertTrue(dictation.contains("switch state.received(token, text: text, isFinal: isFinal, failed: failed) {"))
        XCTAssertEqual(occurrences(of: "guard state.isCurrent(token) else { return }", in: dictation), 2)
        XCTAssertTrue(dictation.contains("guard state.started(token) else {"))
        // The audio session opens only after every permission prompt, and its token is checked straight after,
        // so a cancel during a prompt never leaves the microphone's audio session active (Gemini B1).
        let lastPrompt = try XCTUnwrap(dictation.range(of: "guard state.isCurrent(token) else { return }", options: .backwards))
        let opens = try XCTUnwrap(dictation.range(of: "try DictationSession.begin("))
        XCTAssertLessThan(lastPrompt.lowerBound, opens.lowerBound)
        XCTAssertEqual(occurrences(of: "setActive(true", in: dictation), 1)
        // An input with no usable format fails with a reason before any tap is installed (Gemini G1).
        let check = try XCTUnwrap(dictation.range(of: "guard format.sampleRate > 0, format.channelCount > 0 else {"))
        let tap = try XCTUnwrap(dictation.range(of: "input.installTap("))
        XCTAssertLessThan(check.lowerBound, tap.lowerBound)
        // A scene change goes through `AskDictationState.shouldCancel(for:)`; coming back reads the permissions
        // again (Gemini G2, as amended by review round 2, H1: `testAPermissionPromptNeverCancelsTheFirstDictation`).
        let views = try code("AskViews.swift")
        XCTAssertTrue(views.contains(".onChange(of: scenePhase) { _, phase in dictation.sceneChanged(phase) }"))
        // Return adds a line; the Ask button sends (Gemini G6).
        XCTAssertFalse(views.contains(".submitLabel(.send)"))
    }

    /// Review round 1 of PR #60, Mac verify V2–V4: a turn draws its `AskTurnContent` (the "Not grounded" warning
    /// and the notices, tested in PendantAssistant) and nothing else under its answer, and a starter or template
    /// asks at once through the session, as a typed question does, rather than only filling the field.
    func testATurnDrawsItsContentAndStartersAsk() throws {
        let views = try code("AskViews.swift")
        XCTAssertTrue(views.contains("private var content: AskTurnContent { turn.content }"))
        XCTAssertTrue(views.contains("if let warning = content.notGrounded {\n                Label(warning, systemImage: \"questionmark.circle\")"))
        XCTAssertTrue(views.contains("ForEach(content.notices, id: \\.self) { notice in\n                Label(notice.text, systemImage: \"info.circle\")"))
        XCTAssertTrue(views.contains("ForEach(content.citations, id: \\.self) { row in"))
        XCTAssertTrue(views.contains("ForEach(content.results, id: \\.self) { row in"))
        for field in ["turn.notGrounded", "turn.notices", "turn.citations", "turn.results", "AskWording.notGrounded"] {
            XCTAssertEqual(occurrences(of: field, in: views), 0, field)
        }
        XCTAssertEqual(occurrences(of: "AskStarters {", in: views), 1)
        XCTAssertTrue(views.contains("AskStarters { model.session.ask($0) }"))
        XCTAssertEqual(occurrences(of: "{ ask(prompt) }", in: views), 2)
        XCTAssertEqual(occurrences(of: "draft = ", in: views), 3)
    }

    /// Review round 2 of PR #60, H1: the permission alerts of the first mic tap make the scene inactive, and that
    /// never cancels the start waiting on them. Whether a scene change cancels dictation is
    /// `AskDictationState.shouldCancel(for:)` (tested in PendantAssistant): an open mic stops when the app is
    /// interrupted, locked or sent to the background.
    func testAPermissionPromptNeverCancelsTheFirstDictation() throws {
        let views = try code("AskViews.swift")
        XCTAssertTrue(views.contains(".onChange(of: scenePhase) { _, phase in dictation.sceneChanged(phase) }"))
        // Only sending the question and closing the field cancel dictation outright.
        XCTAssertEqual(occurrences(of: "dictation.cancel()", in: views), 2)
        let dictation = try code("AskDictation.swift")
        XCTAssertTrue(dictation.contains("if state.shouldCancel(for: AskScenePhase(phase)) { cancel() }"))
        XCTAssertTrue(dictation.contains("if phase == .active { refresh() }"))
    }

    /// Review round 2 of PR #60, T2 (Gemini G4): a recording's Stars section reads its passages again after this
    /// screen saves a transcript of it, and each time the section is opened.
    func testRecordingStarsReloadAfterATranscriptSave() throws {
        let tab = try code("RecordingsTab.swift")
        XCTAssertTrue(tab.contains("@State private var transcriptSaves = 0"))
        XCTAssertTrue(tab.contains("saved: { transcriptSaves += 1 })"))
        XCTAssertTrue(tab.contains("RecordingStarsSection(recordingID: recording.id, seek: seek, transcriptSaves: transcriptSaves)"))
        XCTAssertTrue(tab.contains("loadError = nil\n            self.saved()"))
        let views = try code("AskViews.swift")
        XCTAssertTrue(views.contains(".task(id: Reload(recordingID: recordingID, revision: service.revision, transcriptSaves: transcriptSaves,\n                         expanded: expanded)) { await load() }"))
        XCTAssertTrue(views.contains("let revision: Int\n        let transcriptSaves: Int\n        let expanded: Bool"))
    }

    /// Review round 2 of PR #60, Gemini K2–K4: a Starred read sets or clears the list's problem only while it is
    /// the current read, and never for a cancelled one (K2); a chat's star tap reads the stars again only through
    /// the revision it moves (K3); a dictation session dropped without a cancel still stops the microphone and
    /// closes the record session (K4).
    func testStarredReadsOwnTheirProblemAndDictationAlwaysCleansUp() throws {
        let views = try code("AskViews.swift")
        XCTAssertTrue(views.contains("guard !Task.isCancelled else { return }\n            if list.loaded([], token: token, revision: revision) { problem = service.problem }"))
        XCTAssertTrue(views.contains("if list.loaded(read, token: token, revision: revision) { problem = nil }"))
        XCTAssertTrue(views.contains("guard !Task.isCancelled, list.isCurrent(token) else { return }\n            problem = \"Your starred passages couldn't be read just now.\""))
        XCTAssertEqual(occurrences(of: "problem = nil", in: section(views, from: "struct StarredPassagesView: View {", to: "\n}\n")), 1)
        XCTAssertEqual(occurrences(of: "await loadStars()", in: views), 1)
        XCTAssertTrue(views.contains(".task(id: service.revision) { await loadStars() }"))
        let dictation = try code("AskDictation.swift")
        XCTAssertTrue(dictation.contains("deinit { cancel() }"))
        XCTAssertTrue(dictation.contains("private func stopAudio() {\n        guard audioActive else { return }\n"))
    }

    /// Ask text is drawn verbatim: never as Markdown, which could turn model text into a link.
    func testAskTextIsDrawnVerbatim() throws {
        let views = try code("AskViews.swift")
        XCTAssertTrue(views.contains("Text(verbatim: turn.text)"))
        XCTAssertTrue(views.contains("Text(verbatim: turn.question)"))
        XCTAssertTrue(views.contains("Text(verbatim: row.result.text)"))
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

/// Reads Swift source as code, comments and string literals, keeping everything but comments. String literals
/// (plain, multi-line and raw, with interpolations holding strings of their own) are copied whole.
struct SwiftCommentScanner {
    private let chars: [Character]
    private var index = 0
    private(set) var out = ""

    init(_ chars: [Character]) { self.chars = chars }

    private func at(_ offset: Int) -> Character? {
        index + offset < chars.count ? chars[index + offset] : nil
    }

    private mutating func copy(_ count: Int) {
        let end = min(index + count, chars.count)
        out.append(contentsOf: chars[index..<end])
        index = end
    }

    /// Code up to the end, or up to the ")" closing an interpolation.
    mutating func code(untilParen: Bool) {
        var depth = 0
        while index < chars.count {
            let char = chars[index]
            if char == "/" && at(1) == "/" {
                while index < chars.count && chars[index] != "\n" { index += 1 }
            } else if char == "/" && at(1) == "*" {
                blockComment()
            } else if char == "#" || char == "\"" {
                var hashes = 0
                while at(hashes) == "#" { hashes += 1 }
                if at(hashes) == "\"" {
                    string(hashes: hashes)
                } else {
                    copy(max(hashes, 1))
                }
            } else if untilParen && char == "(" {
                depth += 1
                copy(1)
            } else if untilParen && char == ")" {
                copy(1)
                if depth == 0 { return }
                depth -= 1
            } else {
                copy(1)
            }
        }
    }

    /// A block comment, nested ones included; its line breaks are kept.
    private mutating func blockComment() {
        var depth = 0
        repeat {
            if chars[index] == "/" && at(1) == "*" {
                depth += 1
                index += 2
            } else if chars[index] == "*" && at(1) == "/" {
                depth -= 1
                index += 2
            } else {
                if chars[index] == "\n" { out.append("\n") }
                index += 1
            }
        } while depth > 0 && index < chars.count
        out.append(" ")
    }

    /// A string literal starting at `index`: `hashes` "#" then one or three quotes.
    private mutating func string(hashes: Int) {
        let multiLine = at(hashes + 1) == "\"" && at(hashes + 2) == "\""
        let quotes = multiLine ? 3 : 1
        copy(hashes + quotes)
        while index < chars.count {
            if chars[index] == "\\" && (0..<hashes).allSatisfy({ at(1 + $0) == "#" }) {
                copy(1 + hashes)
                if at(0) == "(" {
                    copy(1)
                    code(untilParen: true)
                } else {
                    copy(1)
                }
                continue
            }
            if chars[index] == "\"" && (0..<quotes).allSatisfy({ at($0) == "\"" })
                && (0..<hashes).allSatisfy({ at(quotes + $0) == "#" }) {
                copy(quotes + hashes)
                return
            }
            if !multiLine && hashes == 0 && chars[index] == "\n" { return }
            copy(1)
        }
    }
}
