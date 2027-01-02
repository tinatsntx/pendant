import PendantTodayListing
import PendantTranscripts
import SwiftUI

/// Daily notes by day. A host can add its own content: `extraDays` names further days to list for a
/// search phrase (all of them for an empty phrase), such as days with notes the host keeps, and
/// `dayAccessory` adds sections to the top of a day. Changing `extrasRevision` reloads the list. The
/// `listedDayAccessory` form passes the day as it was read (`TranscriptDay`), with the absolute
/// interval its passages were grouped by. A day listed only through `extraDays` shows just the host's
/// `notesOnlyDay` content: nothing reads a transcript or a summary for it (`TodayListing.content`).
///
/// A day's page moves one calendar day with a system page swipe or the Previous/Next Day buttons, and the
/// Go to Date button opens any day directly. A day reached that way that Today doesn't list says plainly
/// that it has no recordings, or that its note isn't ready yet. With `pullToSync`, pulling the list down
/// runs it (the host's sync); `syncStatus`, when set, shows under the list. With `openDay`, a day chosen in
/// Go to Date is pushed onto the host's own navigation path, as a listed row is. With `cards`, a listed day's
/// page starts with its conversation cards (Phase 2b, `TodayCardFeed`), above the host's sections, the daily
/// note and the passages.
public struct TodayView<DayAccessory: View, NotesOnlyDay: View>: View {
    private struct Reload: Hashable { let query: String; let revision: Int }
    private let store: TranscriptStore
    private let onSelectPassage: (String, TimeInterval) -> Void
    private let extraDays: @Sendable (String) async -> [String]
    private let extrasRevision: Int
    private let pullToSync: (@MainActor () async -> Void)?
    private let syncStatus: String?
    private let openDay: ((TodayDaySelection) -> Void)?
    private let cards: TodayCards?
    private let dayAccessory: (TranscriptDay) -> DayAccessory
    private let notesOnlyDay: (String) -> NotesOnlyDay
    @State private var query = ""
    @State private var days: [String]?
    /// The days `main`'s query returned, and the host's note days, from the same reload as `days`.
    @State private var qualifying: Set<String> = []
    @State private var noteDays: Set<String> = []
    /// Every day, unfiltered by the search, for the date picker and day swipes.
    @State private var calendar = TodayCalendar()
    private var recent: (@MainActor () -> AnyView)?
    private var savedDay: (@MainActor (String) -> AnyView)?
    private var searchTranscripts: ((String) -> Void)?
    @State private var zone = TimeZone.current
    @State private var problem: String?
    @State private var choosingDate = false
    @State private var chosenDay: String?
    /// Only without `openDay`: the picked day, shown through this view's own destination.
    @State private var pickedDay: TodayDaySelection?

    /// Embed in the host's navigation stack. The callback opens the recording at its audio offset.
    public init(store: TranscriptStore, onSelectPassage: @escaping (String, TimeInterval) -> Void,
                extraDays: @escaping @Sendable (String) async -> [String], extrasRevision: Int = 0,
                pullToSync: (@MainActor () async -> Void)? = nil, syncStatus: String? = nil,
                openDay: ((TodayDaySelection) -> Void)? = nil, cards: TodayCards? = nil,
                @ViewBuilder dayAccessory: @escaping (String) -> DayAccessory,
                @ViewBuilder notesOnlyDay: @escaping (String) -> NotesOnlyDay) {
        self.init(store: store, onSelectPassage: onSelectPassage, extraDays: extraDays, extrasRevision: extrasRevision,
                  pullToSync: pullToSync, syncStatus: syncStatus, openDay: openDay, cards: cards,
                  listedDayAccessory: { dayAccessory($0.day) }, notesOnlyDay: notesOnlyDay)
    }

    public init(store: TranscriptStore, onSelectPassage: @escaping (String, TimeInterval) -> Void,
                extraDays: @escaping @Sendable (String) async -> [String], extrasRevision: Int = 0,
                pullToSync: (@MainActor () async -> Void)? = nil, syncStatus: String? = nil,
                openDay: ((TodayDaySelection) -> Void)? = nil, cards: TodayCards? = nil,
                searchTranscripts: ((String) -> Void)? = nil,
                recent: (@MainActor () -> AnyView)? = nil,
                savedDay: (@MainActor (String) -> AnyView)? = nil,
                @ViewBuilder listedDayAccessory: @escaping (TranscriptDay) -> DayAccessory,
                @ViewBuilder notesOnlyDay: @escaping (String) -> NotesOnlyDay) {
        self.store = store
        self.onSelectPassage = onSelectPassage
        self.extraDays = extraDays
        self.extrasRevision = extrasRevision
        self.pullToSync = pullToSync
        self.syncStatus = syncStatus
        self.openDay = openDay
        self.cards = cards
        self.recent = recent
        self.savedDay = savedDay
        self.searchTranscripts = searchTranscripts
        self.dayAccessory = listedDayAccessory
        self.notesOnlyDay = notesOnlyDay
    }

