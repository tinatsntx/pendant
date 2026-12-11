import Foundation
import PendantConversations
import PendantTodayListing
import PendantTranscripts
import SwiftUI

/// Reads a day's conversation cards for Today (Phase 2b). Reading writes nothing and generates nothing: the
/// charge run writes the cards.
public struct TodayCardsLoader: Sendable {
    /// One read: the cards, and whether the Private marks could judge them. While they cannot (a stale privacy
    /// index with a day marked), every card reads as Private; Today shows time and duration only, says the
    /// marks can't be read, and reads again.
    struct Read: Equatable, Sendable {
        let source: TodayCardFeed.Source
        let privacyKnown: Bool
        /// The charge runs as they stood when the read started.
        var writes = TodayCardFeed.CardWrites(finishedRuns: 0, running: false)
    }

    let load: @Sendable (String) async -> Read
    /// The charge runs now (`ConversationActivity`): no I/O.
    let writes: @Sendable () -> TodayCardFeed.CardWrites

    init(_ load: @escaping @Sendable (String) async -> Read,
         writes: @escaping @Sendable () -> TodayCardFeed.CardWrites = { TodayCardFeed.CardWrites(finishedRuns: 0, running: false) }) {
        self.load = load
        self.writes = writes
    }

    /// Cards through the read API, which splits the day again and judges privacy on every read, and reports
    /// whether the marks could judge it (`ConversationCardReader.cardsAndCacheState`). `reader` is called for
    /// each read, so a host can open the cache afresh and bring its privacy index up to date first.
    /// `privacyKnown`, when given, is a check of the host's own, asked once `reader` has returned and again after
    /// the read; the read counts as judged only if the reader and both checks say so. `activity` is the charge
    /// runs' (the one the host's generator reports to), so Today reads again once a run has rewritten cards.
    public init(reader: @escaping @Sendable () async -> ConversationCardReader,
                privacyKnown: @escaping @Sendable () async -> Bool = { true },
                activity: ConversationActivity = .shared) {
        let writes: @Sendable () -> TodayCardFeed.CardWrites = {
            TodayCardFeed.CardWrites(finishedRuns: activity.finishedRuns, running: activity.isRunning)
        }
        self.init({ day in
            let started = writes()
            let cards = await reader()
            // A read cancelled during the host's refresh (Today left the foreground) does no more I/O: the result
            // is never shown (review round 2, S1).
            guard !Task.isCancelled else { return Read(source: .loading, privacyKnown: false, writes: started) }
            let before = await privacyKnown()
            let read = await Self.read(cards, day: day)
            let after = await privacyKnown()
            return Read(source: read.source, privacyKnown: read.privacyKnown && before && after, writes: started)
        }, writes: writes)
    }

    /// For a host that cannot read cards now (its Private marks are not set up): Today shows its content
    /// from before cards.
    public static let unavailable = TodayCardsLoader({ _ in Read(source: .unavailable, privacyKnown: true) })

    /// `.unavailable` when the day cannot be read now, or when the cache file exists but cannot be opened or read
    /// (a locked iPhone). A day with no cache yet reads as cards without notes.
    static func source(_ reader: ConversationCardReader, day: String) async -> TodayCardFeed.Source {
        await read(reader, day: day).source
    }

    /// The source, and whether the marks could judge it (a day that cannot be read is judged: it shows nothing).
    static func read(_ reader: ConversationCardReader, day: String) async -> Read {
        do {
            let read = try await reader.cardsAndCacheState(for: day)
            guard read.cacheOpened else { return Read(source: .unavailable, privacyKnown: read.privacyKnown) }
            return Read(source: .cards(read.cards.cards.map { TodayCard($0) }), privacyKnown: read.privacyKnown)
        } catch {
            return Read(source: .unavailable, privacyKnown: true)
        }
    }
}

/// One refresh shared by Today's day pages (`TodaySharedRun`), for a host whose app code reaches the pure Today
/// logic only through this module.
public typealias TodayCardsRefresh = TodaySharedRun

