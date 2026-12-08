import Foundation
import PendantAssistant
import PendantModels
import Testing

// Transcript export is off in this release (scope change after review round 6 on PR #28). Every
// release entry point refuses, whatever the payload, and the outbound gate counts every recording as
// Private. Synthetic data only.

private let morning = Date(timeIntervalSince1970: 1_796_118_060)
private let utc = TimeZone(identifier: "UTC")!
private let id = "dev:1:e1:10:0"

private struct OneDay: TranscriptReading {
    func passages(onDay day: String) async throws -> [HandoffPassage] {
        [HandoffPassage(recordingID: id, recordingStart: morning, offset: 0, date: morning, text: "Synthetic words.", source: nil)]
    }
    func dailyNote(onDay day: String) async throws -> HandoffNote? { nil }
    func search(_ phrase: String, limit: Int) async throws -> [HandoffPassage] { [] }
}

@Suite struct ExportOffTests {
    @Test func transcriptExportIsOffInThisRelease() {
        #expect(KeeperFeatures.transcriptExport == false)
    }

    /// Review of 7dd4031, Codex finding 4: every Shortcuts action, "Save AI result to Keeper" included,
    /// is off in this release (the app compiles none: `KEEPER_SHORTCUTS`, checked by
    /// `HandoffSourceGuardTests.testNoTranscriptExportIsReachable`).
    @Test func shortcutsAreOffInThisRelease() {
        #expect(KeeperFeatures.shortcuts == false)
        #expect(KeeperFeatures.shortcutsOffMessage == "Shortcuts actions are turned off in this version of Keeper.")
    }

    /// The composer Keeper builds (no `exportEnabled` argument) composes, so the text can be counted,
    /// but never releases it: `release` refuses, `isReleasable` and `isCurrent` are false.
    @Test func everyReleaseEntryPointRefusesWhileExportIsOff() async throws {
        let composer = HandoffComposer(marks: FixedPrivacyMarks(privateIDs: []), timeZone: utc)
        #expect(!composer.exportEnabled)
        let payload = try await composer.compose(question: nil, passages: try await OneDay().passages(onDay: "2026-12-01"))
        #expect(!composer.isCurrent(payload))
        #expect(!(await composer.isReleasable(payload)))
        await #expect(throws: HandoffRefusal.turnedOff) { try await composer.release(payload) }

        // The Shortcuts handlers refuse at their first step, and at release and the last check too.
        let handlers = ShortcutHandlers(reader: OneDay(), composer: composer, timeZone: utc)
        await #expect(throws: ShortcutError.self) { try await handlers.prepareTranscripts(.today, now: morning) }
        await #expect(throws: ShortcutError.self) { try await handlers.getTranscripts(.today, now: morning) }
        let prepared = ShortcutHandlers.PreparedTranscripts(payload: payload, scope: "on 2026-12-01")
        await #expect(throws: ShortcutError.self) { try await handlers.release(prepared) }
        #expect(throws: ShortcutError.self) { try handlers.checkCurrent(prepared, returning: payload.text) }
        do {
            _ = try await handlers.prepareTranscripts(.today, now: morning)
        } catch let error as ShortcutError {
            #expect(error.message == HandoffRefusal.turnedOff.message)
        }

        // The Keeper composer over stored marks refuses the same way.
        let support = FileManager.default.temporaryDirectory.appending(path: "export-off-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: support) }
        let library = AssistantLibrary(support: support)
        let marks = StoredPrivacyMarks(library: library, transcripts: FixedTranscriptSources([:]), archive: ArchivePageIndex())
        let keeper = HandoffComposer(keeperMarks: marks, timeZone: utc)
        let stored = try await keeper.compose(question: nil, passages: try await OneDay().passages(onDay: "2026-12-01"))
        #expect(!keeper.isCurrent(stored))
        await #expect(throws: HandoffRefusal.turnedOff) { try await keeper.release(stored) }
    }

    /// With export off, the gate Keeper uses judges every recording Private, whatever the marks, so no
    /// request with transcript sources can leave; with export on it uses the marks.
    @Test func theOutboundGateCountsEveryRecordingPrivateWhileExportIsOff() async {
        let support = FileManager.default.temporaryDirectory.appending(path: "export-off-gate-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: support) }
        let library = AssistantLibrary(support: support)
        let marks = StoredPrivacyMarks(library: library, transcripts: FixedTranscriptSources([:]), archive: ArchivePageIndex())
        let off = KeeperFeatures.outboundGate(marks: marks, policies: { [:] })
        #expect(await off.marks.privateRecordings(among: [id]) == [id])
        let on = KeeperFeatures.outboundGate(marks: marks, exportEnabled: true, policies: { [:] })
        #expect(await on.marks.privateRecordings(among: [id]).isEmpty)
    }
}