    public var body: some View {
        Group {
            if let recent, query.isEmpty {
                List {
                    if let searchTranscripts {
                        Button { searchTranscripts("") } label: {
                            Label("Search transcripts", systemImage: "magnifyingglass")
                        }
                    }
                    recent()
                    if let days, !days.isEmpty {
                        Section("Daily notes and history") {
                            ForEach(days, id: \.self) { day in
                                NavigationLink(day, value: TodayDaySelection(
                                    day: day, content: TodayListing.content(for: day, qualifying: qualifying, noteDays: noteDays)))
                            }
                        }
                    }
                    if let problem { Text(problem).foregroundStyle(.secondary) }
                }
            } else if let searchTranscripts, !query.isEmpty {
                // Keep transcript text in its explicit search screen. A phrase
                // that never made it into the daily notes is still searchable.
                List {
                    Button { searchTranscripts(query) } label: {
                        Label("Search transcripts for “\(query)”", systemImage: "magnifyingglass")
                    }
                    if let problem { Text(problem).foregroundStyle(.secondary) }
                    else if let days {
                        Section("Daily notes and history") {
                            if days.isEmpty { Text("No matching notes or history.").foregroundStyle(.secondary) }
                            ForEach(days, id: \.self) { day in
                                NavigationLink(day, value: TodayDaySelection(
                                    day: day, content: TodayListing.content(for: day, qualifying: qualifying, noteDays: noteDays)))
                            }
                        }
                    }
                }
            } else if let problem {
                ContentUnavailableView("Daily Notes Unavailable", systemImage: "exclamationmark.circle",
                                       description: Text(problem))
            } else if let days, !days.isEmpty {
                List(days, id: \.self) { day in
                    NavigationLink(day, value: TodayDaySelection(
                        day: day, content: TodayListing.content(for: day, qualifying: qualifying, noteDays: noteDays)))
                }
            } else if days == nil {
                ProgressView("Loading daily notes")
            } else if query.isEmpty {
                // Scrollable so a first pull can sync.
                ScrollView {
                    ContentUnavailableView("No Daily Notes Yet", systemImage: "calendar",
                                           description: Text("Notes appear after your recordings are transcribed and summarized."))
                        .containerRelativeFrame(.vertical)
                }
            } else {
                ContentUnavailableView.search(text: query)
            }
        }
        .modifier(PullToSync(action: pullToSync))
        .safeAreaInset(edge: .bottom) {
            if let syncStatus, !syncStatus.isEmpty {
                Text(syncStatus)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(8)
                    .background(.bar)
            }
        }
        .navigationTitle(recent == nil ? "Daily Notes" : "Conversations")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { choosingDate = true } label: { Label("Go to Date", systemImage: "calendar") }
            }
        }
        .sheet(isPresented: $choosingDate, onDismiss: {
            // Pushed only once the sheet is gone, so the jump isn't lost in the dismissal.
            if let chosenDay {
                let selection = TodayDaySelection(day: chosenDay, content: nil)
                if let openDay { openDay(selection) } else { pickedDay = selection }
            }
            chosenDay = nil
        }) {
            TodayDatePicker(calendar: calendar, zone: zone) { day in
                chosenDay = day
                choosingDate = false
            }
        }
        .navigationDestination(for: TodayDaySelection.self) { selection in
            TodayDayPager(opened: selection.day, listed: selection.content, calendar: calendar, zone: zone) { day, status in
                dayContent(day, status)
            }
        }
        .navigationDestination(item: $pickedDay) { selection in
            TodayDayPager(opened: selection.day, listed: nil, calendar: calendar, zone: zone) { day, status in
                dayContent(day, status)
            }
        }
        .searchable(text: $query, prompt: searchTranscripts == nil ? "Search daily notes" : "Search transcripts and notes")
        .onSubmit(of: .search) {
            let phrase = query.trimmingCharacters(in: .whitespacesAndNewlines)
            if !phrase.isEmpty { searchTranscripts?(phrase) }
        }
        .task(id: Reload(query: query, revision: extrasRevision)) {
            let phrase = query.trimmingCharacters(in: .whitespacesAndNewlines)
            zone = await store.timeZone
            for await _ in await store.updates(includeStatus: false) {
                do {
                    let noted: [String]
                    if phrase.isEmpty { noted = try await store.daysWithSummaries() }
                    else { noted = try await store.searchSummaries(phrase).map(\.day) }
                    let extra = await extraDays(phrase)
                    // Day names only, unfiltered, for moving between days: no transcript or summary text. A
                    // failure here only leaves day moves less informed; it never hides the list.
                    var everyNoted = noted
                    var everyExtra = extra
                    if !phrase.isEmpty {
                        everyNoted = (try? await store.daysWithSummaries()) ?? noted
                        everyExtra = await extraDays("")
                    }
                    let awaiting = (try? await store.daysNeedingSummary()) ?? []
                    try Task.checkCancellation()
                    qualifying = Set(noted)
                    noteDays = Set(extra)
                    days = TodayListing.days(qualifying: noted, noteDays: extra)
                    calendar = TodayCalendar(qualifying: Set(everyNoted), noteDays: Set(everyExtra),
                                             awaitingSummary: Set(awaiting))
                    problem = nil
                } catch {
                    if Task.isCancelled { return }
                    problem = error.localizedDescription
                }
            }
        }
    }

    /// A transcribed day without a daily note can open the host’s local conversation view.
    @ViewBuilder private func dayContent(_ day: String, _ status: TodayDayStatus) -> some View {
        switch status {
        case .listed(.full):
            // The pager sets the one title; a prefetched neighbour page must not set its own.
            DailySummaryView(day: day, store: store, onSelectPassage: onSelectPassage, listedAccessory: dayAccessory)
                .withoutNavigationTitle()
                .withCards(cards)
                .id(day)
        case .listed(.notesOnly):
            // Listed only for the host's notes: no transcript or summary is read for this day.
            List { notesOnlyDay(day) }
        case .awaitingNote:
            if let savedDay {
                List { savedDay(day) }.id(day)
            } else {
                ContentUnavailableView("Daily Note Not Ready", systemImage: "hourglass",
                                       description: Text("This day has transcribed recordings. Its note appears after it’s summarized."))
            }
        case .noRecordings:
            ContentUnavailableView("No Recordings", systemImage: "calendar",
                                   description: Text("There are no transcribed recordings from this day."))
        }
    }
}

