import Foundation
import PendantModels

// Phase 6a-4 of the parity plan (docs/keeper-ai-design.md §23): on-device Ask over imported Limitless history. The
// history is read through `ImportedHistoryReading`, a narrow read-only protocol the app adapts from its one lazy
// history store, so this module never depends on the history library. Every segment Ask uses passes the shared source
// check with an explicit on-device destination, and, pending the owner's decision, is left out when its entry touches a
// day marked Private. Nothing here writes, copies or indexes the history, plays its audio or sends anything anywhere:
// every request that carries it names its imported source IDs, which every outbound check refuses.

/// One segment of imported Limitless history as Ask reads it: verbatim text, its entry's ID and times, and what a
/// citation needs to find it again (its position and `HistoryIdentifiers.segmentHash`).
public struct ImportedSegment: Sendable, Equatable, Hashable {
    /// The entry's imported source ID (`limitless-history/…`), never a recording ID.
    public var entryID: String
    /// Position in the entry, from 0 (0 is the title when the entry has one).
    public var ordinal: Int
    public var segmentHash: String
    public var text: String
    public var speaker: String?
    public var entryStart: Date
    public var entryEnd: Date
    /// The segment's own times, when the export had them.
    public var start: Date?
    public var end: Date?

    public init(entryID: String, ordinal: Int, segmentHash: String, text: String, speaker: String? = nil, entryStart: Date,
                entryEnd: Date, start: Date? = nil, end: Date? = nil) {
        self.entryID = entryID
        self.ordinal = ordinal
        self.segmentHash = segmentHash
        self.text = text
        self.speaker = speaker
        self.entryStart = entryStart
        self.entryEnd = entryEnd
        self.start = start
        self.end = end
    }

    /// The longest stretch a segment may touch before Ask treats its times as damaged (an entry is at most 48 hours).
    public static let longestSpan: TimeInterval = 49 * 3600

    /// When it was said: its own start, else its entry's.
    public var date: Date { start ?? entryStart }

    /// Everything it may touch: its entry's start to end joined with its own times. Nil when the times contradict
    /// themselves or run longer than `longestSpan`, which Ask treats as touching a Private day.
    public var span: DateInterval? {
        guard entryEnd >= entryStart else { return nil }
        if let start, let end, end < start { return nil }
        var lower = entryStart
        var upper = entryEnd
        for time in [start, end].compactMap({ $0 }) {
            guard time.timeIntervalSince1970.isFinite else { return nil }
            lower = min(lower, time)
            upper = max(upper, time)
        }
        guard lower.timeIntervalSince1970.isFinite, upper.timeIntervalSince1970.isFinite,
              upper.timeIntervalSince(lower) <= Self.longestSpan else { return nil }
        return DateInterval(start: lower, end: upper)
    }

    /// The reading a follow-up checks it by (`AskSourceProvenance`); nil when its span can't be known.
    public var provenance: AskSourceProvenance? {
        span.map { AskSourceProvenance(importedSegment: ordinal, hash: segmentHash, entrySpan: $0) }
    }

    var key: Key { Key(entryID: entryID, ordinal: ordinal) }

    struct Key: Hashable {
        let entryID: String
        let ordinal: Int
    }
}

/// A passage sent to the model for one answer: a recording's passage or an imported history segment.
public enum AskPassage: Sendable, Equatable, Hashable {
    case recording(RetrievedPassage)
    case imported(ImportedSegment)

    public var text: String {
        switch self {
        case .recording(let passage): passage.text
        case .imported(let segment): segment.text
        }
    }

    public var date: Date {
        switch self {
        case .recording(let passage): passage.date
        case .imported(let segment): segment.date
        }
    }

    var recording: RetrievedPassage? {
        if case .recording(let passage) = self { return passage }
        return nil
    }

    var imported: ImportedSegment? {
        if case .imported(let segment) = self { return segment }
        return nil
    }

    /// The citation of this passage, numbered and quoted as the model cited it.
    func citation(number: Int, quote: String) -> AskCitation {
        switch self {
        case .recording(let passage):
            AskCitation(number: number, recordingID: passage.recordingID, ordinal: passage.ordinal, startOffset: passage.startOffset,
                        endOffset: passage.endOffset, date: passage.date, quote: quote, passageHash: passage.passageHash,
                        recordingRevision: passage.recordingRevision, sourceVersion: passage.recordingVersion)
        case .imported(let segment):
            AskCitation(number: number, recordingID: segment.entryID, ordinal: segment.ordinal, startOffset: 0, endOffset: 0,
                        date: segment.date, quote: quote, passageHash: segment.segmentHash, recordingRevision: nil,
                        sourceVersion: ImportedHistorySource.namespace)
        }
    }

