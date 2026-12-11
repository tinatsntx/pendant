import Foundation

/// Where a tap plays from: a recording and an offset in its audio, as Today's passages and Search open them.
public struct TodayPassageLink: Hashable, Sendable {
    public let recordingID: String
    public let offset: TimeInterval

    public init(recordingID: String, offset: TimeInterval) {
        self.recordingID = recordingID
        self.offset = offset
    }
}

/// A topic row: a few words, playing from the passage where the topic first comes up.
public struct TodayCardTopic: Hashable, Sendable {
    public let title: String
    public let passage: TodayPassageLink

    public init(title: String, passage: TodayPassageLink) {
        self.title = title
        self.passage = passage
    }
}

/// One conversation card as the cards' read API gives it (Phase 2a's `ConversationCardReader`), in plain
/// values, so what Today shows for it is decided here and tested on Linux.
public struct TodayCard: Identifiable, Equatable, Sendable {
    public enum Notes: Equatable, Sendable {
        /// Notes written for exactly the passages the card covers now. `byModel` is false for notes picked
        /// from the transcript when no on-device model was available.
        case written(title: String, summary: String, topics: [TodayCardTopic], byModel: Bool)
        /// The charge run is writing this day's cards now.
        case writing
        /// No notes match the transcripts yet: a later charge run writes them.
        case notWritten
        /// A recording in it is Private: time and duration only.
        case `private`
    }

    public let id: String
    public let start: Date
    public let end: Date
    public let firstPassage: TodayPassageLink
    public let notes: Notes

    public init(id: String, start: Date, end: Date, firstPassage: TodayPassageLink, notes: Notes) {
        self.id = id
        self.start = start
        self.end = end
        self.firstPassage = firstPassage
        self.notes = notes
    }

    public var duration: TimeInterval { max(0, end.timeIntervalSince(start)) }
}

/// What Today's day page shows for its conversation cards (Phase 2b, docs/keeper-ai-design.md §5.4). The day's
/// daily note, its passages, its Private switch and its AI notes stay on the page whatever the cards say: the
/// cards come first, and the passages are folded away only once the cards cover the whole day.
///
/// Privacy fails closed. A card is shown with notes only when its notes were read under the Private marks as
/// they stand now: while a mark change is still on its way (`Privacy.changing`) or the marks cannot be read
/// (`Privacy.unknown`), every card shows its time and duration only.
public enum TodayCardFeed {
    /// The cards for a day, as read.
    public enum Source: Equatable, Sendable {
        /// Not read yet.
        case loading
        /// The cards cannot be read now (the cache is locked, the day cannot be read, or Keeper's Private marks
        /// are not set up): Today shows its content from before cards, and no card text.
        case unavailable
        /// The day's cards in time order.
        case cards([TodayCard])
    }

    /// Whether the cards were read under the Private marks as they stand now.
    public enum Privacy: Equatable, Sendable {
        case current
        /// A mark was changed after the cards were read: they are read again.
        case changing
        /// The marks cannot be read now.
        case unknown
    }

    /// How the day's passages are offered.
    public enum Passages: Equatable, Sendable {
        /// Listed as before cards.
        case listed
        /// Behind a disclosure row: every card has notes or is Private. Never removed.
        case folded
    }

    /// One card as shown.
    public struct Row: Identifiable, Equatable, Sendable {
        public let id: String
        public let start: Date
        public let end: Date
        public let duration: String
        /// Nil unless the card shows notes.
        public let title: String?
        public let summary: String?
        public let topics: [TodayCardTopic]
        /// A plain line under the card: who wrote the notes, or why there are none.
        public let status: String
        public let isPrivate: Bool
        /// Where tapping the card plays from; nil for a card that shows time and duration only.
        public let playsFrom: TodayPassageLink?
    }

    /// A day page's cards section.
    public struct Page: Equatable, Sendable {
        public let rows: [Row]
        /// A line above the cards, or nil.
        public let notice: String?
        public let passages: Passages
    }

    public static let modelStatus = "Written on this iPhone by Apple’s on-device model."
    /// Where the notes came from, and nothing more: a phone with the model gets these too when the model's answer
    /// could not be used (review round 1 of PR #56).
    public static let extractiveStatus = "Picked from the transcript."
    public static let writingStatus = "Notes are being written."
    public static let notWrittenStatus = "Notes are written while this iPhone charges."
    public static let privateStatus = "Private: time and duration only."
    public static let changingStatus = "Checking Private marks."
    public static let unknownStatus = "Private marks can’t be read right now: time and duration only."
    public static let unavailableNotice = "Conversation cards aren’t available right now. The day’s passages are below."
    public static let notReadyNotice = "Some conversations don’t have notes yet. The day’s passages are below."

    /// How far the cards on screen can be trusted. `readable`: the host could read its Private marks. `judged`:
    /// the marks could judge the read that is shown (`TodayCardsLoader`). `readUnder`: the host's privacy
    /// revision when that read started, nil before the first read; `current`: the revision now. Anything but a
    /// readable, judged read under the current revision shows time and duration only.
    public static func privacy(readable: Bool, judged: Bool, readUnder: Int?, current: Int) -> Privacy {
        guard readable, judged, readUnder != nil else { return .unknown }
        return readUnder == current ? .current : .changing
    }