/// A day page to push: a listed row's own decision (`content`), or nil for a day chosen in Go to Date, which
/// `TodayCalendar.status` decides. Hashable, so a host can put it on its own `NavigationPath`.
public struct TodayDaySelection: Hashable, Sendable {
    public let day: String
    public let content: TodayDayContent?

    public init(day: String, content: TodayDayContent?) {
        self.day = day
        self.content = content
    }
}

/// Pull-to-refresh runs the host's sync; without one, the list doesn't offer a pull at all.
private struct PullToSync: ViewModifier {
    let action: (@MainActor () async -> Void)?

    @ViewBuilder func body(content: Content) -> some View {
        if let action {
            content.refreshable { await action() }
        } else {
            content
        }
    }
}

/// Day pages, one calendar day apart and never past today, from the earliest listed day (or the opened day, if
/// earlier). The swipe between pages is the system's own page view, which arbitrates with the back gesture and row
/// swipes; the Previous/Next Day buttons move the same way.
///
/// The page list (`TodayDayPages`) is state, built outside `body`: on appear, and only when it goes stale for the
/// selected day (checked when the selection changes, when Keeper returns to the foreground, and once a minute, which
/// catches midnight). It is anchored on the selected day, so the selected day is always a page.
private struct TodayDayPager<Content: View>: View {
    let opened: String
    /// The listed row's own decision for `opened`; nil when opened from the date picker.
    let listed: TodayDayContent?
    let calendar: TodayCalendar
    let zone: TimeZone
    @ViewBuilder let content: (String, TodayDayStatus) -> Content
    @State private var selected: String?
    @State private var pages: TodayDayPages?
    @Environment(\.scenePhase) private var scenePhase

    private var day: String { selected ?? opened }

    private var todayName: String { TodayDatePicker.dayName(Date(), zone: zone) ?? day }

