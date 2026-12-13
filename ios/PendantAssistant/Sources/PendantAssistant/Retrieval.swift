import Foundation
import PendantModels

// Phase 3a (docs/keeper-ai-design.md §2.3, §7 row 3a): retrieval for Ask, on device, with no model call
// and no network. Keeper's passage index (`passage_fts` in the transcript library's search database)
// is read through `PassageIndexReading`, which the app adapts from `TranscriptStore`'s read API. Every
// match goes through the shared source check (`SourceCheck.filter`, phase 2b) before it is returned:
// Private recordings and days, and sources Keeper cannot judge, are never returned. The check judges the
// provenance the index stored with the passages (JSON version, source revision, covered span), the
// version behind the text actually returned, never whatever the JSON says by then; a passage whose
// version is no longer the saved transcript's is not returned at all.

/// One passage as the passage index holds it.
public struct IndexedPassage: Sendable, Equatable, Hashable {
    public var recordingID: String
    /// Position among its recording's passages, from 0. Neighbours differ by one.
    public var ordinal: Int
    /// Seconds into the recording's audio.
    public var startOffset: TimeInterval
    public var endOffset: TimeInterval
    /// The `yyyy-MM-dd` day it starts on, in the index's zone.
    public var day: String
    public var date: Date
    public var text: String
    /// A digest of the recording ID, offsets and text (`TranscriptPassage.hash`).
    public var hash: String
    /// The recording's source revision when its transcript was saved with one.
    public var sourceRevision: String?
    /// The version of the transcript JSON the passage was indexed from (`TranscriptSnapshot.version`).
    /// Empty when unknown, which matches no saved transcript, so such a passage is never returned.
    public var version: String
    /// The transcript's covered span (`Transcript.coveredSpan`) when it was indexed, when known.
    public var span: DateInterval?

    public init(recordingID: String, ordinal: Int, startOffset: TimeInterval, endOffset: TimeInterval, day: String,
                date: Date, text: String, hash: String, sourceRevision: String?, version: String = "",
                span: DateInterval? = nil) {
        self.recordingID = recordingID
        self.ordinal = ordinal
        self.startOffset = startOffset
        self.endOffset = endOffset
        self.day = day
        self.date = date
        self.text = text
        self.hash = hash
        self.sourceRevision = sourceRevision
        self.version = version
        self.span = span
    }
}

/// A mention of a name: one passage holding its words in order, or two neighbouring passages of one
/// recording, the first ending with the name's first words and the next starting with the rest.
public struct IndexedMention: Sendable, Equatable, Hashable {
    public var passages: [IndexedPassage]

    public init(passages: [IndexedPassage]) {
        self.passages = passages
    }
}

/// Mentions read from the index, whether the index held every transcript's passages then, and the
/// index's generation when read.
public struct IndexedMentionRead: Sendable, Equatable {
    public var mentions: [IndexedMention]
    public var complete: Bool
    /// Moves on with every committed change to the index (`TranscriptStore.indexGeneration`); nil when the
    /// index does not say. Reads of one retrieval with different generations saw the index change.
    public var generation: UInt64?

    public init(mentions: [IndexedMention], complete: Bool, generation: UInt64? = nil) {
        self.mentions = mentions
        self.complete = complete
        self.generation = generation
    }
}

/// Passages read from the index, whether the index held every transcript's passages then, and the
/// index's generation when read.
public struct IndexedPassageRead: Sendable, Equatable {
    public var passages: [IndexedPassage]
    public var complete: Bool
    /// As `IndexedMentionRead.generation`.
    public var generation: UInt64?

    public init(passages: [IndexedPassage], complete: Bool, generation: UInt64? = nil) {
        self.passages = passages
        self.complete = complete
        self.generation = generation
    }
}