    /// The passage offered instead of an answer.
    var searchResult: AskSearchResult {
        switch self {
        case .recording(let passage):
            AskSearchResult(recordingID: passage.recordingID, offset: passage.startOffset, date: passage.date, text: passage.text)
        case .imported(let segment):
            AskSearchResult(imported: segment)
        }
    }
}

/// Whether the history can be read now.
public enum ImportedHistoryAvailability: Sendable, Equatable {
    /// No history on this iPhone. Looking never creates one.
    case none
    /// Readable, at this revision: it moves each time an import ends, so two reads at one revision saw the same history.
    case ready(revision: Int)
    /// An import is running: the history may change, and reads would wait for it.
    case importing
    /// Keeper's copy can't be opened now (the iPhone is locked, say).
    case unavailable
}

/// The imported history, read only, on this iPhone. Keeper adapts its one lazy history store (`KeeperHistoryAskSource`):
/// every segment it returns passed the history's own on-device check. Reads never write, never create the store and
/// never run during an import.
public protocol ImportedHistoryReading: Sendable {
    func availability() async -> ImportedHistoryAvailability
    /// Segments holding `phrase` (its words in order, ignoring case and accents), best first, at most `limit`, and only
    /// those starting in `interval` when given (a segment's own start, else its entry's).
    /// Apply any entry filter before the limit so unrelated entries cannot displace a qualifying name.
    func segments(matching phrase: String, startingIn interval: DateInterval?, entryIDs: Set<String>?, limit: Int) async throws -> [ImportedSegment]
    /// Every segment of one entry, in order; nil when it is no longer stored.
    func entry(_ id: String) async throws -> [ImportedSegment]?
}

/// The history couldn't be read in time: a read queued behind an import that started meanwhile.
public struct ImportedHistoryReadExpired: Error, Sendable, Equatable {
    public init() {}
}

/// Runs a history read with a deadline. The store runs an import as one step on its actor, so a read queued just as an
/// import starts would wait for the whole import; past the deadline Ask goes on without the history, and the read's
/// late result is dropped. Nothing polls: one timer per read, cancelled when the read ends.
enum ImportedHistoryDeadline {
    static func run<T: Sendable>(_ limit: Duration, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        // Take only the first result. A cancelled iterator wakes immediately, even if a store
        // operation is still queued on its actor and cannot observe cancellation yet.
        let (results, output) = AsyncStream<Result<T, any Error>>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let timer = Task {
            do { try await Task.sleep(for: limit) } catch { return }
            output.yield(.failure(ImportedHistoryReadExpired()))
        }
        let worker = Task {
            do {
                try Task.checkCancellation()
                output.yield(.success(try await work()))
            } catch {
                output.yield(.failure(error))
            }
        }
        defer {
            output.finish()
            worker.cancel()
            timer.cancel()
        }
        var iterator = results.makeAsyncIterator()
        guard let result = await iterator.next() else { throw CancellationError() }
        try Task.checkCancellation()
        return try result.get()
    }
}

/// The privacy check on imported segments for on-device Ask.
public enum ImportedHistoryPrivacy {
    /// What the check let through.
    public struct Judgement: Sendable, Equatable {
        public var allowed: [ImportedSegment]
        /// A segment was left out: its entry touches a Private day, or its ID or times can't be trusted.
        public var privateLeftOut: Bool
        /// The Private days can't be read, so every segment was left out.
        public var daysUnknown: Bool
        /// Earlier turns whose imported readings all passed the same day check as the current segments.
        var allowedTurns = Set<String>()
    }

    /// Judges `segments` now, in order:
    /// 1. The shared source check with an explicit on-device destination (`SourceCheck.filter(…, destination: .onDevice)`).
    ///    Only a segment whose one source is a well-formed imported ID is kept: a recording ID, a malformed namespace claim
    ///    or a segment with no source is never treated as history.
    /// 2. The owner hasn't yet decided whether Private day marks hide imported history from Ask, so Ask takes the
    ///    conservative default: a segment whose entry's span (joined with its own times) touches any Private day's stretch,
    ///    its first instant included, is left out. Marks hold absolute stretches, so a day marked in another zone and an
    ///    entry crossing midnight are both judged by instants. Days that can't be read leave every segment out.
    /// Explicit History browsing doesn't use this: Private switches still don't hide it there.
    public static func judge(_ segments: [ImportedSegment], marks: any PrivacyMarks) async -> Judgement {
        guard !segments.isEmpty else { return Judgement(allowed: [], privateLeftOut: false, daysUnknown: false) }
        return await judge(segments, marks: marks, earlierSpans: [:])
    }