    private func status(_ page: String) -> TodayDayStatus {
        if page == opened, let listed { return .listed(listed) }
        return calendar.status(for: page)
    }

    private func refreshPages() {
        if let pages, !pages.isStale(selected: day, earliest: calendar.earliestDay, today: todayName) { return }
        pages = TodayDayPages(around: day, earliest: calendar.earliestDay, today: todayName)
    }

    var body: some View {
        let days = pages?.days ?? [day]
        let index = pages?.index(of: day) ?? 0
        paged(days)
            .navigationTitle(day)
            .toolbar {
                ToolbarItemGroup(placement: Self.dayButtons) {
                    Button { move(to: index - 1, in: days) } label: {
                        Label("Previous Day", systemImage: "chevron.left")
                    }
                    .disabled(index <= 0)
                    Spacer()
                    Button { move(to: index + 1, in: days) } label: {
                        Label("Next Day", systemImage: "chevron.right")
                    }
                    .disabled(index >= days.count - 1)
                }
            }
            .onAppear(perform: refreshPages)
            .onChange(of: selected) { refreshPages() }
            .onChange(of: scenePhase) { if scenePhase == .active { refreshPages() } }
            // A newly earlier listed day is a page at once (#48).
            .onChange(of: calendar.earliestDay) { refreshPages() }
            // The minute check (it catches midnight) restarts with the calendar's earliest day and the app's activity,
            // so it never refreshes against the calendar it started with; it stops in the background and does nothing
            // once cancelled (#48).
            .task(id: MinuteCheck(earliest: calendar.earliestDay, active: scenePhase == .active)) {
                guard scenePhase == .active else { return }
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(60))
                    guard !Task.isCancelled else { return }
                    refreshPages()
                }
            }
    }

    private struct MinuteCheck: Hashable {
        let earliest: String?
        let active: Bool
    }

    @ViewBuilder private func paged(_ days: [String]) -> some View {
        #if os(iOS)
        TabView(selection: Binding(get: { day }, set: { selected = $0 })) {
            ForEach(days, id: \.self) { page in
                content(page, status(page)).tag(page)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        #else
        content(day, status(day))
        #endif
    }

    #if os(iOS)
    private static var dayButtons: ToolbarItemPlacement { .bottomBar }
    #else
    private static var dayButtons: ToolbarItemPlacement { .automatic }
    #endif

    private func move(to index: Int, in days: [String]) {
        guard days.indices.contains(index) else { return }
        withAnimation { selected = days[index] }
    }
}

/// Picks any day up to today and says plainly whether it has recordings before opening it.
private struct TodayDatePicker: View {
    let calendar: TodayCalendar
    let zone: TimeZone
    let choose: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var date: Date

    init(calendar: TodayCalendar, zone: TimeZone, choose: @escaping (String) -> Void) {
        self.calendar = calendar
        self.zone = zone
        self.choose = choose
        // Starts on the newest listed day, so the latest notes are one tap away; never past now, the picker's bound.
        let now = Date()
        let newest = calendar.listedDays.last.flatMap { Self.date(of: $0, zone: zone) } ?? now
        _date = State(initialValue: min(newest, now))
    }

    private var day: String? { Self.dayName(date, zone: zone) }

    var body: some View {
        NavigationStack {
            Form {
                DatePicker("Day", selection: $date, in: ...Date(), displayedComponents: .date)
                    .datePickerStyle(.graphical)
                    .environment(\.timeZone, zone)
                    .environment(\.calendar, Self.gregorian(zone))
                Section {
                    switch day.map(calendar.status(for:)) {
                    case .listed?: Label("Has a daily note", systemImage: "checkmark.circle")
                    case .awaitingNote?: Label("Saved transcripts", systemImage: "text.bubble")
                    case .noRecordings?, nil: Label("No recordings on this day", systemImage: "minus.circle")
                    }
                }
            }
            .navigationTitle("Go to Date")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Open") { if let day { choose(day) } }.disabled(day == nil)
                }
            }
        }
    }

    private static func gregorian(_ zone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar
    }

    /// The store's day name for an instant, in the zone it names days in.
    static func dayName(_ date: Date, zone: TimeZone) -> String? {
        let parts = gregorian(zone).dateComponents([.year, .month, .day], from: date)
        guard let year = parts.year, let month = parts.month, let day = parts.day else { return nil }
        return TodayDayNavigation.name(year: year, month: month, day: day)
    }

    static func date(of name: String, zone: TimeZone) -> Date? {
        guard let day = TodayDayNavigation.parse(name) else { return nil }
        return gregorian(zone).date(from: DateComponents(year: day.year, month: day.month, day: day.day, hour: 12))
    }
}

