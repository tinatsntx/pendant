import Foundation
import PendantAssistant
import PendantTranscripts

/// Ask's passage index (phase 3a, docs/keeper-ai-design.md §5.2), read from the transcript library through
/// `TranscriptStore`'s passage reads. Retrieval (`PassageRetriever`) judges every match with the shared
/// source check; nothing here decides what may be shown or sent. Ask (phase 3b) is its first caller.
struct KeeperPassageIndex: PassageIndexReading {
    let store: TranscriptStore?

    /// A chat opened with just imported history can outlive the creation of the first transcript.
    /// Look for the shared store on each read until it exists, without creating a library.
    func currentStore() throws -> TranscriptStore? {
        if let store { return store }
        return try KeeperTranscripts.existingStore()
    }

    func timeZone() async -> TimeZone {
        if let store { return await store.timeZone }
        return await KeeperTranscripts.timeZone()
    }

    func passages(matchingAny terms: [String], days: ClosedRange<String>?, offset: Int,
                  limit: Int) async throws -> IndexedPassageRead {
        guard let store = try currentStore() else { return IndexedPassageRead(passages: [], complete: true) }
        return Self.read(try await store.passages(matchingAny: terms, days: days, offset: offset, limit: limit))
    }

    func mentions(of name: String, days: ClosedRange<String>?, limit: Int) async throws -> IndexedMentionRead {
        guard let store = try currentStore() else { return IndexedMentionRead(mentions: [], complete: true) }
        let read = try await store.mentions(of: name, days: days, limit: limit)
        return IndexedMentionRead(mentions: read.mentions.map { IndexedMention(passages: $0.passages.map(Self.passage)) },
                                  complete: read.complete, generation: read.generation)
    }

    func passages(ofRecording id: String, ordinals: ClosedRange<Int>) async throws -> IndexedPassageRead {
        guard let store = try currentStore() else { return IndexedPassageRead(passages: [], complete: true) }
        return Self.read(try await store.passages(ofRecording: id, ordinals: ordinals))
    }

    func versions(of recordingIDs: Set<String>) async -> [String: String] {
        guard let store = try? currentStore() else { return [:] }
        return await store.versions(of: recordingIDs)
    }

    static func read(_ results: TranscriptPassageResults) -> IndexedPassageRead {
        IndexedPassageRead(passages: results.passages.map(passage), complete: results.complete, generation: results.generation)
    }

    /// A passage with the provenance the index stored with it, which retrieval's source check judges.
    static func passage(_ passage: TranscriptPassage) -> IndexedPassage {
        IndexedPassage(recordingID: passage.recordingID, ordinal: passage.ordinal, startOffset: passage.startOffset,
                       endOffset: passage.endOffset, day: passage.day, date: passage.date, text: passage.text, hash: passage.hash,
                       sourceRevision: passage.sourceRevision, version: passage.version, span: passage.span)
    }
}
