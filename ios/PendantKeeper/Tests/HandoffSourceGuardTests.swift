import Foundation
import XCTest

/// Regression guards on app code that cannot be compiled or run on Linux (App Intents and SwiftUI).
/// They read the source and fail if a privacy step on the way out of Keeper is removed: the Shortcuts
/// actions' authentication policy, the confirmation and final release of transcripts, the last check
/// before the share sheet, and the preview's selectable text (Codex review of PR #28, item 8).
final class HandoffSourceGuardTests: XCTestCase {
    private func source(_ name: String) throws -> String {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("App").appendingPathComponent(name)
        return try String(contentsOf: app, encoding: .utf8).replacingOccurrences(of: "\r\n", with: "\n")
    }

    /// The text from `start` up to `end`, which must both be present.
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

    /// Every Shortcuts action needs the iPhone itself unlocked. `.requiresAuthentication` would also
    /// accept an unlocked paired device, and `.alwaysAllowed` would run from the lock screen.
    func testEveryIntentRequiresLocalDeviceAuthentication() throws {
        let shortcuts = try source("KeeperShortcuts.swift")
        let intents = occurrences(of: ": AppIntent {", in: shortcuts)
        XCTAssertGreaterThanOrEqual(intents, 2)
        XCTAssertEqual(occurrences(of: "static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication",
                                   in: shortcuts), intents)
        XCTAssertEqual(occurrences(of: "authenticationPolicy", in: shortcuts), intents)
        XCTAssertEqual(occurrences(of: ".requiresAuthentication", in: shortcuts), 0)
        XCTAssertEqual(occurrences(of: ".alwaysAllowed", in: shortcuts), 0)
    }

    /// Get Keeper transcripts prepares the text, asks the owner unless they allowed running without
    /// asking, and returns only what the final `release` check hands back.
    func testGetTranscriptsConfirmsAndReleasesBeforeReturning() throws {
        let shortcuts = try source("KeeperShortcuts.swift")
        let intent = section(shortcuts, from: "struct GetKeeperTranscriptsIntent", to: "struct SaveAIResultIntent")
        let perform = section(intent, from: "func perform()", to: "\n    }\n}")
        let prepare = offset(of: "handlers.prepareTranscripts(", in: perform)
        let mustConfirm = offset(of: "if ShortcutHandlers.mustConfirm(withoutAskingAllowed: services.library.shortcutsMayGetTranscriptsWithoutAsking) {",
                                 in: perform)
        let confirm = offset(of: "try await requestConfirmation(actionName: .send, dialog: dialog)", in: perform)
        let release = offset(of: "let text = try await handlers.release(prepared)", in: perform)
        // The synchronous epoch check is in the expression that builds the result (round 6).
        let result = offset(of: "return .result(value: try handlers.checkCurrent(prepared, returning: text))", in: perform)
        XCTAssertTrue(prepare >= 0 && prepare < mustConfirm && mustConfirm < confirm && confirm < release && release < result,
                      "perform() must prepare, confirm unless allowed, release, then return the released text")
        // Nothing but the released text is returned, and the prepared payload is never returned directly.
        XCTAssertEqual(occurrences(of: ".result(", in: perform), 1)
        XCTAssertEqual(occurrences(of: "prepared.payload", in: perform), 0)
        XCTAssertEqual(occurrences(of: "try? await requestConfirmation", in: perform), 0)
    }

    /// Share checks the text with `isReleasable`, then synchronously with `isCurrent`, just before the
    /// share sheet opens, and the sheet only ever opens from that path. The sheet holds the payload, not
    /// its text: the text is given only by `releaseForShare` when the picked app asks for it.
    func testShareChecksTheTextBeforeTheShareSheetOpens() throws {
        let views = try source("HandoffViews.swift")
        let share = section(views, from: "private func share() async {", to: "\n    }\n}")
        let check = offset(of: "guard await state.isReleasable(current) else {", in: share)
        let current = offset(of: "guard state.isCurrent(current) else {", in: share)
        let open = offset(of: "sharing = ShareItem(payload: current)", in: share)
        XCTAssertTrue(check >= 0 && check < current && current < open,
                      "share() must call isReleasable, then isCurrent, before opening the share sheet")
        XCTAssertEqual(occurrences(of: "sharing = ShareItem", in: views), 1)
        XCTAssertEqual(occurrences(of: "ShareItem(text:", in: views), 0)
        // A failed last check tells the owner.
        let failed = section(share, from: "guard state.isCurrent(current) else {", to: "return")
        XCTAssertTrue(failed.contains("notice = Self.changedNotice"))
    }