    /// The charge runs as Today last saw them: how many had ended, and whether one was running.
    public struct CardWrites: Equatable, Sendable {
        public let finishedRuns: Int
        public let running: Bool

        public init(finishedRuns: Int, running: Bool) {
            self.finishedRuns = finishedRuns
            self.running = running
        }
    }

    /// Whether a charge run may have written cards since `since` (the runs when the cards shown were read): one is
    /// running, or one ended since. Reading the runs costs nothing, so Today checks this every 30 seconds.
    public static func cardsMayHaveChanged(since: CardWrites?, now: CardWrites) -> Bool {
        guard let since else { return true }
        return now.running || now.finishedRuns != since.finishedRuns
    }

    /// Whether Today should read the cards again now (checked every 30 seconds, in the foreground): after a read,
    /// while some cards have no notes yet, the marks could not judge them, or a charge run may have rewritten them
    /// (an extractive card replaced by the model's notes, review round 1 of PR #56).
    public static func readsAgain(_ page: Page, privacy: Privacy, hasRead: Bool, cardsWritten: Bool) -> Bool {
        hasRead && (page.notice != nil || privacy == .unknown || cardsWritten)
    }

    public static func page(_ source: Source, privacy: Privacy) -> Page {
        switch source {
        case .loading:
            return Page(rows: [], notice: nil, passages: .listed)
        case .unavailable:
            return Page(rows: [], notice: unavailableNotice, passages: .listed)
        case .cards(let cards):
            let rows = cards.map { row(for: $0, privacy: privacy) }
            let covered = privacy == .current && !cards.isEmpty && cards.allSatisfy {
                switch $0.notes {
                case .written, .private: true
                case .writing, .notWritten: false
                }
            }
            let notice = covered || cards.isEmpty || privacy != .current ? nil : notReadyNotice
            return Page(rows: rows, notice: notice, passages: covered ? .folded : .listed)
        }
    }

    static func row(for card: TodayCard, privacy: Privacy) -> Row {
        let duration = durationText(card.duration)
        func timeOnly(_ status: String, private isPrivate: Bool) -> Row {
            Row(id: card.id, start: card.start, end: card.end, duration: duration, title: nil, summary: nil, topics: [],
                status: status, isPrivate: isPrivate, playsFrom: nil)
        }
        switch (privacy, card.notes) {
        // While the marks are changing or cannot judge, no card is labelled Private either: marks that cannot judge
        // read every recording as Private (review of PR #56), so the label would be wrong for most of them.
        case (.changing, _): return timeOnly(changingStatus, private: false)
        case (.unknown, _): return timeOnly(unknownStatus, private: false)
        case (_, .private): return timeOnly(privateStatus, private: true)
        case (.current, .written(let title, let summary, let topics, let byModel)):
            return Row(id: card.id, start: card.start, end: card.end, duration: duration, title: title, summary: summary,
                       topics: topics, status: byModel ? modelStatus : extractiveStatus, isPrivate: false,
                       playsFrom: card.firstPassage)
        case (.current, .writing), (.current, .notWritten):
            let status = card.notes == .writing ? writingStatus : notWrittenStatus
            return Row(id: card.id, start: card.start, end: card.end, duration: duration, title: nil, summary: nil, topics: [],
                       status: status, isPrivate: false, playsFrom: card.firstPassage)
        }
    }

    /// A conversation's length in whole minutes: "Under a minute", "1 minute", "28 minutes", "1 hour",
    /// "2 hours 5 minutes".
    public static func durationText(_ seconds: TimeInterval) -> String {
        let minutes = seconds.isFinite ? Int((max(0, seconds) / 60).rounded()) : 0
        guard minutes > 0 else { return "Under a minute" }
        let hours = minutes / 60, rest = minutes % 60
        func unit(_ count: Int, _ name: String) -> String { "\(count) \(name)\(count == 1 ? "" : "s")" }
        if hours == 0 { return unit(rest, "minute") }
        return rest == 0 ? unit(hours, "hour") : "\(unit(hours, "hour")) \(unit(rest, "minute"))"
    }

    /// What VoiceOver reads for a card: its time, its title (or that it is Private, or has no notes yet) and
    /// its duration. `timeRange` is the card's start and end as the screen formats them.
    public static func accessibilityLabel(_ row: Row, timeRange: String) -> String {
        let what: String
        if row.isPrivate { what = "Private conversation" }
        else if let title = row.title { what = title }
        else { what = "Conversation without notes" }
        return "\(timeRange), \(what), \(row.duration)"
    }

    /// What VoiceOver reads after the label: a card's summary, then its status line. Empty for a Private card,
    /// whose label says all it shows. A card shown with time and duration only has no summary, so it reads its
    /// status alone and no card text.
    public static func accessibilityValue(_ row: Row) -> String {
        guard !row.isPrivate else { return "" }
        return [row.summary, row.status].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
    }
}