    /// Assembly can have earlier answers based on history even when only recordings matched this question.
    static func judge(_ segments: [ImportedSegment], marks: any PrivacyMarks,
                      earlierSpans: [String: [DateInterval]]) async -> Judgement {
        let checked = await SourceCheck.filter(segments.map { SourcedItem(sources: [$0.entryID], value: $0) }, marks: marks,
                                               destination: .onDevice)
        var kept = checked.allowed.compactMap { item -> ImportedSegment? in
            item.sources == [item.value.entryID] && ImportedHistorySource.isWellFormed(item.value.entryID) ? item.value : nil
        }
        var leftOut = kept.count < segments.count
        guard let stretches = await marks.privateDayStretches() else {
            return Judgement(allowed: [], privateLeftOut: true, daysUnknown: true)
        }
        kept = kept.filter { segment in
            guard segment.ordinal >= 0, !segment.segmentHash.isEmpty,
                  let span = segment.span, !touchesPrivateDay(span, stretches) else {
                leftOut = true
                return false
            }
            return true
        }
        let allowedTurns = earlierSpans.filter { _, spans in
            !spans.isEmpty && !spans.contains(where: { touchesPrivateDay($0, stretches) })
        }.keys
        return Judgement(allowed: kept, privateLeftOut: leftOut || allowedTurns.count < earlierSpans.count,
                         daysUnknown: false, allowedTurns: Set(allowedTurns))
    }

    /// Whether `span` touches any of `stretches`, a stretch's first instant included, as recordings' spans are judged.
    public static func touchesPrivateDay(_ span: DateInterval, _ stretches: [DateInterval]) -> Bool {
        stretches.contains { span.start < $0.end && span.end >= $0.start }
    }
}

/// Finds imported history segments for a question, with the question words, the date scope and the person scope as
/// recordings' retrieval reads them. The store's phrase search is reused, one bounded read per query: the question's
/// own words together, then individual terms from this and earlier questions. Terms beyond `AskEngine.phraseWords`
/// make the search incomplete. Hits are ranked by matches to the current question's words, then earlier questions' words,
/// then the store's order. A person scope keeps hits whose speaker is that name or that sit near a mention of it in the
/// same entry (`PassageRetriever.personRadius` segments). Every hit is judged by `ImportedHistoryPrivacy` before it may
/// take a place, so left-out hits never crowd out allowed ones.
public struct ImportedHistoryRetriever: Sendable {
    public var reader: any ImportedHistoryReading
    public var marks: any PrivacyMarks
    /// How long one read may take before Ask goes on without the history (`ImportedHistoryDeadline`).
    public var deadline: Duration

    /// Hits read for one query.
    public static let scanLimit = 50
    /// Mentions of a name read for the person scope.
    public static let mentionLimit = 200
    public static let defaultDeadline: Duration = .seconds(10)

    public init(reader: any ImportedHistoryReading, marks: any PrivacyMarks, deadline: Duration = Self.defaultDeadline) {
        self.reader = reader
        self.marks = marks
        self.deadline = deadline
    }

    public struct Result: Sendable, Equatable {
        public enum Status: Sendable, Equatable {
            /// There is no history on this iPhone: nothing to say.
            case absent
            /// Searched at this revision.
            case searched(revision: Int)
            /// Not used, for this reason (`AskWording.history…`).
            case skipped(String)
        }

        public var status: Status
        /// Allowed segments, best first, at most the limit asked for.
        public var segments: [ImportedSegment]
        /// A hit was left out by `ImportedHistoryPrivacy`.
        public var privateLeftOut: Bool

        /// A term went unsearched on its own, or a phrase or person lookup reached its limit.
        public var capped = false

        public static let absent = Result(status: .absent, segments: [], privateLeftOut: false)

        static func skipped(_ reason: String) -> Result { Result(status: .skipped(reason), segments: [], privateLeftOut: false) }

        /// The revision searched, when searched.
        public var revision: Int? {
            if case .searched(let revision) = status { return revision }
            return nil
        }

        /// What the answer says about the history.
        public var notices: [AskNotice] {
            var notices: [AskNotice] = []
            if case .skipped(let reason) = status { notices.append(.historyNotSearched(reason)) }
            if privateLeftOut { notices.append(.historyPrivateLeftOut) }
            if capped { notices.append(.searchIncomplete) }
            return notices
        }
    }

