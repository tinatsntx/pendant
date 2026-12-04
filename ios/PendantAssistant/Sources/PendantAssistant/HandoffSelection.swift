import Foundation
import PendantModels

/// What a hand-off to another app is about: a day, a recording, or the results of a search.
///
/// A selection names what to read, never what was read: a search keeps its query, not its hits. Every
/// time the text is composed, including again after marks or transcripts change, `read` reads the
/// transcripts as they are then, so a retranscribed recording is quoted as it is now and never under
/// hit offsets from an older transcript.
public enum HandoffSelection: Sendable, Equatable {
    case day(String)
    case recording(String)
    case search(query: String)

    public var title: String {
        switch self {
        case .day(let day): day
        case .recording: "This recording"
        case .search(let query): "Results for “\(HandoffComposer.flatten(query))”"
        }
    }

    public var offersDailyNote: Bool {
        if case .day = self { true } else { false }
    }

    /// The passages and notes to compose from, read now.
    public func read(from reader: any TranscriptReading, marks: any PrivacyMarks,
                     includeDailyNote: Bool) async throws -> (passages: [HandoffPassage], notes: [HandoffNote]) {
        switch self {
        case .day(let day):
            let passages = try await reader.passages(onDay: day)
            guard includeDailyNote, let note = try await reader.dailyNote(onDay: day) else { return (passages, []) }
            return (passages, [note])
        case .recording(let id):
            return (try await reader.passages(ofRecording: id), [])
        case .search(let query):
            return (try await TranscriptSearch.eligiblePassages(query, reader: reader, marks: marks), [])
        }
    }
}

/// Searching transcripts for a hand-off or a Shortcut.
public enum TranscriptSearch {
    /// At most this many passages are returned: distinct passages that may leave.
    public static let limit = 200
    /// How many hits are read to find them, since repeats and Private hits do not count.
    public static let scanLimit = 5_000

    /// The first `limit` distinct passages matching a phrase that may leave, in hit order. The limit is
    /// applied after repeats and Private passages are dropped, so they cannot use it up and hide a
    /// passage that may leave. The composer checks the result again.
    public static func eligiblePassages(_ phrase: String, reader: any TranscriptReading,
                                        marks: any PrivacyMarks) async throws -> [HandoffPassage] {
        let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let found = HandoffComposer.distinct(try await reader.search(trimmed, limit: scanLimit))
        let checked = await SourceCheck.filter(found.map { SourcedItem(sources: [$0.recordingID], value: $0) }, marks: marks)
        return Array(checked.allowed.prefix(limit).map(\.value))
    }
}

extension HandoffComposer {
    /// The composer for Keeper's stored marks, bound to their hand-off revision (the settings revision
    /// plus marks still being written), so text composed before a Private tap is stale at once.
    public init(keeperMarks marks: StoredPrivacyMarks, timeZone: TimeZone = .current, limits: HandoffLimits = .standard) {
        self.init(marks: marks, revision: marks.handoffRevision, timeZone: timeZone, limits: limits)
    }
}