/// Reads Keeper's passage index. Keeper adapts `TranscriptStore` (`passages(matchingAny:days:offset:limit:)`,
/// `mentions(of:days:limit:)`, `passages(ofRecording:ordinals:)`, `versions(of:)` and `timeZone`).
public protocol PassageIndexReading: Sendable {
    /// The zone the index names days in.
    func timeZone() async -> TimeZone
    /// Passages holding any of `terms`, best first (bm25), on days in `days` when given: `limit` of them
    /// after the first `offset`, in an order that stays the same from page to page while the index does.
    func passages(matchingAny terms: [String], days: ClosedRange<String>?, offset: Int, limit: Int) async throws
        -> IndexedPassageRead
    /// At most `limit` mentions of `name` (words as `QueryTerms.words` folds them, separated by spaces),
    /// with either passage on a day in `days` when given.
    func mentions(of name: String, days: ClosedRange<String>?, limit: Int) async throws -> IndexedMentionRead
    /// A recording's passages with ordinals in `ordinals`, in order.
    func passages(ofRecording id: String, ordinals: ClosedRange<Int>) async throws -> IndexedPassageRead
    /// The version of each saved transcript among `recordingIDs` now (`TranscriptStore.versions(of:)`).
    /// A recording with no readable transcript is left out.
    func versions(of recordingIDs: Set<String>) async -> [String: String]
}

/// Which days a question looks at, by passage day.
public enum DateScope: Sendable, Equatable, Hashable {
    case today
    case last7Days
    case last30Days
    /// From one `yyyy-MM-dd` day through another, inclusive, in either order.
    case custom(from: String, through: String)
    case allDays

    public enum Invalid: Error, Sendable, Equatable {
        case day(String)
    }

    /// The inclusive range of day names, in `timeZone`, or nil for every day. "Last 7 days" is today and
    /// the six days before it. Days are stepped from noon, so a clock change that skips midnight does not
    /// drop or repeat one.
    public func days(now: Date, timeZone: TimeZone) throws(Invalid) -> ClosedRange<String>? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        func dayBack(_ count: Int) -> String {
            var parts = calendar.dateComponents([.year, .month, .day], from: now)
            parts.hour = 12
            let noon = calendar.date(from: parts) ?? now
            return formatter.string(from: calendar.date(byAdding: .day, value: -count, to: noon) ?? noon)
        }
        switch self {
        case .today: return dayBack(0)...dayBack(0)
        case .last7Days: return dayBack(6)...dayBack(0)
        case .last30Days: return dayBack(29)...dayBack(0)
        case .allDays: return nil
        case .custom(let from, let through):
            for day in [from, through] where !PrivateMarkSet.isDay(day) { throw .day(day) }
            return min(from, through)...max(from, through)
        }
    }
}

/// Search words from questions: pure, with no model call.
public enum QueryTerms {
    /// At most this many terms are searched.
    public static let maximumTerms = 32
    /// A follow-up adds the words of at most this many earlier questions, the latest ones.
    public static let earlierQuestions = 2

    /// The language whose stop words are dropped from a question.
    public enum Language: Sendable, Equatable {
        case english
        case spanish
    }

    /// A question's search words, its own first, then the earlier questions' it carries on.
    public struct Plan: Sendable, Equatable {
        /// The current question's words.
        public var current: [String]
        /// Words of the last `earlierQuestions` questions not already in `current`, latest question first.
        public var earlier: [String]
        /// Every word searched for, `current` first.
        public var all: [String] { current + earlier }
    }

    /// Runs of letters and digits, lowercased and without diacritics, as the index's tokenizer
    /// (`unicode61 remove_diacritics 2`) splits and folds them.
    public static func words(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased()
            .split(whereSeparator: { !($0.isLetter || $0.isNumber) }).map(String.init)
    }

