import Foundation
import PendantAssistant
import PendantModels
import Testing

// Phase 6a-1: imported Limitless history never leaves through a hand-off, Share, Copy or a Shortcuts result,
// even with export turned on (as a later release may) and marks that call nothing Private. Synthetic data only.

private let utc = TimeZone(identifier: "UTC")!
/// 2026-12-01 09:41:00 UTC.
private let morning = Date(timeIntervalSince1970: 1_796_118_060)
private let imported = ImportedHistorySource.prefix + String(repeating: "5e", count: 32)
private let recording = "dev:1:e1:10:0"
private let importedText = "SYNTHETIC-IMPORTED-7d1 the lantern history"
private let recordingText = "SYNTHETIC-RECORDING-2b8 the kite recording"

/// Marks that call nothing Private, not even an ID Keeper could never mark.
private struct NothingPrivate: PrivacyMarks {
    func privateRecordings(among ids: Set<String>) async -> Set<String> { [] }
}

private func passage(_ id: String, _ text: String, at seconds: TimeInterval = 0) -> HandoffPassage {
    HandoffPassage(recordingID: id, recordingStart: morning, offset: seconds, endOffset: seconds + 5,
                   date: morning.addingTimeInterval(seconds), text: text)
}

private struct Reader: TranscriptReading {
    var passages: [HandoffPassage]
    func passages(onDay day: String) async throws -> [HandoffPassage] { passages }
    func dailyNote(onDay day: String) async throws -> HandoffNote? { nil }
    func search(_ phrase: String, limit: Int) async throws -> [HandoffPassage] { passages }
}

@Suite struct ImportedHistoryHandoffTests {
    private let composer = HandoffComposer(marks: NothingPrivate(), timeZone: utc, exportEnabled: true)

    @Test func importedPassagesAndNotesAreLeftOutOfTheText() async throws {
        let payload = try await composer.compose(
            question: "What happened?",
            passages: [passage(imported, importedText), passage(recording, recordingText, at: 10)],
            notes: [HandoffNote(day: "2026-12-01", text: "SYNTHETIC-NOTE-mixed", sources: [recording, imported]),
                    HandoffNote(day: "2026-12-01", text: "SYNTHETIC-NOTE-imported", sources: [imported])])
        #expect(payload.text.contains(recordingText))
        #expect(!payload.text.contains("SYNTHETIC-IMPORTED"))
        #expect(!payload.text.contains("SYNTHETIC-NOTE"))
        #expect(payload.sourceRecordingIDs == [recording])
        #expect(payload.leftOutPrivate == 3)
        #expect(try await composer.release(payload) == payload.text)
    }

    @Test func onlyImportedHistoryLeavesNothingToSend() async throws {
        for id in [imported, imported.uppercased(), "limitless-history:legacy"] {
            await #expect(throws: HandoffRefusal.everythingPrivate(leftOut: 2)) {
                _ = try await composer.compose(question: nil, passages: [passage(id, importedText)],
                                               notes: [HandoffNote(day: "2026-12-01", text: "SYNTHETIC-NOTE", sources: [id])])
            }
        }
    }

    /// A payload altered after it was composed to claim an imported source is never released.
    @Test func aPayloadClaimingImportedHistoryIsNeverReleased() async throws {
        let clean = try await composer.compose(question: nil, passages: [passage(recording, recordingText)])
        for claim in [imported, imported.uppercased(), " " + imported] {
            var payload = clean
            payload.sourceRecordingIDs.insert(claim)
            payload.text += "\n" + importedText
            #expect(!composer.isCurrent(payload))
            #expect(!(await composer.isReleasable(payload)))
            await #expect(throws: HandoffRefusal.stale) { _ = try await composer.release(payload) }
        }
        #expect(try await composer.release(clean) == clean.text)
    }

    /// "Get Keeper transcripts" with export on returns no imported text.
    @Test func aShortcutReturnsNoImportedHistory() async throws {
        let handlers = ShortcutHandlers(reader: Reader(passages: [passage(imported, importedText)]), composer: composer, timeZone: utc)
        await #expect(throws: (any Error).self) { _ = try await handlers.prepareTranscripts(.today, now: morning) }
        let mixed = ShortcutHandlers(reader: Reader(passages: [passage(imported, importedText), passage(recording, recordingText, at: 10)]),
                                     composer: composer, timeZone: utc)
        let prepared = try await mixed.prepareTranscripts(.today, now: morning)
        #expect(!prepared.payload.text.contains("SYNTHETIC-IMPORTED"))
        let text = try await mixed.release(prepared)
        #expect(!text.contains("SYNTHETIC-IMPORTED"))
        #expect(text.contains(recordingText))
    }
}