    /// The last check runs where the text leaves Keeper: in the share sheet's item source, when the app
    /// the owner picked (Copy included, which writes the pasteboard) asks for the text. Nothing else in
    /// the hand-off writes the pasteboard or hands the sheet plain text.
    func testTheShareSheetReleasesTheTextOnlyThroughTheLastCheck() throws {
        let views = try source("HandoffViews.swift")
        XCTAssertTrue(views.contains("ShareSheet(source: CheckedShareText(release: { [state, payload = item.payload] in state.releaseForShare(payload) }))"))
        XCTAssertEqual(occurrences(of: "ShareSheet(", in: views), 1)
        XCTAssertEqual(occurrences(of: "UIActivityViewController(activityItems: [source]", in: views), 1)
        XCTAssertEqual(occurrences(of: "activityItems:", in: views), 1)
        let item = section(views, from: "final class CheckedShareText: NSObject, UIActivityItemSource {", to: "#endif")
        let give = section(item, from: "itemForActivityType activityType", to: "\n    }")
        XCTAssertTrue(give.contains("MainActor.assumeIsolated { release() }"))
        let placeholder = section(item, from: "func activityViewControllerPlaceholderItem", to: "\n    }")
        XCTAssertTrue(placeholder.contains("\"\""), "the placeholder must not carry the text")
        XCTAssertEqual(occurrences(of: "UIPasteboard", in: views), 0)
        XCTAssertEqual(occurrences(of: "ShareLink", in: views), 0)
        // A refusal as the app takes the text closes the sheet and tells the owner.
        let refused = section(views, from: ".onChange(of: state.shareRefusals) {", to: "\n        }")
        XCTAssertTrue(refused.contains("sharing = nil") && refused.contains("notice = Self.changedNotice"))

        let state = try source("KeeperHandoff.swift")
        let release = section(state, from: "func releaseForShare(_ payload: HandoffPayload) -> String? {", to: "\n    }")
        let guardCurrent = offset(of: "guard isCurrent(payload) else {", in: release)
        let refuse = offset(of: "shareRefusals += 1", in: release)
        let text = offset(of: "return payload.text", in: release)
        XCTAssertTrue(guardCurrent >= 0 && guardCurrent < refuse && refuse < text)
    }

    /// No text in the hand-off views, the preview or an AI note, can be selected and copied, so text
    /// that may be out of date never leaves by the clipboard without the last check.
    func testThePreviewIsNotSelectable() throws {
        let views = try source("HandoffViews.swift")
        let sheet = section(views, from: "struct HandoffSheet: View {", to: "struct ShareSheet")
        XCTAssertTrue(sheet.contains("Text(verbatim: String(payload.text.prefix("), "the preview moved; update this guard")
        XCTAssertTrue(views.contains("struct AINotesSection: View {"), "AI notes moved; update this guard")
        XCTAssertEqual(occurrences(of: "textSelection", in: views), 0)
        // Elsewhere only Diagnostics' file paths are selectable: no transcript or note text.
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("App")
        for file in try FileManager.default.contentsOfDirectory(atPath: app.path) where file.hasSuffix(".swift") {
            let text = try source(file)
            let allowed = file == "DiagnosticsView.swift" ? 2 : 0
            XCTAssertEqual(occurrences(of: "textSelection", in: text), allowed, file)
        }
    }

    /// The iPhone locking or unlocking moves the privacy epoch synchronously, before the sync engine
    /// hears of it (Gemini 2, round 6).
    func testLockAndUnlockMoveTheEpochBeforeTheEngineHears() throws {
        let app = try source("PendantKeeperApp.swift")
        for (callback, available) in [("applicationProtectedDataWillBecomeUnavailable", "false"),
                                      ("applicationProtectedDataDidBecomeAvailable", "true")] {
            let body = section(app, from: "func \(callback)(", to: "\n    }")
            let changed = offset(of: "KeeperMedia.protectedDataChanged()", in: body)
            let engine = offset(of: "engine.setProtectedDataAvailable(\(available))", in: body)
            XCTAssertTrue(changed >= 0 && changed < engine, callback)
        }
        let media = try source("RecordingsTab.swift")
        let changed = section(media, from: "static func protectedDataChanged() {", to: "\n    }")
        XCTAssertTrue(changed.contains("KeeperArchive.archiveChanged()"))
        let services = try source("AIServices.swift")
        XCTAssertTrue(services.contains("KeeperArchive.observePrivacyChanges { PrivacyEpoch.shared.advance() }"))
    }

    /// Only an accepted scan updates the lists or feeds automatic transcription (Codex 4, round 6), and
    /// the privacy check waits for the archive even when its media is already open (Gemini 5).
    func testOnlyAnAcceptedScanIsUsed() throws {
        let media = try source("RecordingsTab.swift")
        let scan = section(media, from: "func beginScan() -> @MainActor (RecordingIndex.Snapshot?) -> Bool {", to: "\n    }\n")
        let finish = offset(of: "accepted = privacy.finish(scan, clock: snapshot.map(Self.pageClock), unlockedThroughout: unlockedThroughout)", in: scan)
        let rejected = offset(of: "guard accepted, let snapshot else { return false }", in: scan)
        let update = offset(of: "self?.update(snapshot)", in: scan)
        XCTAssertTrue(finish >= 0 && finish < rejected && rejected < update)
        XCTAssertTrue(scan.contains("startedUnlocked && Self.isUnlocked && Self.protectedDataChanges == changesAtStart"))
        let open = section(media, from: "private static func openForPrivacy() async throws {", to: "\n    }")
        XCTAssertTrue(open.contains("_ = try await opener()"))
        XCTAssertFalse(open.contains("guard active == nil"))

        let auto = try source("KeeperAutoTranscription.swift")
        XCTAssertTrue(auto.contains("guard finish(snapshot) else { throw CocoaError(.fileReadNoPermission) }"))
    }
}