    /// The history's segments for a question, at most `limit`. `days` is the date scope as day names in `zone`, the
    /// passage index's zone.
    public func retrieve(question: String, previous: [String], days: ClosedRange<String>?, zone: TimeZone, person: String?,
                         limit: Int, commitmentsOnly: Bool = false) async -> Result {
        let revision: Int
        switch await reader.availability() {
        case .none: return .absent
        case .importing: return .skipped(AskWording.historyImporting)
        case .unavailable: return .skipped(AskWording.historyUnavailable)
        case .ready(let ready): revision = ready
        }
        let plan = QueryTerms.plan(question: question, previous: previous, commitmentsOnly: commitmentsOnly)
        let personWords = person.map(QueryTerms.words) ?? []
        guard limit > 0, !plan.all.isEmpty || !personWords.isEmpty else {
            return Result(status: .searched(revision: revision), segments: [], privateLeftOut: false)
        }
        var interval: DateInterval?
        if let days {
            guard let first = PrivateDayMark.interval(of: days.lowerBound, in: zone),
                  let last = PrivateDayMark.interval(of: days.upperBound, in: zone) else {
                return .skipped(AskWording.historyUnavailable)
            }
            interval = DateInterval(start: first.start, end: max(first.start, last.end))
        }

        var candidates: [ImportedSegment]
        var capped: Bool
        var rejectedMention = false
        do {
            (candidates, capped) = try await hits(for: plan, in: interval)
            if commitmentsOnly { candidates.removeAll { !MeetingSignal.commitment($0.text) } }
            if !personWords.isEmpty, plan.all.isEmpty {
                candidates = try await read(personWords.joined(separator: " "), in: interval, limit: Self.mentionLimit)
                capped = candidates.count >= Self.mentionLimit
            } else if !personWords.isEmpty {
                let needsName = Set(candidates.filter { $0.speaker.map(QueryTerms.words) != personWords }.map(\.entryID))
                if !needsName.isEmpty {
                    // For dated hits, search their entries on both sides of midnight, before limiting mentions.
                    let mentions = try await read(personWords.joined(separator: " "), in: nil,
                                                  entryIDs: interval == nil ? nil : needsName, limit: Self.mentionLimit)
                    if mentions.count >= Self.mentionLimit { capped = true }
                    (candidates, rejectedMention) = Self.near(candidates, mentions: mentions, person: personWords)
                }
            }
        } catch {
            return .skipped(AskWording.historyUnavailable)
        }

        let judged = await ImportedHistoryPrivacy.judge(candidates, marks: marks)
        if judged.daysUnknown { return .skipped(AskWording.historyDaysUnknown) }
        // An import that started or ended meanwhile makes everything read stale.
        guard await reader.availability() == .ready(revision: revision) else { return .skipped(AskWording.historyChanged) }
        return Result(status: .searched(revision: revision), segments: Array(judged.allowed.prefix(limit)),
                      privateLeftOut: judged.privateLeftOut || rejectedMention, capped: capped)
    }

    /// One read with the deadline.
    func read(_ phrase: String, in interval: DateInterval?, entryIDs: Set<String>? = nil, limit: Int) async throws -> [ImportedSegment] {
        let reader = self.reader
        return try await ImportedHistoryDeadline.run(deadline) {
            try await reader.segments(matching: phrase, startingIn: interval, entryIDs: entryIDs, limit: limit)
        }
    }

    /// The question's hits, ranked.
    func hits(for plan: QueryTerms.Plan, in interval: DateInterval?) async throws -> ([ImportedSegment], Bool) {
        let words = plan.all
        guard !words.isEmpty else { return ([], false) }
        // An allowed segment may match only a word beyond the individual lookup budget.
        var capped = words.count > AskEngine.phraseWords
        var queries: [String] = []
        let phrase = plan.current.joined(separator: " ")
        if plan.current.count > 1 { queries.append(phrase) }
        for word in words.prefix(AskEngine.phraseWords) where !queries.contains(word) { queries.append(word) }
        var order: [ImportedSegment.Key: Int] = [:]
        var found: [ImportedSegment] = []
        for query in queries {
            let matches = try await read(query, in: interval, limit: Self.scanLimit)
            if matches.count >= Self.scanLimit { capped = true }
            for segment in matches where order[segment.key] == nil {
                order[segment.key] = found.count
                found.append(segment)
            }
        }
        let current = Set(plan.current)
        let earlier = Set(plan.earlier)
        func score(_ segment: ImportedSegment) -> (Int, Int, Int) {
            let held = Set(QueryTerms.words(segment.text))
            let together = plan.current.count > 1 && AskCitations.contains(segment.text, quote: phrase) ? 1 : 0
            return (together, held.intersection(current).count, held.intersection(earlier).count)
        }
        let scored = found.map { ($0, score($0)) }
        let ranked = scored.sorted { lhs, rhs in
            if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
            return order[lhs.0.key, default: 0] < order[rhs.0.key, default: 0]
        }.map(\.0)
        return (ranked, capped)
    }

