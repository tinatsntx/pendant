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
            let read = try await reader.day(day, includeNote: includeDailyNote)
            return (read.passages, read.note.map { [$0] } ?? [])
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

    /// The first `limit` distinct passages matching a phrase that may leave, in hit order. The search
    /// and the reading of each match's passages happen in one step (`TranscriptReading.searchMatches`),
    /// and a match whose passages no longer hold every word of the phrase (its transcript changed since
    /// it was indexed) is dropped. The limit is applied after repeats and Private passages are dropped,
    /// so they cannot use it up and hide a passage that may leave. The composer checks the result again.
    ///
    /// Throws `HandoffRefusal.stale` when two hits of one recording carry different snapshots (its
    /// transcript was saved while the search read it). The snapshots are compared before repeats are
    /// dropped, so a repeat can never hide the disagreement.
    public static func eligiblePassages(_ phrase: String, reader: any TranscriptReading,
                                        marks: any PrivacyMarks) async throws -> [HandoffPassage] {
        let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let matches = try await reader.searchMatches(trimmed, limit: scanLimit)
        let verified = matches.filter { contains(trimmed, in: $0.map(\.text).joined(separator: " ")) }
        let hits = verified.flatMap { $0 }
        // Judged on the snapshots the matches were read with, when the reader has them.
        let snapshots = try HandoffComposer.snapshots(hits, [])
        let found = HandoffComposer.distinct(hits)
        let checked = await SourceCheck.filter(found.map { SourcedItem(sources: [$0.recordingID], value: $0) }, marks: marks,
                                               snapshots: snapshots.isEmpty ? nil : snapshots)
        return Array(checked.allowed.prefix(limit).map(\.value))
    }

    /// Whether `text` holds every word of `phrase`, ignoring case and diacritics. Words are runs of
    /// letters and digits, as the transcript index splits them.
    public static func contains(_ phrase: String, in text: String) -> Bool {
        let wanted = words(phrase)
        guard !wanted.isEmpty else { return false }
        return Set(wanted).isSubset(of: Set(words(text)))
    }

    static func words(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .split(whereSeparator: { !($0.isLetter || $0.isNumber) }).map(String.init)
    }
}

extension HandoffComposer {
    /// The composer for Keeper's stored marks, bound to their privacy epoch (`StoredPrivacyMarks.epoch`),
    /// to their hand-off revision (the settings revision plus marks still being written), so text
    /// composed before a Private tap is stale at once, and to the archive index's generation and
    /// acceptance. `versions` reads saved transcript versions at release.
    public init(keeperMarks marks: StoredPrivacyMarks, versions: (any TranscriptVersionReading)? = nil,
                timeZone: TimeZone = .current, limits: HandoffLimits = .standard,
                exportEnabled: Bool = KeeperFeatures.transcriptExport) {
        let epoch = marks.epoch
        let archive = marks.archive
        self.init(marks: marks, revision: marks.handoffRevision, timeZone: timeZone, limits: limits,
                  archiveGeneration: marks.archiveGeneration, versions: versions,
                  epoch: { epoch.value }, archiveIsCurrent: { archive.current != nil }, exportEnabled: exportEnabled)
    }
}
