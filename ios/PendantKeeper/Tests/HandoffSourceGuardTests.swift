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
        let release = offset(of: "text = try await handlers.release(prepared)", in: perform)
        let result = offset(of: "return .result(value: text)", in: perform)
        XCTAssertTrue(prepare >= 0 && prepare < mustConfirm && mustConfirm < confirm && confirm < release && release < result,
                      "perform() must prepare, confirm unless allowed, release, then return the released text")
        // Nothing but the released text is returned, and the prepared payload is never returned directly.
        XCTAssertEqual(occurrences(of: ".result(", in: perform), 1)
        XCTAssertEqual(occurrences(of: "prepared.payload", in: perform), 0)
        XCTAssertEqual(occurrences(of: "try? await requestConfirmation", in: perform), 0)
    }

    /// Share checks the text with `isReleasable` just before the share sheet opens, and the sheet only
    /// ever opens from that path.
    func testShareChecksTheTextBeforeTheShareSheetOpens() throws {
        let views = try source("HandoffViews.swift")
        let share = section(views, from: "private func share() async {", to: "\n    }\n}")
        let check = offset(of: "guard await state.isReleasable(current) else {", in: share)
        let open = offset(of: "sharing = ShareItem(text: current.text)", in: share)
        XCTAssertTrue(check >= 0 && check < open, "share() must call isReleasable before opening the share sheet")
        XCTAssertEqual(occurrences(of: "sharing = ", in: views), 1)
        XCTAssertEqual(occurrences(of: "ShareItem(text:", in: views), 1)
    }

    /// The preview cannot be selected and copied, so text that may be out of date never leaves by the
    /// clipboard without the check that Share makes.
    func testThePreviewIsNotSelectable() throws {
        let views = try source("HandoffViews.swift")
        let sheet = section(views, from: "struct HandoffSheet: View {", to: "struct ShareSheet")
        XCTAssertTrue(sheet.contains("Text(verbatim: String(payload.text.prefix("), "the preview moved; update this guard")
        XCTAssertEqual(occurrences(of: "textSelection", in: sheet), 0)
    }
}