    /// The hits a person scope keeps: spoken by that name, or within `PassageRetriever.personRadius` segments of a
    /// mention of it in the same entry.
    static func near(_ hits: [ImportedSegment], mentions: [ImportedSegment], person: [String]) -> ([ImportedSegment], Bool) {
        let byEntry = Dictionary(grouping: mentions, by: \.entryID)
        var rejected = false
        let kept = hits.filter { hit in
            if hit.speaker.map(QueryTerms.words) == person { return true }
            guard hit.ordinal >= 0, let names = byEntry[hit.entryID] else { return false }
            var invalid = false
            for name in names where name.ordinal >= 0 && abs(name.ordinal - hit.ordinal) <= PassageRetriever.personRadius {
                // The same source and the hit's span are checked again at assembly and on follow-ups.
                // A name extending beyond that span would escape those checks.
                if !name.segmentHash.isEmpty, let span = hit.span, let support = name.span,
                   span.start <= support.start, support.end <= span.end { return true }
                invalid = true
            }
            if invalid { rejected = true }
            return false
        }
        return (kept, rejected)
    }

    /// Whether every imported reading behind an earlier answer may go to the model again now (a follow-up): every
    /// source is a well-formed imported ID with readings that name a segment, its hash and its span; the history is
    /// readable at one revision throughout; each segment is still stored with the same hash; and neither the span read
    /// then nor the entry as stored now touches a Private day. Anything Ask can't confirm keeps the answer out.
    func readingsAllowed(_ ids: Set<String>, provenance: [String: [AskSourceProvenance]]) async -> Bool {
        await allowedReadingSpans(ids, provenance: provenance) != nil
    }

    /// Keep both the original and current spans for the final day check after all earlier turns have been read.
    func allowedReadingSpans(_ ids: Set<String>, provenance: [String: [AskSourceProvenance]]) async -> [DateInterval]? {
        guard !ids.isEmpty, case .ready(let revision) = await reader.availability() else { return nil }
        var spans: [DateInterval] = []
        for id in ids {
            guard ImportedHistorySource.isWellFormed(id), let readings = provenance[id], !readings.isEmpty else { return nil }
            let reader = self.reader
            guard let stored = try? await ImportedHistoryDeadline.run(deadline, { try await reader.entry(id) }) else { return nil }
            let current = await ImportedHistoryPrivacy.judge(stored, marks: marks)
            guard !current.daysUnknown else { return nil }
            let byOrdinal = Dictionary(current.allowed.map { ($0.ordinal, $0) }, uniquingKeysWith: { first, _ in first })
            for reading in readings {
                guard let ordinal = reading.segment, let hash = reading.segmentHash, let span = reading.span,
                      let now = byOrdinal[ordinal], now.entryID == id, now.segmentHash == hash,
                      let currentSpan = now.span else { return nil }
                spans.append(contentsOf: [span, currentSpan])
            }
        }
        // A Private day marked during any entry read can cover the old, wider span alone.
        guard let stretches = await marks.privateDayStretches(),
              !spans.contains(where: { ImportedHistoryPrivacy.touchesPrivateDay($0, stretches) }),
              await reader.availability() == .ready(revision: revision) else { return nil }
        return spans
    }
}

/// A passage index with nothing in it, for Ask on an iPhone that has imported Limitless history but no transcript
/// library yet: questions then search the history alone. It names days in `zone`.
public struct EmptyPassageIndex: PassageIndexReading {
    public let zone: TimeZone

    public init(zone: TimeZone) {
        self.zone = zone
    }

    public func timeZone() async -> TimeZone { zone }
    public func passages(matchingAny terms: [String], days: ClosedRange<String>?, offset: Int, limit: Int) async throws
        -> IndexedPassageRead { IndexedPassageRead(passages: [], complete: true) }
    public func mentions(of name: String, days: ClosedRange<String>?, limit: Int) async throws -> IndexedMentionRead {
        IndexedMentionRead(mentions: [], complete: true)
    }
    public func passages(ofRecording id: String, ordinals: ClosedRange<Int>) async throws -> IndexedPassageRead {
        IndexedPassageRead(passages: [], complete: true)
    }
    public func versions(of recordingIDs: Set<String>) async -> [String: String] { [:] }
}
