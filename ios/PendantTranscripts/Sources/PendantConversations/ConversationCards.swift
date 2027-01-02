import Foundation
import PendantModels
import PendantTranscripts

/// One card for Today's feed (Phase 2b shows them).
public struct ConversationCard: Identifiable, Equatable, Sendable {
    public enum State: Equatable, Sendable {
        /// Notes written for exactly the passages shown.
        case ready(ConversationNotes, ConversationEngine)
        /// The charge run is writing this day's cards now.
        case generating
        /// No notes match the transcripts yet: the next charge run writes them.
        case notGenerated
        /// A recording in it is Private. The card shows its time range and duration only, labelled Private;
        /// nothing written from its passages is ever returned.
        case `private`
    }

    public let id: String
    public let day: String
    public let start: Date
    public let end: Date
    /// The passage the card plays from.
    public let firstPassage: PassageAnchor
    public let sources: [ConversationSource]
    public let state: State

    public var duration: TimeInterval { max(0, end.timeIntervalSince(start)) }

    /// The topic rows, each playing from its first passage. Empty unless the card is ready.
    public var topics: [ConversationTopic] {
        if case .ready(let notes, _) = state { return notes.topics }
        return []
    }
}

/// A day's cards, in time order.
public struct DayConversations: Equatable, Sendable {
    public enum State: Equatable, Sendable {
        /// Every card that can have notes has them (Private cards never do).
        case ready
        /// The charge run is writing this day now.
        case generating
        /// Some cards have no notes yet.
        case notGenerated
    }

    public let day: String
    public let cards: [ConversationCard]

    public var state: State {
        if cards.contains(where: { $0.state == .generating }) { return .generating }
        if cards.contains(where: { $0.state == .notGenerated }) { return .notGenerated }
        return .ready
    }
}

/// The read API Today's card feed uses (Phase 2b).
///
/// Cards always follow the transcripts as they are now: the day is read and split again on every call,
/// and cached notes are used only for a conversation whose source fingerprint matches exactly. So a card
/// never shows notes written for other passages, whatever the cache holds after a crash, a full disk, a
/// re-transcription or a deleted file. Privacy is judged on every call too: a conversation with a Private
/// recording is `.private` at once, before any charge run rewrites the cache. Reading writes nothing.
public struct ConversationCardReader: Sendable {
    let store: TranscriptStore
    let cache: ConversationCache
    let marks: any PrivacyMarks
    let rules: ConversationRules
    let activity: ConversationActivity

    public init(store: TranscriptStore, cache: ConversationCache, marks: any PrivacyMarks,
                rules: ConversationRules = .standard, activity: ConversationActivity = .shared) {
        self.store = store
        self.cache = cache
        self.marks = marks
        self.rules = rules
        self.activity = activity
    }

    /// Throws where `TranscriptStore.daySnapshot` throws. A missing or unreadable cache only means no notes.
    public func cards(for day: String) async throws -> DayConversations {
        try await cardsAndCacheState(for: day).cards
    }

    /// The day's cards, whether the cache could be read for them, and whether the Private marks could judge them
    /// (Phase 2b: Today falls back to its content from before cards when the cache could not be read, and shows
    /// time and duration only, saying the marks can't be read, when they could not judge).
    /// - `cacheOpened` is false when the cache file exists but cannot be opened or read now (a locked iPhone, a
    ///   lock held past the timeout, an I/O error): every card then has no notes, though some may be written. A
    ///   missing or damaged file opens as empty.
    /// - `privacyKnown` is false when the marks could not judge before or after the read
    ///   (`ConversationPrivacy.isUnknown`, the charge run's rule): every card then reads as Private, which is not
    ///   a decision that it is.
    /// Throws where `cards(for:)` throws.
    public func cardsAndCacheState(for day: String) async throws
        -> (cards: DayConversations, cacheOpened: Bool, privacyKnown: Bool) {
        let unknownBefore = await ConversationPrivacy.isUnknown(marks)
        let read = try await ConversationDay.read(day, store: store, marks: marks, rules: rules)
        let cached: [StoredConversation]
        var cacheOpened = true
        do { cached = try await cache.conversationsOrUnavailable(on: day) } catch {
            cached = []
            cacheOpened = false
        }
        let byID = Dictionary(cached.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let generating = activity.generatingDay == day
        let cards = read.spans.map { span -> ConversationCard in
            let state: ConversationCard.State
            if span.isPrivate {
                state = .private
            } else if let row = byID[span.id], row.sourceFingerprint == span.fingerprint, !row.isPrivate,
                      let notes = row.notes, let engine = row.engine {
                // Correct older local highlights from the live, non-private
                // span immediately. Only the charge run updates the cache.
                state = .ready(row.needsNewHighlights ? ExtractiveConversationNotes.write(span) : notes, engine)
            } else {
                state = generating ? .generating : .notGenerated
            }
            return ConversationCard(id: span.id, day: day, start: span.start, end: span.end, firstPassage: span.firstPassage,
                                    sources: span.sources, state: state)
        }
        let unknownAfter = await ConversationPrivacy.isUnknown(marks)
        return (DayConversations(day: day, cards: cards), cacheOpened, !unknownBefore && !unknownAfter)
    }
}
