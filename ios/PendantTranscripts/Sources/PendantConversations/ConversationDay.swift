import Foundation
import PendantModels
import PendantTranscripts

/// Whether the Private marks can judge recordings now.
enum ConversationPrivacy {
    /// True while the marks cannot judge: the archive index is not current while a day is marked (a locked
    /// iPhone, `PrivacyMarks.unavailable`), or the marks file cannot be read (damaged, or not readable while
    /// the iPhone is locked). Every recording then reads as Private. That fails closed for showing a card,
    /// but it is not a decision that the recordings are Private, so the charge run never rewrites a card
    /// from it (`ConversationGenerator`).
    static func isUnknown(_ marks: any PrivacyMarks) async -> Bool {
        if await marks.unavailable() != nil { return true }
        if let stored = marks as? StoredPrivacyMarks, (try? stored.library.loadPrivateMarks()) == nil { return true }
        return false
    }
}

/// One day as the cards see it: its passages and conversations, read in one store call, with the Private
/// check made on the transcripts read in that same call.
struct ConversationDay: Sendable {
    let day: String
    let timeZone: String
    let spans: [ConversationSpan]
    let fingerprint: String
    /// The version of every transcript the day was read from, to check nothing changed before writing.
    let versions: [String: String]
    /// What the Private check was made on, to make it again before each write (`privacyStillHolds`).
    let recordingIDs: Set<String>
    let sources: [String: TranscriptSource]
    let privateIDs: Set<String>

    /// Reads the day through `TranscriptStore.daySnapshot`, the read Today and the hand-offs use. It
    /// writes nothing of its own; like every day read, the store first repairs its own projections if an
    /// earlier write of the store's was interrupted, exactly as on `main`.
    static func read(_ day: String, store: TranscriptStore, marks: any PrivacyMarks,
                     rules: ConversationRules) async throws -> ConversationDay {
        let snapshot = try await store.daySnapshot(day)
        return await read(snapshot, marks: marks, rules: rules)
    }

    static func read(_ snapshot: TranscriptDaySnapshot, marks: any PrivacyMarks,
                     rules: ConversationRules) async -> ConversationDay {
        let day = snapshot.day.day
        let passages = passages(in: snapshot)
        let ids = Set(passages.map(\.recordingID)).union(snapshot.transcripts.keys)
        let sources = sources(in: snapshot, among: ids)
        let privateIDs = await privateRecordings(among: ids, sources: sources, marks: marks)
        let spans = ConversationSegmenter.split(passages, day: day, privateRecordings: privateIDs,
                                                recordings: recordings(in: snapshot), rules: rules)
        let zone = snapshot.day.timeZoneIdentifier
        return ConversationDay(day: day, timeZone: zone, spans: spans,
                               fingerprint: ConversationFingerprint.day(day, timeZone: zone, spans: spans),
                               versions: snapshot.transcripts.mapValues(\.version),
                               recordingIDs: ids, sources: sources, privateIDs: privateIDs)
    }

    enum PrivacyCheck: Equatable { case unchanged, changed, unknown }

    /// The Private check made again on what the day was read from. Anything but `unchanged` means a card
    /// written now could follow a Private answer that no longer holds.
    func privacyStillHolds(_ marks: any PrivacyMarks) async -> PrivacyCheck {
        if await ConversationPrivacy.isUnknown(marks) { return .unknown }
        let now = await Self.privateRecordings(among: recordingIDs, sources: sources, marks: marks)
        return now == privateIDs ? .unchanged : .changed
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

    /// Each recording's own start and end on the wall clock, where its transcript knows the audio it was made
    /// from. The audio's duration leaves out the gaps between its pages, while passage times include them, so
    /// the end is the latest of: the start plus the duration plus the gaps known by the last words (how far
    /// the wall-clock time of the last segment that has one runs past its audio offset), the start plus the
    /// duration, and the end of every instant the transcript covers. Only the last words' drift counts: an
    /// earlier drift that a later page corrected (a clock set right part way through) says nothing about the
    /// end. Gaps after the last words are not known here.
    static func recordings(in snapshot: TranscriptDaySnapshot) -> [String: DateInterval] {
        snapshot.transcripts.compactMapValues { read in
            let transcript = read.transcript
            guard let source = transcript.sourceRevision else { return nil }
            let drifts = transcript.segments.compactMap { segment -> (offset: TimeInterval, drift: TimeInterval)? in
                guard let wall = segment.wallClockStart else { return nil }
                let drift = wall.timeIntervalSince(transcript.recordingStart.addingTimeInterval(segment.startOffset))
                return drift.isFinite ? (segment.startOffset, drift) : nil
            }
            let gaps = drifts.max { $0.offset < $1.offset }?.drift ?? 0
            let audioEnd = source.start.addingTimeInterval(max(0, source.duration))
            let end = max(audioEnd, audioEnd.addingTimeInterval(gaps), transcript.coveredSpan.end)
            return DateInterval(start: source.start, end: max(source.start, end))
        }
    }

    /// Each valid recording's source, from the transcript read with its text.
    static func sources(in snapshot: TranscriptDaySnapshot, among ids: Set<String>) -> [String: TranscriptSource] {
        var sources: [String: TranscriptSource] = [:]
        for (id, read) in snapshot.transcripts where ids.contains(id) && PrivateMarkSet.isRecordingID(id) {
            let transcript = read.transcript
            if let source = TranscriptSource.checked(recordingID: id, audio: nil, revision: transcript.sourceRevision?.revision,
                                                     span: transcript.coveredSpan, version: read.version,
                                                     untrusted: transcript.recordingID != id) {
                sources[id] = source
            }
        }
        return sources
    }

    /// The Private recordings among the day's, by the shared rule (§4.3, `SourceCheck`): an ID Keeper could
    /// not mark counts as Private, and the marks judge each transcript by the snapshot read with its text
    /// (`StoredPrivacyMarks.privateRecordings(among:snapshots:)`), failing closed while they cannot judge.
    static func privateRecordings(among ids: Set<String>, sources: [String: TranscriptSource],
                                  marks: any PrivacyMarks) async -> Set<String> {
        let invalid = ids.filter { !PrivateMarkSet.isRecordingID($0) }
        let valid = ids.subtracting(invalid)
        guard !valid.isEmpty else { return invalid }
        return invalid.union(await marks.privateRecordings(among: valid, snapshots: sources))
    }
}