    /// The question's language, by its function words: Spanish when more of its words are Spanish-only
    /// stop words (with "¿" and "¡" counting for Spanish) than English-only ones, else English. Pure,
    /// with no system language detection, so it answers the same on every platform.
    public static func language(of text: String) -> Language {
        var english = 0
        var spanish = text.reduce(0) { $0 + ($1 == "¿" || $1 == "¡" ? 1 : 0) }
        for word in words(text) {
            let isEnglish = englishStopWords.contains(word)
            let isSpanish = spanishStopWords.contains(word)
            if isEnglish && !isSpanish { english += 1 }
            if isSpanish && !isEnglish { spanish += 1 }
        }
        return spanish > english ? .spanish : .english
    }

    /// The stop words of one language.
    public static func stopWords(for language: Language) -> Set<String> {
        language == .spanish ? spanishStopWords : englishStopWords
    }

    /// The words worth searching for in a question: not a stop word of the question's language
    /// (compared without accents), and two or more characters unless a number. Only that language's
    /// list is used, so "son" and "era" stay in an English question and "will" in any.
    public static func searchWords(_ text: String) -> [String] {
        let stop = stopWords(for: language(of: text))
        return words(text).filter { word in
            !stop.contains(word) && (word.count > 1 || word.allSatisfy(\.isNumber))
        }
    }

    /// The search words for a question in a conversation: its own, then those of the last
    /// `earlierQuestions` earlier questions, latest first, without repeats, at most `maximumTerms` in all.
    /// Earlier questions carry what a follow-up leaves out ("And the deposit?" after a question about the
    /// lease). Retrieval ranks on `current` first and fills from `all`, so earlier topics never crowd out
    /// the question asked.
    public static func plan(question: String, previous: [String] = [], commitmentsOnly: Bool = false) -> Plan {
        var seen: Set<String> = []
        var current: [String] = []
        for word in searchWords(question) where current.count < maximumTerms && seen.insert(word).inserted {
            current.append(word)
        }
        // The index splits I'll and we'll at the apostrophe. Keep this stop word only for undertakings.
        if commitmentsOnly, words(question).contains("ll"), current.count < maximumTerms, seen.insert("ll").inserted {
            current.append("ll")
        }
        var earlier: [String] = []
        for text in previous.suffix(earlierQuestions).reversed() {
            for word in searchWords(text) where current.count + earlier.count < maximumTerms && seen.insert(word).inserted {
                earlier.append(word)
            }
        }
        return Plan(current: current, earlier: earlier)
    }

    /// Every word `plan` searches for, the question's own first.
    public static func terms(question: String, previous: [String] = []) -> [String] {
        plan(question: question, previous: previous).all
    }

    /// English function and question words, folded as `words` folds them. "will", "won" and "us" are
    /// not among them: they are also content words (a will, a won game, the US).
    public static let englishStopWords: Set<String> = Set("""
        a about above after again against all also am an and any are aren as at be because been before being \
        below between both but by can cannot could couldn did didn do does doesn doing don down during each \
        else ever every few for from further get got had hadn has hasn have haven having he her here hers \
        herself him himself his how i if in into is isn it its itself just let me more most much my myself \
        no nor not now of off on once only or other ought our ours ourselves out over own please really same \
        she should shouldn so some such than that the their theirs them themselves then there these they \
        this those through to too under until up very was wasn we were weren what whats when where \
        which while who whom whose why with would wouldn yes yet you your yours yourself \
        yourselves anything something everything nothing say said says tell told know think thing things ll re ve
        """.split(whereSeparator: { $0.isWhitespace }).map(String.init))

    /// Spanish function and question words, folded as `words` folds them.
    public static let spanishStopWords: Set<String> = Set("""
        de la que el en y a los se del las un por con no una su para es al lo como mas o pero sus le ha me \
        si sin sobre este ya entre cuando todo esta ser son dos tambien fue habia era muy anos hasta desde \
        mi porque cual cuales quien quienes cuanto cuanta cuantos cuantas donde \
        sido parte tiene ella ellos ellas nos ni otro otra otros otras eso esto esos esas ese esa estos \
        estas algo nada hay fui fuiste fueron soy eres somos estoy estamos estan he has hemos han \
        yo tu usted ustedes te ti mis tus nuestro nuestra vosotros les unos unas dijo dije decir sabes \
        algun alguna algunos algunas cada mismo misma tan tanto dice
        """.split(whereSeparator: { $0.isWhitespace }).map(String.init))
}

