import Foundation
import PendantModels
import PendantTranscripts

/// One day as the cards see it: its passages and conversations, read in one store call, with the Private
/// check made on the transcripts read in that same call.
struct ConversationDay: Sendable {
    let day: String
    let timeZone: String
    let spans: [ConversationSpan]
    let fingerprint: String
    /// The version of every transcript the day was read from, to check nothing changed before writing.
    let versions: [String: String]

    /// Reads the day through `TranscriptStore.daySnapshot`, the read Today and the hand-offs use. It
    /// writes nothing of its own; like every day read, the store first repairs its own projections if an
    /// earlier write of the store's was interrupted, exactly as on `main`.
    static func read(_ day: String, store: TranscriptStore, marks: any PrivacyMarks,
                     rules: ConversationRules) async throws -> ConversationDay {
        let snapshot = try await store.daySnapshot(day)
        let passages = passages(in: snapshot)
        let privateIDs = await privateRecordings(in: snapshot, passages: passages, marks: marks)
        let spans = ConversationSegmenter.split(passages, day: day, privateRecordings: privateIDs, rules: rules)
        let zone = snapshot.day.timeZoneIdentifier
        return ConversationDay(day: day, timeZone: zone, spans: spans,
                               fingerprint: ConversationFingerprint.day(day, timeZone: zone, spans: spans),
                               versions: snapshot.transcripts.mapValues(\.version))
    }

    /// The day's passages with each one's end offset from the transcript it was read from.
    static func passages(in snapshot: TranscriptDaySnapshot) -> [SpokenPassage] {
        var ends: [String: [TimeInterval: TimeInterval]] = [:]
        for (id, transcript) in snapshot.transcripts {
            ends[id] = Dictionary(transcript.transcript.segments.map { ($0.startOffset, $0.endOffset) },
                                  uniquingKeysWith: { first, _ in first })
        }
        return snapshot.day.passages.map { passage in
            SpokenPassage(recordingID: passage.recordingID, offset: passage.offset,
                          endOffset: ends[passage.recordingID]?[passage.offset] ?? passage.offset,
                          start: passage.date, text: passage.text)
        }
    }

    /// The Private recordings among the day's, by the shared rule (§4.3, `SourceCheck`): an ID Keeper could
    /// not mark counts as Private, and the marks judge each transcript by the snapshot read with its text
    /// (`StoredPrivacyMarks.privateRecordings(among:snapshots:)`), failing closed while they cannot judge.
    static func privateRecordings(in snapshot: TranscriptDaySnapshot, passages: [SpokenPassage],
                                  marks: any PrivacyMarks) async -> Set<String> {
        let ids = Set(passages.map(\.recordingID)).union(snapshot.transcripts.keys)
        let invalid = ids.filter { !PrivateMarkSet.isRecordingID($0) }
        let valid = ids.subtracting(invalid)
        guard !valid.isEmpty else { return invalid }
        var sources: [String: TranscriptSource] = [:]
        for (id, read) in snapshot.transcripts where valid.contains(id) {
            let transcript = read.transcript
            if let source = TranscriptSource.checked(recordingID: id, audio: nil, revision: transcript.sourceRevision?.revision,
                                                     span: transcript.coveredSpan, version: read.version,
                                                     untrusted: transcript.recordingID != id) {
                sources[id] = source
            }
        }
        return invalid.union(await marks.privateRecordings(among: valid, snapshots: sources))
    }
}
