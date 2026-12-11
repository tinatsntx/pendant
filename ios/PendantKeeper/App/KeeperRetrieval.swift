import Foundation
import PendantAssistant
import PendantTranscripts

/// Ask's passage index (phase 3a, docs/keeper-ai-design.md §5.2), read from the transcript library through
/// `TranscriptStore`'s passage reads. Retrieval (`PassageRetriever`) judges every match with the shared
/// source check; nothing here decides what may be shown or sent. Ask (phase 3b) is its first caller.
struct KeeperPassageIndex: PassageIndexReading {
    let store: TranscriptStore

    func timeZone() async -> TimeZone { await store.timeZone }

    func passages(matchingAny terms: [String], days: ClosedRange<String>?, limit: Int) async throws -> IndexedPassageRead {
        Self.read(try await store.passages(matchingAny: terms, days: days, limit: limit))
    }

    func passages(mentioning phrase: String, days: ClosedRange<String>?, limit: Int) async throws -> IndexedPassageRead {
        Self.read(try await store.passages(mentioning: phrase, days: days, limit: limit))
    }

    func passages(ofRecording id: String, ordinals: ClosedRange<Int>) async throws -> IndexedPassageRead {
        Self.read(try await store.passages(ofRecording: id, ordinals: ordinals))
    }

    static func read(_ results: TranscriptPassageResults) -> IndexedPassageRead {
        IndexedPassageRead(passages: results.passages.map {
            IndexedPassage(recordingID: $0.recordingID, ordinal: $0.ordinal, startOffset: $0.startOffset, endOffset: $0.endOffset,
                           day: $0.day, date: $0.date, text: $0.text, hash: $0.hash, sourceRevision: $0.sourceRevision)
        }, complete: results.complete)
    }
}