/// A question to retrieve passages for.
public struct RetrievalRequest: Sendable, Equatable {
    public var question: String
    /// Earlier questions in the same chat, oldest first.
    public var previousQuestions: [String]
    public var scope: DateScope
    /// A name: only passages near a mention of it (`PassageRetriever.personRadius`). Keeper has no
    /// speaker labels, so this means "named in the text".
    public var person: String?
    /// At most this many matching passages are kept, each with its neighbours.
    public var limit: Int
    /// How many passages before and after each match are added for context.
    public var contextRadius: Int
    var commitmentsOnly = false

    public init(question: String, previousQuestions: [String] = [], scope: DateScope = .allDays, person: String? = nil,
                limit: Int = 12, contextRadius: Int = 1) {
        self.question = question
        self.previousQuestions = previousQuestions
        self.scope = scope
        self.person = person
        self.limit = limit
        self.contextRadius = contextRadius
    }
}

/// A passage returned for a question: a match or a neighbour of one.
public struct RetrievedPassage: Sendable, Equatable, Hashable {
    public var recordingID: String
    public var ordinal: Int
    /// Audio offsets in seconds, for `Destination.passage(recordingID:offset:)`.
    public var startOffset: TimeInterval
    public var endOffset: TimeInterval
    public var day: String
    public var date: Date
    public var text: String
    /// For a later "source changed" check against the passage as it is then.
    public var passageHash: String
    /// The recording's source revision when its transcript was saved with one.
    public var recordingRevision: String?
    /// The version of the transcript JSON the passage comes from, for the same check.
    public var recordingVersion: String
    /// The transcript's covered span the index stored with the passage, when known. Ask's request
    /// assembly (phase 3b) judges the passage again with exactly the provenance retrieval judged.
    public var recordingSpan: DateInterval?
    /// True for a passage that matched the question, false for one added as context.
    public var isMatch: Bool

    init(_ passage: IndexedPassage, isMatch: Bool) {
        recordingID = passage.recordingID
        ordinal = passage.ordinal
        startOffset = passage.startOffset
        endOffset = passage.endOffset
        day = passage.day
        date = passage.date
        text = passage.text
        passageHash = passage.hash
        recordingRevision = passage.sourceRevision
        recordingVersion = passage.version
        recordingSpan = passage.span
        self.isMatch = isMatch
    }
}

/// Consecutive passages of one recording: one or more matches with their neighbours, overlapping
/// windows merged.
public struct RetrievedExcerpt: Sendable, Equatable, Hashable {
    public var recordingID: String
    public var passages: [RetrievedPassage]
}

public struct RetrievalResult: Sendable, Equatable {
    /// Best match first.
    public var excerpts: [RetrievedExcerpt]
    /// The words searched for.
    public var terms: [String]
    /// The days searched, or nil for every day.
    public var days: ClosedRange<String>?
    /// Matches were found and every one was left out as Private (a Private recording or day, or a source
    /// Keeper cannot judge), every match was looked at and the index did not change meanwhile. Ask then
    /// answers that nothing outside Private recordings matched. Nothing else about them is returned.
    public var allMatchesPrivate: Bool
    /// At least one match was left out as Private. Which ones is never returned.
    public var privateMatchesLeftOut: Bool
    /// At least one match was left out because its transcript changed while it was read (a save in
    /// between) or the index held an older version of it. The result is then not complete either, and
    /// neither `allMatchesPrivate` nor `nothingMatched` is claimed; asking again may find it.
    public var changedMatchesLeftOut: Bool
    /// False when the passage index did not yet hold every transcript (an upgrade waiting for room to
    /// rebuild), held passages of an older version of a transcript or changed while read (left out:
    /// `changedMatchesLeftOut`), changed between two reads of one retrieval (paging may then skip a
    /// match), had a passage it could not read back, or had more matches than retrieval reads
    /// (`PassageRetriever.maximumScanned`, `mentionLimit`, or `limit` reached and a kept match then
    /// left out as Private), so a missing answer may only mean "not found yet".
    public var indexComplete: Bool
    /// Why the Private marks cannot judge recordings now (`PrivacyMarks.unavailable`), when matches were
    /// left out as Private meanwhile.
    public var marksUnavailable: String?