/// What a host gives Today for its cards: how to read them, and the Private marks' state now. `privacyRevision`
/// must change as soon as a mark is asked for, before it is saved: cards read before then show their time
/// and duration only until they are read again. `privacyReadable` is false while the marks cannot be read.
public struct TodayCards {
    public let loader: TodayCardsLoader
    public let privacyRevision: Int
    public let privacyReadable: Bool

    public init(loader: TodayCardsLoader, privacyRevision: Int, privacyReadable: Bool) {
        self.loader = loader
        self.privacyRevision = privacyRevision
        self.privacyReadable = privacyReadable
    }
}

extension TodayCard {
    /// The card in plain values. Only a ready card carries text; a Private card carries its time only.
    init(_ card: ConversationCard) {
        let notes: TodayCard.Notes
        switch card.state {
        case .ready(let written, let engine):
            notes = .written(title: written.title, summary: written.summary,
                             topics: written.topics.map { TodayCardTopic(title: $0.title, passage: TodayPassageLink($0.anchor)) },
                             byModel: engine == .onDeviceModel)
        case .generating: notes = .writing
        case .notGenerated: notes = .notWritten
        case .private: notes = .private
        }
        self.init(id: card.id, start: card.start, end: card.end, firstPassage: TodayPassageLink(card.firstPassage), notes: notes)
    }
}

extension TodayPassageLink {
    init(_ anchor: PassageAnchor) {
        self.init(recordingID: anchor.recordingID, offset: anchor.offset)
    }
}

/// The day's cards section (`TodayCardFeed.page` decides what it holds).
struct ConversationCardsSection: View {
    let page: TodayCardFeed.Page
    let onSelectPassage: (String, TimeInterval) -> Void

    var body: some View {
        if !page.rows.isEmpty || page.notice != nil {
            Section("Conversations") {
                if let notice = page.notice {
                    Text(notice).font(.footnote).foregroundStyle(.secondary)
                }
                ForEach(page.rows) { row in
                    ConversationCardRow(row: row, onSelectPassage: onSelectPassage)
                }
            }
        }
    }
}

/// One card: time range and duration, then its title, summary and topic rows when it shows notes. VoiceOver
/// reads the card as one element (time, title, duration); each topic row is its own button.
struct ConversationCardRow: View {
    let row: TodayCardFeed.Row
    let onSelectPassage: (String, TimeInterval) -> Void

    private var timeRange: String {
        "\(row.start.formatted(date: .omitted, time: .shortened)) to \(row.end.formatted(date: .omitted, time: .shortened))"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            card
            // By position: a topic the notes name twice is two rows, never two views with one ID.
            ForEach(Array(row.topics.enumerated()), id: \.offset) { _, topic in
                Button { onSelectPassage(topic.passage.recordingID, topic.passage.offset) } label: {
                    Label { Text(verbatim: topic.title) } icon: { Image(systemName: "play.circle") }
                        .font(.subheadline)
                }
                .buttonStyle(.borderless)
                .accessibilityHint("Plays from where this topic first comes up")
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder private var card: some View {
        let content = VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(row.start, style: .time) + Text(verbatim: " – ") + Text(row.end, style: .time)
                Spacer(minLength: 8)
                Text(verbatim: row.duration)
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            if row.isPrivate {
                Label("Private", systemImage: "lock").font(.headline)
            }
            if let title = row.title {
                Text(verbatim: title).font(.headline)
            }
            if let summary = row.summary {
                Text(verbatim: summary).font(.body)
            }
            Text(verbatim: row.status).font(.caption).foregroundStyle(.secondary)
        }
        Group {
            if let link = row.playsFrom {
                Button { onSelectPassage(link.recordingID, link.offset) } label: { content }
                    .buttonStyle(.plain)
                    .accessibilityHint("Plays the conversation from its start")
            } else {
                content
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(TodayCardFeed.accessibilityLabel(row, timeRange: timeRange))
        .accessibilityValue(TodayCardFeed.accessibilityValue(row))
    }
}