/// One day's summary and passages, with the host's `accessory` sections first. In Today's pager with the host's
/// `cards`, the day's conversation cards come before them, and the passages are folded behind a row once the
/// cards cover the whole day (`TodayCardFeed`); they are never removed.
public struct DailySummaryView<Accessory: View>: View {
    private let day: String
    private let store: TranscriptStore
    private let onSelectPassage: (String, TimeInterval) -> Void
    private let accessory: (TranscriptDay) -> Accessory
    /// False inside Today's day pager, which sets the one title itself (`withoutNavigationTitle`).
    var showsNavigationTitle = true
    /// Set only inside Today's pager (`withCards`).
    var cards: TodayCards?
    @State private var detail: TranscriptDay?
    @State private var problem: String?
    @State private var cardSource = TodayCardFeed.Source.loading
    /// `cards.privacyRevision` when `cardSource` was read.
    @State private var cardsReadUnder: Int?
    /// Whether the marks could judge `cardSource` when it was read (`TodayCardsLoader.Read.privacyKnown`).
    @State private var cardsPrivacyKnown = false
    /// The charge runs when `cardSource` was read, to read again once one has rewritten cards.
    @State private var cardsReadAt: TodayCardFeed.CardWrites?
    /// Counts card reads started; only the latest one started may show its result, so a slow read never
    /// replaces a newer one.
    @State private var cardReads = 0
    /// Whether the folded passages are open; kept while the page's cards are read again.
    @State private var passagesExpanded = false
    @Environment(\.scenePhase) private var scenePhase

    private var cardPage: TodayCardFeed.Page? {
        guard let cards else { return nil }
        return TodayCardFeed.page(cardSource, privacy: cardPrivacy(cards))
    }

    public init(day: String, store: TranscriptStore, onSelectPassage: @escaping (String, TimeInterval) -> Void,
                @ViewBuilder accessory: @escaping (String) -> Accessory) {
        self.init(day: day, store: store, onSelectPassage: onSelectPassage, listedAccessory: { accessory($0.day) })
    }

    /// `listedAccessory` gets the day as it was read, with the interval its passages were grouped by.
    public init(day: String, store: TranscriptStore, onSelectPassage: @escaping (String, TimeInterval) -> Void,
                @ViewBuilder listedAccessory: @escaping (TranscriptDay) -> Accessory) {
        self.day = day
        self.store = store
        self.onSelectPassage = onSelectPassage
        self.accessory = listedAccessory
    }

    public var body: some View {
        Group {
            if let problem {
                ContentUnavailableView("Daily Note Unavailable", systemImage: "exclamationmark.circle",
                                       description: Text(problem))
            } else if let detail {
                let page = cardPage
                List {
                    if let page { ConversationCardsSection(page: page, onSelectPassage: onSelectPassage) }
                    accessory(detail)
                    if detail.summary != nil || !detail.passages.isEmpty {
                        Section("Summary") {
                            if let summary = detail.summary {
                                Text(summary.text)
                                Text(summary.engine.rawValue).font(.footnote).foregroundStyle(.secondary)
                            } else {
                                Text("Awaiting summary").foregroundStyle(.secondary)
                            }
                        }
                        Section("Passages") {
                            if page?.passages == .folded {
                                DisclosureGroup("All passages (\(detail.passages.count))", isExpanded: $passagesExpanded) { passages(detail) }
                            } else {
                                passages(detail)
                            }
                        }
                    }
                }
            } else {
                ProgressView("Loading passages")
            }
        }
        .modifier(NavigationTitleIfShown(title: showsNavigationTitle ? day : nil))
        // Read again when the transcripts change and as soon as a mark is asked for; meanwhile cards read under
        // the old marks show time and duration only (`TodayCardFeed.Privacy.changing`).
        .task(id: CardReload(day: day, revision: cards?.privacyRevision, active: scenePhase == .active)) {
            // Only in the foreground: a read can refresh the privacy index, which opens and scans the archive.
            guard let loader = cards?.loader, let revision = cards?.privacyRevision, scenePhase == .active else { return }
            for await _ in await store.updates(includeStatus: false, on: day) {
                await readCards(loader, under: revision)
            }
        }
        // Every 30 seconds in the foreground, read again (reading only) while some cards have no notes, the marks
        // could not judge them, or a charge run may have rewritten them since they were read. Checking costs no I/O.
        .task(id: CardPoll(day: day, revision: cards?.privacyRevision, active: scenePhase == .active)) {
            guard let loader = cards?.loader, let revision = cards?.privacyRevision, scenePhase == .active else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled else { return }
                if cardsWaiting(loader) { await readCards(loader, under: revision) }
            }
        }
        .task(id: day) {
            for await _ in await store.updates(includeStatus: false, on: day) {
                do {
                    let result = try await store.transcriptDay(day)
                    try Task.checkCancellation()
                    detail = result
                    problem = nil
                } catch {
                    if Task.isCancelled { return }
                    problem = error.localizedDescription
                }
            }
        }
    }
}