    /// Every passage, in excerpt order.
    public var passages: [RetrievedPassage] { excerpts.flatMap(\.passages) }
    /// Whether nothing matched at all, Private or not: false when any match was left out, as Private or
    /// because it changed meanwhile.
    public var nothingMatched: Bool { excerpts.isEmpty && !privateMatchesLeftOut && !changedMatchesLeftOut }

    static func empty(terms: [String], days: ClosedRange<String>?, complete: Bool) -> RetrievalResult {
        RetrievalResult(excerpts: [], terms: terms, days: days, allMatchesPrivate: false, privateMatchesLeftOut: false,
                        changedMatchesLeftOut: false, indexComplete: complete, marksUnavailable: nil)
    }
}

/// Finds passages for a question: question words ORed and ranked with bm25, filtered by date and person
/// scope and by the shared source check, each match with its neighbours.
///
/// Matches are read a page at a time, best first, and every filter (person, Private, a stale version)
/// runs on each page before the next is read, until `limit` matches are kept or no match is left, so
/// matches that are filtered out never use up the search (review round 1, F3).
public struct PassageRetriever: Sendable {
    public var index: any PassageIndexReading
    public var marks: any PrivacyMarks
    public var now: @Sendable () -> Date

    /// Matches read in the first page. Each later page is four times larger, up to `maximumPage`.
    public static let candidateLimit = 500
    /// The largest page of matches read at once.
    public static let maximumPage = 5_000
    /// Matches read for one set of words before retrieval stops looking; the result is then not complete.
    public static let maximumScanned = 20_000
    /// Mentions of a name read for the person scope; with as many, the result is not complete.
    public static let mentionLimit = 5_000
    /// A passage is near a mention when it is in the same recording and at most this many passages away
    /// (the mention itself is distance 0). Keeper's passages are transcript segments, a sentence or two
    /// each, so this is about the half-minute around the name.
    public static let personRadius = 3

    public init(index: any PassageIndexReading, marks: any PrivacyMarks, now: @escaping @Sendable () -> Date = { Date() }) {
        self.index = index
        self.marks = marks
        self.now = now
    }

    /// A passage and where it was read, for de-duplicating.
    struct Key: Hashable {
        let recordingID: String
        let ordinal: Int
        init(_ passage: IndexedPassage) {
            recordingID = passage.recordingID
            ordinal = passage.ordinal
        }
    }

    /// A match, with the mention of the person that keeps it (none without a person scope).
    struct Hit: Sendable {
        var passage: IndexedPassage
        var mention: [IndexedPassage]
    }

    /// What the index stored about a recording's transcript, as read during one retrieval.
    struct Provenance: Equatable {
        let version: String
        let revision: String?
        let span: DateInterval?
        init(_ passage: IndexedPassage) {
            version = passage.version
            revision = passage.sourceRevision
            span = passage.span
        }
    }

