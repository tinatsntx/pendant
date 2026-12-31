import Foundation
import XCTest

/// Regression guards on app code that cannot be compiled or run on Linux (App Intents and SwiftUI).
/// They read the source and fail if a privacy step on the way out of Keeper is removed: the Shortcuts
/// actions' authentication policy, the confirmation and final release of transcripts, the last check
/// before the share sheet, and the preview's selectable text (Codex review of PR #28, item 8).
final class HandoffSourceGuardTests: XCTestCase {
    func testArchiveUpdatePrecedesPrivacyTimeoutAndMediaPublicationWaitsForTranscription() throws {
        let app = try source("PendantKeeperApp.swift")
        XCTAssertTrue(app.contains("engine.archiveOpening && !engine.archiveReady"))
        XCTAssertTrue(app.contains("tab != .today && engine.archiveOpening && !engine.archiveReady"))
        let handoff = try source("KeeperHandoff.swift")
        let preview = section(handoff, from: "static func existingTimelineStore()", to: "\n    }\n")
        XCTAssertLessThan(offset(of: "Archive.TranscriptPageReader(in: previewRoot())", in: preview),
                          offset(of: "try existingStore()", in: preview))
        XCTAssertTrue(preview.contains("try reader.checkMarkers()"))
        XCTAssertTrue(try source("RecordingsTab.swift").contains("try? KeeperTranscripts.existingTimelineStore()"))
        XCTAssertTrue(app.contains("ProgressView(\"Updating recordings\")"))
        XCTAssertTrue(app.contains("try await engine.waitForRecordingUpdate()"))
        let ensure = section(try source("RecordingsTab.swift"), from: "static func ensurePrivacyIndex()",
                             to: "private static func openForPrivacy()")
        XCTAssertLessThan(offset(of: "try await waitForArchiveUpdate?()", in: ensure),
                          offset(of: "PrivacyIndexRefresh.ensure(", in: ensure))
        let coordinator = section(try source("KeeperAutomation.swift"), from: "private func coordinator(for",
                                  to: "func schedule(in")
        XCTAssertEqual(occurrences(of: "media = shared", in: coordinator), 1)
        XCTAssertLessThan(offset(of: "try KeeperAutoTranscription(media: shared", in: coordinator),
                          offset(of: "media = shared", in: coordinator))
    }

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
    func testOnlyConfirmedMeetingsReachTheNewClipboardAndShareProvider() throws {
        let page = try source("RecentConversations.swift")
        XCTAssertTrue(page.contains("if KeeperFeatures.selectedMeeting {"))
        XCTAssertTrue(page.contains("primaryButton: .default(Text(choice.rawValue)) { send(choice) }"))
        XCTAssertTrue(page.contains("keeperMarks: privacy.exportMarks, versions: KeeperTranscriptVersions()"))
        XCTAssertTrue(page.contains("exportEnabled: KeeperFeatures.selectedMeeting"))
        XCTAssertTrue(page.contains("let checked = try await MeetingHandoff.prepare("))
        XCTAssertTrue(page.contains("guard !Task.isCancelled, UIApplication.shared.applicationState == .active, KeeperMedia.isUnlocked,"))
        XCTAssertEqual(occurrences(of: "checked.currentText()", in: page), 3)
        XCTAssertTrue(page.contains("if #available(iOS 18.2, *), UIWritingToolsCoordinator.isWritingToolsAvailable"))
        XCTAssertTrue(page.contains("if #available(iOS 18.2, *) { MeetingEditor(request: request) }"))
        XCTAssertTrue(page.contains("guard !opened, KeeperMedia.isUnlocked, let text = request.checked.currentText() else { return }"))
        XCTAssertTrue(page.contains(".writingToolsBehavior(.complete)"))
        XCTAssertEqual(occurrences(of: "UIPasteboard.general.setItems", in: page), 1)
        XCTAssertTrue(page.contains(".localOnly: true, .expirationDate:"))
        XCTAssertTrue(page.contains("finish(nil, HandoffRefusal.stale)"))
        XCTAssertTrue(page.contains("excludedActivityTypes = [.copyToPasteboard]"))
        XCTAssertFalse(page.contains("assumeIsolated"))
        XCTAssertFalse(page.contains("exportEnabled: true"))
    }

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
        let guardCurrent = offset(of: "guard KeeperFeatures.transcriptExport, isCurrent(payload) else {", in: release)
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
        // Elsewhere only Diagnostics (file paths, rejected device status payloads) and About (the app's
        // version and build line, on main) are selectable: no transcript or note text.
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("App")
        for file in try FileManager.default.contentsOfDirectory(atPath: app.path)
        where file.hasSuffix(".swift") && file != "DiagnosticsView.swift" {
            let text = try source(file)
            if file == "AboutView.swift" {
                let selectable = occurrences(of: "textSelection", in: text)
                let versionLine = occurrences(of: "Text(info.summaryLine)\n                        .font(.footnote.monospaced())\n                        .textSelection(.enabled)", in: text)
                XCTAssertEqual(selectable, versionLine, "only the version line may be selectable in About")
            } else {
                XCTAssertEqual(occurrences(of: "textSelection", in: text), 0, file)
            }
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

    /// Every consumer that acts on recordings uses its own scan, as on `main` (review of 808ec7d, Codex
    /// finding 1): the Recordings list, its Transcribe, playback and the passage links, and automatic
    /// transcription and scheduling. A scan's verdict only decides what the privacy index holds. The
    /// privacy check still waits for the archive even when its media is already open (Gemini 5).
    func testEveryConsumerUsesItsOwnScan() throws {
        let media = try source("RecordingsTab.swift")
        // The privacy index hears how a scan ended, and nothing else does.
        let scan = section(media, from: "func beginScan() -> @MainActor (AudioScan?) -> ArchivePageIndex.ScanOutcome {", to: "\n    }\n")
        XCTAssertTrue(scan.contains("let outcome = index.finish(scan, clock: result?.clock, unlockedThroughout: unlockedThroughout)"))
        XCTAssertTrue(scan.contains("if wasMissing && outcome == .accepted { self?.privacyReadyRevision &+= 1 }"))
        XCTAssertTrue(scan.contains("return outcome"))
        XCTAssertTrue(scan.contains("startedUnlocked && Self.isUnlocked && Self.protectedDataChanges == changesAtStart"))
        // `main`'s list wiring: the list shows its own scan and hands it to `update`, exactly as on `main`.
        XCTAssertTrue(media.contains("RecordingsView(index: media.index, refreshID: media.refreshID, load: media.recordingLibrary,"))
        XCTAssertTrue(media.contains("onRefresh: media.update) { recording, index in"))
        XCTAssertTrue(media.contains("    func update(_ snapshot: RecordingIndex.Snapshot) {\n"
            + "        recordings = Dictionary(uniqueKeysWithValues: snapshot.recordings.map { ($0.id, $0) })\n"
            + "        undated = snapshot.recordings.filter { !$0.hasTrustedDate }.sorted { $0.id < $1.id }\n"
            + "        audioByDay = snapshot.audioByDay\n"
            + "        latestRecordingStart = snapshot.recordings.first?.calendarStart\n"
            + "        hasIndexed = true\n    }\n"))
        XCTAssertEqual(occurrences(of: "recordings = ", in: media), 1)
        XCTAssertTrue(media.contains("    private var recordings: [String: Recording] = [:]\n"))
        for word in ["AcceptedScans", "showLatestAccepted", "listing", "beginRefresh", "RecordingRefreshOutcome", ".superseded", "let newer"] {
            XCTAssertFalse(media.contains(word), "RecordingsTab.swift mentions " + word)
        }
        // The list itself is `main`'s, so Transcribe exports the recording of the list's own scan.
        let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let list = try String(contentsOf: ios.appendingPathComponent("PendantAudio/Sources/PendantAudioUI/RecordingsView.swift"),
                              encoding: .utf8).replacingOccurrences(of: "\r\n", with: "\n")
        let load = try String(contentsOf: ios.appendingPathComponent("PendantAudio/Sources/PendantAudio/RecordingLibraryLoad.swift"),
                              encoding: .utf8).replacingOccurrences(of: "\r\n", with: "\n")
        XCTAssertTrue(list.contains("await load.refresh(id: refreshID, force: force, makeIndex: makeIndex, onRefresh: onRefresh)"))
        XCTAssertTrue(load.contains("let snapshot = try index.refresh(reporting: { reporter.yield($0) })"))
        XCTAssertTrue(load.contains("guard attempt == activeAttempt else { return }\n"
            + "                loadedLibrary = result\n                loadedID = id\n                onRefresh(result.1)\n"))
        for word in ["beginRefresh", "RecordingRefreshOutcome", "superseded", "newer"] {
            XCTAssertFalse(list.contains(word), "RecordingsView.swift mentions " + word)
            XCTAssertFalse(load.contains(word), "RecordingLibraryLoad.swift mentions " + word)
        }
        // Nothing in PendantModels hands a scan a snapshot other than its own.
        let marks = try String(contentsOf: ios.appendingPathComponent("PendantAssistant/Sources/PendantModels/PrivateMarks.swift"),
                               encoding: .utf8)
        XCTAssertFalse(marks.contains("AcceptedScans"))
        XCTAssertFalse(marks.contains("Snapshot"))
        let open = section(media, from: "private static func openForPrivacy() async throws {", to: "\n    }")
        XCTAssertTrue(open.contains("_ = try await opener()"))
        XCTAssertFalse(open.contains("guard active == nil"))

        // Automatic transcription: its own scan, shown in the lists as on `main` (Codex findings 1 and 2
        // of the review of 7dd4031).
        let auto = try source("KeeperAutoTranscription.swift")
        let reader = section(auto, from: "private func refresh() async throws -> RecordingIndex.Snapshot {", to: "\n    }\n")
        XCTAssertTrue(reader.contains("let generation = KeeperArchive.privacyGeneration"))
        XCTAssertTrue(reader.contains("media.automaticScans.read(generation: generation) { try await self.scanArchive() }"))
        let refresh = section(auto, from: "private func scanArchive() async throws -> RecordingIndex.Snapshot {", to: "\n    }\n")
        XCTAssertTrue(refresh.contains("let scan = try await KeeperTranscriptionScan.scan("))
        XCTAssertTrue(refresh.contains("finish: media.beginScan(),"))
        XCTAssertTrue(refresh.contains("return KeeperMedia.AudioScan(snapshot)"))
        XCTAssertTrue(refresh.contains("let snapshot = scan.snapshot"))
        XCTAssertTrue(media.contains("clock = KeeperMedia.pageClock(snapshot)"))
        XCTAssertTrue(media.contains("Task.detached(priority: .userInitiated) { try AudioScan(index.refresh()) }"))
        XCTAssertTrue(refresh.contains("locked: { !UIApplication.shared.isProtectedDataAvailable },"))
        XCTAssertTrue(refresh.contains("unreadablePage: { $0.snapshot.issues.contains { $0.reason == .unreadablePage } })"))
        XCTAssertTrue(refresh.hasSuffix("        media.update(snapshot)\n        return snapshot"))
        let helper = section(auto, from: "    static func scan<Snapshot: Sendable, Outcome>(", to: "\n    }\n")
        XCTAssertTrue(helper.hasSuffix("        _ = finish(snapshot)\n        return snapshot"))
        for text in [auto] {
            XCTAssertFalse(text.contains(".superseded"))
            XCTAssertFalse(text.contains(".rejected"))
            XCTAssertFalse(text.contains("guard let snapshot = try await refresh()"))
            XCTAssertFalse(text.contains("RecordingIndex.Snapshot?"))
        }
        XCTAssertEqual(occurrences(of: "snapshot = try await refresh()\n", in: auto), 1)
        XCTAssertTrue(auto.contains("input.read(generation: { KeeperArchive.privacyGeneration }"))
        XCTAssertTrue(auto.contains("scan: { try await refresh() })"))
        XCTAssertTrue(auto.contains("mayStartClip() && KeeperMedia.isUnlocked && media.privacyIndex.current != nil"))
        XCTAssertTrue(auto.contains("try await KeeperTranscriptionScan.schedule(scan: { try await refresh() },"))
        // Transcription input is the list's: the store's save rules are `main`'s (round 18).
        XCTAssertEqual(occurrences(of: ".listedRecordings.map(Self.input)", in: auto), 2)
        XCTAssertEqual(occurrences(of: "map(Self.input)", in: auto), 2)
        XCTAssertFalse(media.contains("unreadablePages"))
        XCTAssertFalse(auto.contains("unreadablePages:"))
    }

    /// AI files can never delay sync or Bluetooth restoration (review of 808ec7d, Codex finding 3): launch
    /// makes only `KeeperPrivacy`, which reads no file, and `AIServices`, which reads the usage ledger and
    /// the activity log, is made the first time an AI feature needs it.
    func testAIFilesAreNotReadAtLaunch() throws {
        let app = try source("PendantKeeperApp.swift")
        XCTAssertFalse(app.contains("AIServices"))
        let launch = section(app, from: "didFinishLaunchingWithOptions", to: "\n    }\n")
        let privacy = offset(of: "_ = KeeperPrivacy.shared", in: launch)
        let restore = offset(of: "radio.openForRestoration()", in: launch)
        let sync = offset(of: "engine.launch()", in: launch)
        XCTAssertTrue(privacy >= 0 && privacy < restore && restore < sync)
        let services = try source("AIServices.swift")
        let plumbing = section(services, from: "final class KeeperPrivacy: Sendable {", to: "/// Keeper's AI plumbing, one per app run")
        for word in ["UsageLedger", "ActivityLog", "ledger", "activity", "AIServices.shared", "load", "read("] {
            XCTAssertFalse(plumbing.contains(word), "KeeperPrivacy mentions " + word)
        }
        XCTAssertTrue(services.contains("    static let shared: AIServices? = KeeperPrivacy.shared.map { AIServices(privacy: $0) }\n"))
        XCTAssertEqual(occurrences(of: "UsageLedger(storage:", in: services), 1)
        XCTAssertEqual(occurrences(of: "ActivityLog(storage:", in: services), 1)
        // The screens shown at launch use `KeeperPrivacy`; only AI settings and the (compiled-out)
        // Shortcuts actions make `AIServices`, and AI settings is built only when it is opened.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        for file in try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("App").path)
        where file.hasSuffix(".swift") && !["AIServices.swift", "AISettingsView.swift", "KeeperShortcuts.swift"].contains(file) {
            let text = try source(file)
            XCTAssertFalse(text.contains("AIServices.shared"), file + " makes AIServices")
            XCTAssertFalse(text.contains("AIServices?"), file + " holds AIServices")
            XCTAssertFalse(text.contains("AISettingsModel("), file + " makes AI settings")
        }
        let views = try source("KeeperViews.swift")
        XCTAssertTrue(views.contains("NavigationLink(\"AI settings\") { AISettingsDestination() }"))
        XCTAssertEqual(occurrences(of: "AISettingsView()", in: views), 1)
        XCTAssertTrue(views.contains("private struct AISettingsDestination: View {\n    var body: some View { AISettingsView() }\n}"))
        let state = try source("KeeperHandoff.swift")
        XCTAssertTrue(state.contains("static let shared = KeeperAIState(services: KeeperPrivacy.shared)"))
    }

    /// A Private switch turned off from a list removes exactly the recording shown, never an older tail
    /// past it (review at c61f5d4, Codex blocker 1): nothing about the list is passed on, so nothing
    /// can widen the change.
    func testARecordingSwitchRemovesOnlyTheRecordingShown() throws {
        let views = try source("HandoffViews.swift")
        XCTAssertTrue(views.contains("case let .recording(_, range?, _): state.setPrivate(value, recording: range)"))
        let state = try source("KeeperHandoff.swift")
        XCTAssertTrue(state.contains("try library.setPrivate(value, range: range)\n"))
        for name in ["HandoffViews.swift", "KeeperHandoff.swift", "RecordingsTab.swift"] {
            let text = try source(name)
            for word in ["endingSession", "sessionEndListing", "SessionListing"] {
                XCTAssertFalse(text.contains(word), "\(name) mentions \(word)")
            }
        }
    }

    /// Review at 712fd00: a cancelled scan is abandoned, never counted as failed (Gemini), so an older
    /// scan still running can be accepted; and the AI notes footer names the device backup (Codex 3).
    func testCancelledScansAreAbandoned() throws {
        let media = try source("RecordingsTab.swift")
        let privacyScan = section(media, from: "private static func scanForPrivacy() async {", to: "\n    }\n")
        let cancelled = section(privacyScan, from: "} catch is CancellationError {", to: "} catch {")
        XCTAssertFalse(cancelled.contains("finish("))
        XCTAssertEqual(occurrences(of: "_ = finish(nil)", in: privacyScan), 1)
        let auto = try source("KeeperAutoTranscription.swift")
        let helper = section(auto, from: "    static func scan<Snapshot: Sendable, Outcome>(", to: "\n    }\n")
        XCTAssertTrue(helper.contains("} catch is CancellationError {\n            throw CancellationError()\n        } catch {\n            _ = finish(nil)"))
        let views = try source("HandoffViews.swift")
        XCTAssertTrue(views.contains("AI notes stay on this iPhone and in its backup, and are never handed to another app."))
        // The Recordings tab's own refresh, owned by the library.
        let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let load = try String(contentsOf: ios.appendingPathComponent("PendantAudio/Sources/PendantAudio/RecordingLibraryLoad.swift"),
                              encoding: .utf8).replacingOccurrences(of: "\r\n", with: "\n")
        let refreshing = section(load, from: "} catch is CancellationError {", to: "} catch {")
        XCTAssertFalse(refreshing.contains("finish("))
        XCTAssertFalse(refreshing.contains("onRefresh("))
    }

    /// The one transcript store is opened in the iPhone's zone and keeps it until Keeper closes, as on
    /// `main`: nothing in the app moves it while it is open (review of PR #28, round 12, finding 2).
    func testTheTranscriptStoreKeepsItsZoneWhileOpen() throws {
        let handoff = try source("KeeperHandoff.swift")
        XCTAssertEqual(occurrences(of: "TranscriptStore(directory: directory, timeZone: .current,", in: handoff), 1)
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("App")
        for file in try FileManager.default.contentsOfDirectory(atPath: app.path) where file.hasSuffix(".swift") {
            let text = try source(file)
            for needle in ["setTimeZone", "NSSystemTimeZoneDidChange", "followCurrentTimeZone"] {
                XCTAssertEqual(occurrences(of: needle, in: text), 0, "\(file): \(needle)")
            }
        }
    }

    /// #32: a saved revision alone cannot establish the last page of the audio.
    func testExportRequiresThePagesOfTheTranscribedRecording() throws {
        let auto = try source("KeeperAutoTranscription.swift")
        let input = section(auto, from: "static func input(_ recording: Recording)", to: "\n    }")
        XCTAssertTrue(input.contains("firstPage: recording.firstIndex, lastPage: recording.lastIndex"))
        XCTAssertTrue(input.contains("pageCount: recording.pageCount"))
        XCTAssertTrue(try source("RecordingsTab.swift").contains("sourceRevision: KeeperAutoTranscription.input(recording).source"))
        let handoff = try source("KeeperHandoff.swift")
        let check = section(handoff, from: "static func source(of snapshot: TranscriptSnapshot, id: String)", to: "\n    }\n")
        XCTAssertTrue(check.contains("!transcript.hasVerifiedCoverage(for: id)"))
        let services = try source("AIServices.swift")
        XCTAssertTrue(services.contains("exportMarks = StoredPrivacyMarks(library: library, transcripts: KeeperTranscriptSources(use: .export),"))
        XCTAssertTrue(services.contains("HandoffComposer(keeperMarks: exportMarks, versions: KeeperTranscriptVersions())"))
        XCTAssertTrue(services.contains("gate = KeeperFeatures.outboundGate(marks: privacy.exportMarks,"))
        XCTAssertTrue(handoff.contains("if use == .export, var missing = TranscriptSource.unknown(id)"))
        XCTAssertTrue(handoff.contains("missing.untrusted = true"))
    }

    /// A transcript that names another recording than the one it was read under is untrusted (review
    /// rounds 13 to 15), and every lookup passes the ID it read under. Save AI result names the day in the store's zone, as Today does, without opening the store.
    func testUntrustedProvenanceFailsClosedAndAINotesUseTheStoreZone() throws {
        let handoff = try source("KeeperHandoff.swift")
        let check = section(handoff, from: "static func source(of snapshot: TranscriptSnapshot, id: String)", to: "\n    }\n")
        XCTAssertTrue(check.contains("TranscriptSource.checked(recordingID: id,"))
        XCTAssertTrue(check.contains("audio: nil,"))
        XCTAssertTrue(check.contains("untrusted: !transcript.hasVerifiedCoverage(for: id)"))
        XCTAssertTrue(handoff.contains("untrusted: transcript.recordingID != id)"))
        // Passages carry the ID they were read under, never the one the saved file names (round 15).
        XCTAssertTrue(handoff.contains("HandoffPassage(recordingID: id, recordingStart: transcript.recordingStart,"))
        XCTAssertFalse(handoff.contains("HandoffPassage(recordingID: transcript.recordingID"))
        XCTAssertEqual(occurrences(of: "id: match.recordingID, source: source)", in: handoff), 1)
        XCTAssertEqual(occurrences(of: "in: snapshot.transcript, id: id, source: source)", in: handoff), 1)
        // The old optional audio and clock objects are still never written (round 15).
        for file in ["KeeperHandoff.swift", "RecordingsTab.swift", "KeeperAutoTranscription.swift"] {
            let text = try source(file)
            XCTAssertFalse(text.contains("sourceAudio") || text.contains("wallClockSpan:") || text.contains("provenanceUnreadable"), file)
        }
        XCTAssertEqual(occurrences(of: "source(of: snapshot, id: id)", in: handoff), 3)
        XCTAssertEqual(occurrences(of: "id: match.recordingID)", in: handoff), 1)
        XCTAssertEqual(occurrences(of: "source(of:", in: handoff), 4)
        let shortcuts = try source("KeeperShortcuts.swift")
        let save = section(shortcuts, from: "struct SaveAIResultIntent", to: "\n}\n")
        XCTAssertTrue(save.contains("let zone = await KeeperTranscripts.timeZone()"))
        XCTAssertTrue(save.contains("now: Date(), timeZone: zone)"))
        XCTAssertFalse(save.contains("existingStore"))
        XCTAssertFalse(save.contains("timeZone: .current)"))
    }

    /// Review round 14, finding 4: whoever opens the transcript store first, its folder gets
    /// `completeUnlessOpen` protection before the store creates anything in it, as `main`'s media open
    /// did. There is one opening path, and no caller supplies its own preparation.
    func testEveryFirstOpenOfTheTranscriptStorePreparesItsProtection() throws {
        let handoff = try source("KeeperHandoff.swift")
        let open = section(handoff, from: "static func store(at directory: URL) throws -> TranscriptStore {", to: "\n    }\n")
        XCTAssertLessThan(offset(of: "guard try RecordingTime.backfillComplete(in: root)", in: open),
                          offset(of: "TranscriptStore(directory: directory", in: open))
        XCTAssertLessThan(offset(of: "try prepare(directory)", in: open), offset(of: "TranscriptStore(directory: directory", in: open))
        let prepare = section(handoff, from: "private static func prepare(_ directory: URL) throws {", to: "\n    }\n")
        XCTAssertTrue(prepare.contains("SyncJournalStore.prepare(directory, policy: IPhoneFilePolicy())"))
        XCTAssertTrue(prepare.contains("[.protectionKey: FileProtectionType.completeUnlessOpen]"))
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("App")
        for file in try FileManager.default.contentsOfDirectory(atPath: app.path) where file.hasSuffix(".swift") {
            let text = try source(file)
            XCTAssertEqual(occurrences(of: "TranscriptStore(directory:", in: text), file == "KeeperHandoff.swift" ? 1 : 0, file)
            XCTAssertEqual(occurrences(of: "prepare: {", in: text), 0, file)
        }
        XCTAssertTrue(try source("RecordingsTab.swift").contains("try KeeperTranscripts.store(at: transcriptDirectory)\n"))
    }

    /// Review round 14, finding 5: a scan rejected only for the lock feeds automatic transcription under
    /// `main`'s rule (`KeeperTranscriptionScan`), rather than throwing and asking for another wake.
    func testALockRejectedScanFollowsMainsRule() throws {
        let auto = try source("KeeperAutoTranscription.swift")
        let helper = section(auto, from: "    static func scan<Snapshot: Sendable, Outcome>(", to: "\n    }\n")
        XCTAssertTrue(helper.contains(
            "guard mayTranscribe(locked: locked(), unreadablePage: unreadablePage(snapshot)) else {\n"
                + "            _ = finish(nil)\n            throw CocoaError(.fileReadNoPermission)\n        }"))
    }

    func testMeetingActionsAreNarrowAndCheckAgainAfterEveryAwait() throws {
        let file = try source("KeeperShortcuts.swift")
        let actions = try XCTUnwrap(file.components(separatedBy: "// MARK: Opt-in meeting automation\n").last)
        XCTAssertTrue(actions.hasPrefix("#if canImport(AppIntents) && KEEPER_AI_NETWORK\n"))
        XCTAssertTrue(actions.hasSuffix("#endif\n"))
        XCTAssertEqual(occurrences(of: "#if ", in: actions), 1)
        XCTAssertEqual(occurrences(of: "#endif", in: actions), 1)
        XCTAssertEqual(occurrences(of: ": AppIntent {", in: actions), 3)
        XCTAssertEqual(occurrences(of: "static let openAppWhenRun = false", in: actions), 3)
        XCTAssertEqual(occurrences(of: "ReturnsValue<String>", in: actions), 1)
        let get = section(actions, from: "struct NextKeeperMeetingIntent", to: "struct SaveKeeperMeetingNotesIntent")
        XCTAssertFalse(get.contains("@Parameter"))
        XCTAssertTrue(get.contains("MeetingShortcuts.issue(candidate)"))
        XCTAssertTrue(actions.contains("MeetingShortcuts.prepare(original: original)"))
        XCTAssertTrue(actions.contains("enabled > 0, KeeperMedia.isUnlocked"))
        XCTAssertTrue(actions.contains("since > 0, since == MeetingShortcuts.since"))
        XCTAssertTrue(actions.contains("lockRevision == KeeperMedia.protectedDataChanges"))
        XCTAssertTrue(actions.contains("HandoffComposer(keeperMarks: privacy.exportMarks, versions: KeeperTranscriptVersions()"))
        XCTAssertTrue(actions.contains("MeetingHandoff.prepare(lines: lines"))
        XCTAssertTrue(actions.contains("readAt: epoch, composer: composer"))
        XCTAssertTrue(actions.contains("return handoff.currentText()"))
        XCTAssertTrue(actions.contains("try write(book)\n        guard let prompt = candidate.current"))
        XCTAssertTrue(actions.contains("book.finish(original: original, verified: prompt"))
        XCTAssertTrue(actions.contains(".completeFileProtection"))
        XCTAssertTrue(actions.contains("isExcludedFromBackup = true"))
        for word in ["UIPasteboard", "KeeperHistory", "KeeperFeatures.selectedMeeting", "exportEnabled: true"] {
            XCTAssertFalse(actions.contains(word))
        }
    }

    /// The general search, date, note and transcript actions stay compiled out. The only new text
    /// output is the opt-in, locally authenticated meeting action checked separately above.
    func testGeneralTranscriptExportRemainsOff() throws {
        let file = try source("KeeperShortcuts.swift")
        let blocks = file.components(separatedBy: "// MARK: Opt-in meeting automation\n")
        XCTAssertEqual(blocks.count, 2)
        let shortcuts = blocks[0]
        let compiledOut = section(shortcuts, from: "#if KEEPER_TRANSCRIPT_EXPORT", to: "#endif")
        XCTAssertTrue(compiledOut.contains("struct GetKeeperTranscriptsIntent: AppIntent {"))
        XCTAssertTrue(compiledOut.contains("enum KeeperTranscriptScope: String, AppEnum {"))
        let intent = section(compiledOut, from: "struct GetKeeperTranscriptsIntent", to: "\n}\n")
        let perform = section(intent, from: "func perform()", to: "let selection")
        XCTAssertTrue(perform.contains("guard KeeperFeatures.transcriptExport else { throw KeeperShortcutError(message: HandoffRefusal.turnedOff.message) }"))
        // Outside that block, the only intent saves text into Keeper and returns a confirmation.
        let compiled = shortcuts.replacingOccurrences(of: compiledOut, with: "")
        XCTAssertEqual(occurrences(of: ": AppIntent {", in: compiled), 1)
        XCTAssertTrue(compiled.contains("struct SaveAIResultIntent: AppIntent {"))
        XCTAssertTrue(compiled.contains("return .result(value: message)"))
        XCTAssertEqual(occurrences(of: ".result(", in: compiled), 1)
        // The legacy intents compile only under KEEPER_SHORTCUTS. Save AI result's
        // `perform` refuses while `KeeperFeatures.shortcuts` is off.
        let firstCondition = shortcuts.components(separatedBy: "\n").first { $0.hasPrefix("#if") }
        XCTAssertEqual(firstCondition, "#if canImport(AppIntents) && KEEPER_SHORTCUTS")
        XCTAssertEqual(occurrences(of: "\nimport ", in: shortcuts.components(separatedBy: "#if canImport(AppIntents) && KEEPER_SHORTCUTS")[0]), 0)
        XCTAssertTrue(shortcuts.hasSuffix("#endif\n"))
        XCTAssertEqual(occurrences(of: "#if ", in: shortcuts), 2)
        XCTAssertEqual(occurrences(of: "#endif", in: shortcuts), 2)
        let save = section(compiled, from: "struct SaveAIResultIntent", to: "\n}\n")
        let savePerform = section(save, from: "func perform()", to: "let zone")
        XCTAssertTrue(savePerform.hasPrefix("func perform() async throws -> some IntentResult & ReturnsValue<String> {\n"
            + "        guard KeeperFeatures.shortcuts else { throw KeeperShortcutError(message: KeeperFeatures.shortcutsOffMessage) }\n"))
        // The conditions are defined nowhere.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let project = try String(contentsOf: root.appendingPathComponent("PendantKeeper.xcodeproj/project.pbxproj"), encoding: .utf8)
        XCTAssertFalse(project.contains("KEEPER_TRANSCRIPT_EXPORT"))
        XCTAssertFalse(project.contains("KEEPER_SHORTCUTS"))
        // No other app file declares an intent, an App Shortcut or an intent type.
        for file in try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("App").path)
        where file.hasSuffix(".swift") && file != "KeeperShortcuts.swift" {
            let text = try source(file)
            for word in [": AppIntent", "AppShortcutsProvider", ": AppEnum", ": AppEntity", "import AppIntents"] {
                XCTAssertFalse(text.contains(word), "\(file) mentions \(word)")
            }
        }
        let app = root.appendingPathComponent("App")
        for file in try FileManager.default.contentsOfDirectory(atPath: app.path) where file.hasSuffix(".swift") {
            let text = try source(file)
            XCTAssertEqual(occurrences(of: "AppShortcutsProvider", in: text), 0, file)
            // Every hand-off entry point is behind the flag.
            for entry in ["AskAppsSection(selection:", "AskAppsMenu(selection:"] {
                var rest = text[...]
                while let found = rest.range(of: entry) {
                    let from = text.index(found.lowerBound, offsetBy: -200, limitedBy: text.startIndex) ?? text.startIndex
                    let before = text[from..<found.lowerBound]
                    XCTAssertTrue(before.contains("if KeeperFeatures.transcriptExport"), "\(file): \(entry) not behind the flag")
                    rest = text[found.upperBound...]
                }
            }
        }
        let views = try source("HandoffViews.swift")
        for (name, end) in [("struct AskAppsMenu: View {", "private var menu"), ("struct AskAppsSection: View {", "private var section")] {
            let body = section(views, from: name, to: end)
            XCTAssertTrue(body.contains("if KeeperFeatures.transcriptExport {"), name)
        }
        let tab = try source("RecordingsTab.swift")
        XCTAssertTrue(tab.contains(".environment(\\.presentHandoff, presentHandoff)"))
        let present = section(tab, from: "private var presentHandoff: (@MainActor @Sendable (HandoffRequest) -> Void)? {", to: "\n    }")
        XCTAssertTrue(present.contains("guard KeeperFeatures.transcriptExport else { return nil }"))
        let sheet = section(tab, from: ".sheet(item: $handoff) { request in", to: "\n        }")
        XCTAssertTrue(sheet.contains("if KeeperFeatures.transcriptExport {"))
        let state = try source("KeeperHandoff.swift")
        XCTAssertTrue(state.contains("guard KeeperFeatures.transcriptExport, isCurrent(payload) else {"))
        let settings = try source("AISettingsView.swift")
        let toggle = section(settings, from: "if KeeperFeatures.transcriptExport {", to: "ConfigStatusSection")
        XCTAssertTrue(toggle.contains("Let Shortcuts get transcripts without asking"))
        XCTAssertEqual(occurrences(of: "Toggle(\"Let Shortcuts get transcripts without asking\"", in: settings), 1)
        let services = try source("AIServices.swift")
        XCTAssertTrue(services.contains("gate = KeeperFeatures.outboundGate(marks: privacy.exportMarks, policies:"))
        XCTAssertFalse(services.contains("gate = marks.outboundGate("))
    }
}