extension TodayView where DayAccessory == EmptyView, NotesOnlyDay == EmptyView {
    /// Embed in the host's navigation stack. The callback opens the recording at its audio offset.
    public init(store: TranscriptStore, onSelectPassage: @escaping (String, TimeInterval) -> Void) {
        self.init(store: store, onSelectPassage: onSelectPassage, extraDays: { _ in [] },
                  dayAccessory: { _ in EmptyView() }, notesOnlyDay: { _ in EmptyView() })
    }
}

extension DailySummaryView {
    /// For Today's day pager, which sets the one title from its selected day.
    func withoutNavigationTitle() -> Self {
        var copy = self
        copy.showsNavigationTitle = false
        return copy
    }

    /// Whether to read the cards again now (`TodayCardFeed.readsAgain`).
    private func cardsWaiting(_ loader: TodayCardsLoader) -> Bool {
        guard let cards, let page = cardPage else { return false }
        let written = TodayCardFeed.cardsMayHaveChanged(since: cardsReadAt, now: loader.writes())
        return TodayCardFeed.readsAgain(page, privacy: cardPrivacy(cards), hasRead: cardsReadUnder != nil, cardsWritten: written)
    }

    /// How far the cards shown can be trusted (`TodayCardFeed.privacy`).
    private func cardPrivacy(_ cards: TodayCards) -> TodayCardFeed.Privacy {
        TodayCardFeed.privacy(readable: cards.privacyReadable, judged: cardsPrivacyKnown,
                              readUnder: cardsReadUnder, current: cards.privacyRevision)
    }

    /// Reads the cards and shows them, unless a newer read started meanwhile (by the poll or a transcript
    /// change) or the task was cancelled.
    private func readCards(_ loader: TodayCardsLoader, under revision: Int) async {
        cardReads += 1
        let started = cardReads
        let read = await loader.load(day)
        guard !Task.isCancelled, started == cardReads else { return }
        cardSource = read.source
        cardsPrivacyKnown = read.privacyKnown
        cardsReadAt = read.writes
        cardsReadUnder = revision
    }

    /// For Today's day pager: the host's conversation cards, if any.
    func withCards(_ cards: TodayCards?) -> Self {
        var copy = self
        copy.cards = cards
        return copy
    }

    @ViewBuilder private func passages(_ detail: TranscriptDay) -> some View {
        ForEach(detail.passages.indices, id: \.self) { index in
            let passage = detail.passages[index]
            Button { onSelectPassage(passage.recordingID, passage.offset) } label: {
                VStack(alignment: .leading) {
                    Text(passage.date, style: .time).font(.caption).foregroundStyle(.secondary)
                    Text(passage.text)
                }
            }
            .buttonStyle(.plain)
        }
    }
}

private struct CardReload: Hashable {
    let day: String
    let revision: Int?
    let active: Bool
}

private struct CardPoll: Hashable {
    let day: String
    let revision: Int?
    let active: Bool
}

/// Sets the title only when there is one, so a page hosted in a pager leaves the bar's title to the pager.
private struct NavigationTitleIfShown: ViewModifier {
    let title: String?

    @ViewBuilder func body(content: Content) -> some View {
        if let title { content.navigationTitle(title) } else { content }
    }
}

extension DailySummaryView where Accessory == EmptyView {
    public init(day: String, store: TranscriptStore, onSelectPassage: @escaping (String, TimeInterval) -> Void) {
        self.init(day: day, store: store, onSelectPassage: onSelectPassage, accessory: { _ in EmptyView() })
    }
}