    public func retrieve(_ request: RetrievalRequest) async throws -> RetrievalResult {
        let playback = request.commitmentsOnly ? PlaybackTimes.saved : PlaybackTimes()
        let plan = QueryTerms.plan(question: request.question, previous: request.previousQuestions,
                                   commitmentsOnly: request.commitmentsOnly)
        let terms = plan.all
        let zone = await index.timeZone()
        let days = try request.scope.days(now: now(), timeZone: zone)
        let person = request.person.map { QueryTerms.words($0).joined(separator: " ") }.flatMap { $0.isEmpty ? nil : $0 }
        let limit = request.limit
        guard limit > 0, !terms.isEmpty || person != nil else { return .empty(terms: terms, days: days, complete: true) }

        var complete = true
        // Every match was looked at: no cap stopped the search, `limit` was not reached, every read was
        // complete and the index did not change between reads.
        var exhaustive = true
        // A match was left out as Private, or for something else (a stale version, a changed passage).
        var leftOut = false
        var droppedOtherwise = false
        var hits: [Hit] = []
        var considered: Set<Key> = []
        var provenance: [String: Provenance] = [:]
        var conflicting: Set<String> = []
        var currentVersions: [String: String] = [:]
        var versionChecked: Set<String> = []
        // The index's generation at each read. Reads that disagree saw it change: paging by offset may
        // then have skipped a match, so the result is neither complete nor exhaustive (review round 2, G3).
        var generations: Set<UInt64?> = []
        // A read that is not complete (the index not yet current, a row left out as damaged, a capped
        // mention search) may have missed a match, so no claim about every match holds (review round 3, H1).
        func noteRead(_ isComplete: Bool, at generation: UInt64?) {
            if !isComplete {
                complete = false
                exhaustive = false
            }
            generations.insert(generation)
            if generations.count > 1 {
                complete = false
                exhaustive = false
            }
        }

        // Each recording's sources as the index stored them with the passages read. Two reads of one
        // recording that disagree make it untrusted, so it is Private.
        func note(_ passages: [IndexedPassage]) {
            for passage in passages {
                let read = Provenance(passage)
                if let earlier = provenance[passage.recordingID], earlier != read {
                    conflicting.insert(passage.recordingID)
                } else {
                    provenance[passage.recordingID] = read
                }
            }
        }
        func snapshots(_ ids: Set<String>) -> [String: TranscriptSource] {
            var result: [String: TranscriptSource] = [:]
            for id in ids {
                guard let read = provenance[id],
                      let source = TranscriptSource.checked(recordingID: id, audio: nil, revision: read.revision, span: read.span,
                                                            version: read.version, untrusted: conflicting.contains(id))
                else { continue }
                result[id] = source
            }
            return result
        }

        // Keeps allowed matches from `found` until `limit`, each through the shared source check with its
        // stored sources, and only while its version is still the saved transcript's.
        func take(_ found: [Hit]) async {
            let fresh = found.filter { considered.insert(Key($0.passage)).inserted }
            guard !fresh.isEmpty else { return }
            for hit in fresh { note([hit.passage] + hit.mention) }
            let items = fresh.map { SourcedItem(sources: [$0.passage.recordingID], value: $0) }
            let checked = await SourceCheck.filter(items, marks: marks, snapshots: snapshots(Set(fresh.map(\.passage.recordingID))))
            leftOut = leftOut || checked.leftOut > 0
            var queue = checked.allowed.map(\.value)[...]
            while !queue.isEmpty {
                guard hits.count < limit else {
                    exhaustive = false
                    return
                }
                let batch = queue.prefix(limit - hits.count)
                queue = queue.dropFirst(batch.count)
                let unknown = Set(batch.map(\.passage.recordingID)).subtracting(versionChecked)
                if !unknown.isEmpty {
                    let saved = await index.versions(of: unknown)
                    currentVersions.merge(saved) { _, latest in latest }
                    versionChecked.formUnion(unknown)
                }
                for hit in batch {
                    // Passages of another version than the saved transcript's are stale: never returned.
                    guard ([hit.passage] + hit.mention).allSatisfy({ currentVersions[$0.recordingID] == $0.version }) else {
                        complete = false
                        droppedOtherwise = true
                        continue
                    }
                    hits.append(hit)
                }
            }
        }

        // The person's mentions, read whole, so the person scope is applied to every page of matches. With
        // question words, on every day: a mention just before the date scope still qualifies an in-scope
        // match beside it in the same recording (one running past midnight). Without, the mentions are
        // the matches, so only those in the scope are read (review round 2, F-c). Only matches in the
        // scope are returned.
        var mentions: [IndexedMention] = []
        if let person {
            let read = try await index.mentions(of: person, days: terms.isEmpty ? days : nil, limit: Self.mentionLimit)
            noteRead(read.complete, at: read.generation)
            mentions = read.mentions.filter { !$0.passages.isEmpty }
            if read.mentions.count >= Self.mentionLimit {
                complete = false
                exhaustive = false
            }
        }
        let mentionsByRecording = Dictionary(grouping: mentions, by: { $0.passages[0].recordingID })
        func nearestMention(to passage: IndexedPassage) -> IndexedMention? {
            func distance(_ mention: IndexedMention) -> Int {
                mention.passages.map { abs($0.ordinal - passage.ordinal) }.min() ?? Int.max
            }
            return mentionsByRecording[passage.recordingID]?
                .filter { distance($0) <= Self.personRadius }
                .min { distance($0) < distance($1) }
        }

        if person != nil && mentions.isEmpty {
            // Nobody by that name: no match can be near a mention.
        } else if terms.isEmpty {
            // No question words: the mentions themselves, best first, those in the date scope.
            await take(mentions.flatMap { mention in
                mention.passages.filter { days?.contains($0.day) ?? true }.map { Hit(passage: $0, mention: mention.passages) }
            })
        } else {
            // The question's own words first, then filling from the earlier questions' too.
            var passes: [[String]] = []
            if !plan.current.isEmpty { passes.append(plan.current) }
            if !plan.earlier.isEmpty { passes.append(terms) }
            for words in passes where hits.count < limit {
                var offset = 0
                var page = Self.candidateLimit
                while hits.count < limit {
                    guard offset < Self.maximumScanned else {
                        complete = false
                        exhaustive = false
                        break
                    }
                    // Never past the cap (review round 2, F-a).
                    let requested = min(page, Self.maximumScanned - offset)
                    let read = try await index.passages(matchingAny: words, days: days, offset: offset, limit: requested)
                    noteRead(read.complete, at: read.generation)
                    offset += read.passages.count
                    var found: [Hit] = []
                    for passage in read.passages {
                        if request.commitmentsOnly && (playback.contains(passage.date) || !MeetingSignal.commitment(passage.text)) { continue }
                        if person == nil {
                            found.append(Hit(passage: passage, mention: []))
                        } else if let mention = nearestMention(to: passage) {
                            found.append(Hit(passage: passage, mention: mention.passages))
                        }
                    }
                    await take(found)
                    // Fewer than asked for: no match is left.
                    guard read.passages.count == requested else { break }
                    page = min(page * 4, Self.maximumPage)
                }
            }
        }
        // Matches past the `limit`th were not looked at.
        if hits.count >= limit { exhaustive = false }
        guard !hits.isEmpty else {
            var result = RetrievalResult.empty(terms: terms, days: days, complete: complete)
            result.allMatchesPrivate = leftOut && exhaustive && !droppedOtherwise
            result.privateMatchesLeftOut = leftOut
            result.changedMatchesLeftOut = droppedOtherwise
            if leftOut { result.marksUnavailable = await marks.unavailable() }
            return result
        }

        // Each match with its neighbours, overlapping windows of one recording merged, read again now
        // together with the mentions that keep them.
        var mentionOf: [Key: [IndexedPassage]] = [:]
        for hit in hits { mentionOf[Key(hit.passage)] = hit.mention }
        var excerpts: [RetrievedExcerpt] = []
        for window in Self.windows(for: hits.map(\.passage), radius: max(0, request.contextRadius)) {
            let kept = window.matches + window.matches.flatMap { mentionOf[Key($0)] ?? [] }
            let lower = min(window.ordinals.lowerBound, kept.map(\.ordinal).min() ?? window.ordinals.lowerBound)
            let upper = max(window.ordinals.upperBound, kept.map(\.ordinal).max() ?? window.ordinals.upperBound)
            let read = try await index.passages(ofRecording: window.recordingID, ordinals: lower...upper)
            noteRead(read.complete, at: read.generation)
            note(read.passages)
            let current = Dictionary(read.passages.map { ($0.ordinal, $0) }, uniquingKeysWith: { first, _ in first })
            // A match or mention whose passage changed since it was found (a save in between), or a read
            // mixing versions, drops the window rather than return words that are no longer there.
            guard kept.allSatisfy({ current[$0.ordinal]?.hash == $0.hash && current[$0.ordinal]?.version == $0.version }),
                  Set(read.passages.map(\.version)).count <= 1 else {
                droppedOtherwise = true
                complete = false
                continue
            }
            let matchOrdinals = Set(window.matches.map(\.ordinal))
            let passages = read.passages
                .filter { window.ordinals.contains($0.ordinal) && (days?.contains($0.day) ?? true) }
                .map { RetrievedPassage($0, isMatch: matchOrdinals.contains($0.ordinal)) }
            // A window whose matches all moved out of the date scope meanwhile adds nothing.
            guard passages.contains(where: \.isMatch) else {
                droppedOtherwise = true
                complete = false
                continue
            }
            excerpts.append(RetrievedExcerpt(recordingID: window.recordingID, passages: passages))
        }

        // The same shared check again on what is returned, with the marks as they stand now and the
        // sources stored with the passages read.
        let recheck = await SourceCheck.filter(excerpts.map { SourcedItem(sources: [$0.recordingID], value: $0) }, marks: marks,
                                               snapshots: snapshots(Set(excerpts.map(\.recordingID))))
        leftOut = leftOut || recheck.leftOut > 0
        // Matches past the `limit`th were never read; with a kept one now left out, one of them might
        // have been returned instead (review round 2, G1).
        if recheck.leftOut > 0 && !exhaustive { complete = false }
        let returned = recheck.allowed.map(\.value)
        var unavailable: String?
        if leftOut { unavailable = await marks.unavailable() }
        return RetrievalResult(excerpts: returned, terms: terms, days: days,
                               allMatchesPrivate: returned.isEmpty && leftOut && exhaustive && !droppedOtherwise,
                               privateMatchesLeftOut: leftOut, changedMatchesLeftOut: droppedOtherwise, indexComplete: complete,
                               marksUnavailable: unavailable)
    }

    struct Window: Equatable {
        let recordingID: String
        var ordinals: ClosedRange<Int>
        var matches: [IndexedPassage]
    }

    /// One window per match, `radius` passages each side, merged with any window of the same recording
    /// it overlaps or touches. Windows are in the order of their best match.
    static func windows(for hits: [IndexedPassage], radius: Int) -> [Window] {
        var windows: [Window] = []
        for hit in hits {
            let lower = max(0, hit.ordinal - radius)
            let upper = hit.ordinal > Int.max - radius ? Int.max : hit.ordinal + radius
            var range = lower...upper
            var matches = [hit]
            // Merge with every window of this recording it reaches, keeping the earliest window's place.
            var merged: Int?
            var index = 0
            while index < windows.count {
                let window = windows[index]
                let touches = window.recordingID == hit.recordingID
                    && window.ordinals.lowerBound <= (range.upperBound == Int.max ? Int.max : range.upperBound + 1)
                    && range.lowerBound <= (window.ordinals.upperBound == Int.max ? Int.max : window.ordinals.upperBound + 1)
                guard touches else { index += 1; continue }
                range = min(range.lowerBound, window.ordinals.lowerBound)...max(range.upperBound, window.ordinals.upperBound)
                matches = window.matches + matches
                if let target = merged {
                    windows.remove(at: index)
                    windows[target].ordinals = range
                    windows[target].matches = matches
                } else {
                    merged = index
                    windows[index].ordinals = range
                    windows[index].matches = matches
                    index += 1
                }
            }
            if merged == nil { windows.append(Window(recordingID: hit.recordingID, ordinals: range, matches: matches)) }
        }
        return windows
    }
}
