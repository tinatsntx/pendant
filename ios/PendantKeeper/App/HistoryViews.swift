import Foundation
import PendantHistory
import SwiftUI
import UniformTypeIdentifiers

// Phase 6a-2 of the parity plan (docs/keeper-ai-design.md §21): Keeper's read-only Limitless history screens, pushed
// on Today's navigation stack. What they decide is in PendantHistory (`HistoryScreens.swift`, `HistoryImportFlow.swift`)
// and `KeeperHistory`; these views only draw it. Every entry, day and hit is labelled Limitless history and drawn
// verbatim: no Markdown, links, selection, copy, share, drag, model, Ask, recap or reminder path. Audio windows (phase
// 6a-3, §22) are listed here and played only on their own page (`HistoryAudioViews.swift`). Since phase 6a-4 (§23) an
// Ask citation of the history opens its entry here too (`ImportedHistoryCitationPage`), read the same way.

extension View {
    /// Today's Limitless history pages: the history, a day and an entry.
    func limitlessHistoryPages() -> some View {
        navigationDestination(for: HistoryRoute.self) { route in
            HistoryPage(route: route)
        }
    }
}

extension NavigationPath {
    /// Pushes the Limitless history onto Today's path.
    mutating func appendLimitlessHistory() {
        append(HistoryRoute.history)
    }
}

/// Today's button for the history, beside Starred and Recaps.
struct TodayHistoryButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(HistoryWording.todayButton, systemImage: "books.vertical")
        }
        .buttonStyle(.bordered)
        .accessibilityLabel(Text(verbatim: HistoryWording.todayButtonAccessibility))
    }
}

/// On a Today day page: a link to that day's Limitless history, when Today's list found any for it.
struct HistoryDaySection: View {
    let day: String
    @State private var history = KeeperHistory.shared

    var body: some View {
        if history.todayDays.contains(day), let link = HistoryDayLink(day: day, timeZone: history.todayZone) {
            Section {
                NavigationLink(value: HistoryRoute.day(link)) {
                    Label(HistoryWording.todayRow, systemImage: "books.vertical")
                }
            } footer: {
                Text(verbatim: HistoryWording.todayFooter)
            }
        }
    }
}

/// An Ask citation or offered passage of imported Limitless history (phase 6a-4, docs/keeper-ai-design.md §23), opened on
/// the Ask tab's stack: the history's own entry page at the cited segment, which says when that segment changed since or
/// the entry is gone. Only a well-formed imported ID opens anything. Ask passes plain values, so it never needs the history
/// library.
struct ImportedHistoryCitationPage: View {
    let entryID: String
    let segment: Int
    let segmentHash: String

    var body: some View {
        if let link = HistoryEntryLink(entryID: entryID, segment: segment, segmentHash: segmentHash) {
            HistoryEntryScreen(link: link)
        } else {
            ContentUnavailableView {
                Label(HistoryWording.title, systemImage: "books.vertical")
            } description: {
                Text(verbatim: HistoryWording.entryGone)
            }
        }
    }
}

struct HistoryPage: View {
    let route: HistoryRoute

    var body: some View {
        switch route {
        case .history: HistoryHome()
        case .day(let link): HistoryDayPage(link: link)
        case .entry(let link): HistoryEntryScreen(link: link)
        case .audio(let link): HistoryAudioScreen(link: link)
        }
    }
}

// MARK: The history

private struct HistoryHome: View {
    @State private var history = KeeperHistory.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var choosing = false
    @State private var pickerProblem: HistoryImportRefusal?
    @State private var overview: KeeperHistory.Overview?
    @State private var loadProblem: String?
    @State private var reads = HistoryReadClock()
    @State private var attempt = 0
    @State private var query = ""
    @State private var search = HistorySearchState()
    @State private var searchAttempt = 0
    @State private var searchedRevision = -1
    @State private var zone = TimeZone.current

    private struct Reload: Hashable {
        let revision: Int
        let importing: Bool
        let active: Bool
        let attempt: Int
    }

    private struct SearchKey: Hashable {
        let query: String?
        let revision: Int
        let importing: Bool
        let active: Bool
        let attempt: Int
    }

    var body: some View {
        List {
            Section {
                Text(verbatim: HistoryWording.about)
            } footer: {
                Text(verbatim: HistoryWording.onDevice + " " + HistoryWording.privateMarks)
            }
            importSection
            if overview?.setAside == true {
                Section {
                    Label(HistoryWording.damaged, systemImage: "exclamationmark.triangle")
                }
            }
            if HistorySearchState.normalized(query) == nil {
                daysSection
            } else {
                resultsSection
            }
        }
        .navigationTitle(Text(verbatim: HistoryWording.title))
        .searchable(text: $query, prompt: Text(verbatim: HistoryWording.searchPrompt))
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let folder):
                pickerProblem = nil
                history.startImport(folder)
            case .failure:
                pickerProblem = .pickerFailed
            }
        }
        .onChange(of: history.revision) { reads.historyChanged() }
        // Read when the page appears, in the foreground, after an import ends and on Try Again; never during an import,
        // which holds the history until it ends. Nothing polls.
        .task(id: Reload(revision: history.revision, importing: history.isImporting, active: scenePhase == .active,
                         attempt: attempt)) {
            await loadOverview()
        }
        .task(id: SearchKey(query: HistorySearchState.normalized(query), revision: history.revision,
                            importing: history.isImporting, active: scenePhase == .active, attempt: searchAttempt)) {
            await runSearch()
        }
    }

    private func loadOverview() async {
        guard scenePhase == .active, !history.isImporting else { return }
        zone = TimeZone.current
        guard let store = history.storeIfPresent() else {
            overview = KeeperHistory.Overview.empty
            loadProblem = nil
            return
        }
        let revision = history.revision
        let ticket = reads.begin()
        do {
            let read = try await KeeperHistory.overview(of: store, zone: zone)
            guard reads.accepts(ticket), !Task.isCancelled, !history.isImporting, history.revision == revision else { return }
            overview = read
            loadProblem = nil
        } catch {
            guard reads.accepts(ticket), !Task.isCancelled, !history.isImporting, history.revision == revision else { return }
            loadProblem = Self.message(error)
        }
    }

    private func runSearch() async {
        guard scenePhase == .active, !Task.isCancelled else { return }
        guard !history.isImporting else { return }
        let revision = history.revision
        // A disappearing page can cancel an in-flight search. Reissue it when the page returns.
        let restart = searchedRevision != revision || search.results == .searching
        guard let ticket = search.update(query) ?? (restart ? search.historyChanged() : nil) else { return }
        searchedRevision = revision
        let words = search.phrase
        func isCurrent() -> Bool {
            !Task.isCancelled && !history.isImporting && history.revision == revision
                && HistorySearchState.normalized(query) == words
        }
        guard let store = history.storeIfPresent() else {
            search.found([], for: ticket)
            return
        }
        do {
            let hits = try await KeeperHistory.search(words, in: store)
            guard isCurrent() else { return }
            search.found(hits, for: ticket)
        } catch {
            guard isCurrent() else { return }
            search.failed(Self.message(error), for: ticket)
        }
    }

    static func message(_ error: any Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? "Keeper couldn't read the Limitless history."
    }

    @ViewBuilder private var importSection: some View {
        Section {
            switch history.slot.phase {
            case .running:
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    ProgressView()
                    Text(verbatim: history.slot.isStopping ? HistoryWording.stopping : HistoryWording.importing)
                }
                .accessibilityElement(children: .combine)
                Button(HistoryWording.stopButton, role: .destructive) { history.stopImport() }
                    .disabled(history.slot.isStopping)
            case .ended(let outcome, let cause):
                HistoryImportSummaryView(summary: HistoryImportSummary(outcome: outcome, stopCause: cause))
                importButton(again: true)
            case .idle:
                if let report = overview?.lastImport {
                    HistoryImportSummaryView(summary: HistoryImportSummary(report: report))
                }
                importButton(again: overview?.lastImport != nil)
            }
            if let pickerProblem, !history.isImporting {
                Label(pickerProblem.message, systemImage: "exclamationmark.triangle")
            }
        } header: {
            Text("Import")
        } footer: {
            if !history.isImporting {
                Text(verbatim: HistoryWording.noKeeperCopy + " " + HistoryWording.audioHere)
            }
        }
    }

    private func importButton(again: Bool) -> some View {
        Button {
            pickerProblem = nil
            choosing = true
        } label: {
            Label(again ? HistoryWording.importAgainButton : HistoryWording.importButton, systemImage: "folder")
        }
        .disabled(history.isImporting)
    }

    @ViewBuilder private var daysSection: some View {
        if let loadProblem {
            Section {
                Label(loadProblem, systemImage: "exclamationmark.triangle")
                Button("Try Again") { attempt += 1 }
            }
        } else if history.isImporting, overview?.days.isEmpty ?? true {
            Section { Text(verbatim: HistoryWording.waitForImport) }
        } else if let overview {
            if overview.days.isEmpty {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: HistoryWording.empty).font(.headline)
                        Text(verbatim: HistoryWording.emptyDetail)
                    }
                    .accessibilityElement(children: .combine)
                }
            } else {
                Section {
                    ForEach(overview.days, id: \.self) { day in
                        if let link = HistoryDayLink(day: day, timeZone: zone) {
                            NavigationLink(value: HistoryRoute.day(link)) {
                                Text(verbatim: HistoryDates.day(link))
                            }
                        }
                    }
                } header: {
                    Text("Days")
                } footer: {
                    Text(verbatim: HistoryWording.daysFooter)
                }
            }
        } else {
            Section { ProgressView() }
        }
    }

    @ViewBuilder private var resultsSection: some View {
        Section {
            if history.isImporting {
                Text(verbatim: HistoryWording.searchWaits)
            } else if searchedRevision != history.revision || search.phrase != HistorySearchState.normalized(query) {
                ProgressView()
            } else {
                switch search.results {
                case .idle:
                    EmptyView()
                case .searching:
                    ProgressView()
                case .failed(let message):
                    Label(message, systemImage: "exclamationmark.triangle")
                    Button("Try Again") { searchAttempt += 1 }
                case .found(let hits):
                    if hits.isEmpty {
                        Text(verbatim: "No Limitless history has \u{201C}\(search.phrase)\u{201D}.")
                    } else {
                        ForEach(hits, id: \.segmentHash) { hit in
                            if let link = HistoryEntryLink(hit) {
                                NavigationLink(value: HistoryRoute.entry(link)) {
                                    HistoryHitRow(hit: hit, zone: zone)
                                }
                            }
                        }
                    }
                }
            }
        } header: {
            Text(verbatim: HistoryWording.title)
        } footer: {
            Text(verbatim: HistoryWording.searchHelp)
        }
    }
}

private struct HistoryImportSummaryView: View {
    let summary: HistoryImportSummary

    private var icon: String {
        switch summary.tone {
        case .done: "checkmark.circle"
        case .gaps: "exclamationmark.circle"
        case .stopped: "pause.circle"
        case .problem: "exclamationmark.triangle"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label {
                Text(verbatim: summary.title).font(.headline)
            } icon: {
                Image(systemName: icon)
            }
            ForEach(Array(summary.counts.enumerated()), id: \.offset) { line in
                Text(verbatim: line.element).font(.subheadline)
            }
            if let advice = summary.advice {
                Text(verbatim: advice).font(.subheadline)
            }
            ForEach(Array(summary.problems.enumerated()), id: \.offset) { line in
                Text(verbatim: line.element).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .contain)
    }
}

private struct HistoryHitRow: View {
    let hit: HistorySearchHit
    let zone: TimeZone

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: hit.entryTitle.isEmpty ? HistoryWording.untitled : hit.entryTitle).font(.headline)
            Text(verbatim: hit.segment.text).lineLimit(4)
            Text(verbatim: "\(hit.sourceLabel) \u{00B7} \(HistoryDates.dateTime(hit.segment.start ?? hit.entryStart, zone))")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: A day

private struct HistoryDayPage: View {
    let link: HistoryDayLink
    @State private var history = KeeperHistory.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var entries: [HistoryEntrySummary]?
    @State private var audioRows: [HistoryAudioRow] = []
    @State private var problem: String?
    @State private var reads = HistoryReadClock()
    @State private var attempt = 0

    private struct Reload: Hashable {
        let revision: Int
        let importing: Bool
        let active: Bool
        let attempt: Int
    }

    var body: some View {
        List {
            if let problem {
                Section {
                    Label(problem, systemImage: "exclamationmark.triangle")
                    Button("Try Again") { attempt += 1 }
                }
            } else if let entries {
                if entries.isEmpty {
                    Section { Text(verbatim: audioRows.isEmpty ? HistoryWording.dayEmpty : HistoryWording.audioOnlyDay) }
                } else {
                    Section {
                        ForEach(entries, id: \.id) { entry in
                            if let target = HistoryEntryLink(entry) {
                                NavigationLink(value: HistoryRoute.entry(target)) {
                                    HistoryEntryRow(entry: entry, zone: link.timeZone)
                                }
                            }
                        }
                    } header: {
                        Text(verbatim: HistoryWording.title)
                    } footer: {
                        Text(verbatim: HistoryWording.privateMarks)
                    }
                }
                HistoryAudioSection(rows: audioRows, zone: link.timeZone)
            } else if history.isImporting {
                Section { Text(verbatim: HistoryWording.waitForImport) }
            } else {
                Section { ProgressView() }
            }
        }
        .navigationTitle(Text(verbatim: HistoryDates.day(link)))
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: history.revision) { reads.historyChanged() }
        .task(id: Reload(revision: history.revision, importing: history.isImporting, active: scenePhase == .active,
                         attempt: attempt)) {
            await load()
        }
    }

    private func load() async {
        guard scenePhase == .active, !history.isImporting else { return }
        guard let store = history.storeIfPresent() else {
            entries = []
            audioRows = []
            problem = nil
            return
        }
        let revision = history.revision
        let ticket = reads.begin()
        do {
            let read = try await KeeperHistory.entries(on: link, in: store)
            let audio = try await KeeperHistory.audio(on: link, in: store)
            guard reads.accepts(ticket), !Task.isCancelled, !history.isImporting, history.revision == revision else { return }
            entries = read
            audioRows = audio
            problem = nil
        } catch {
            guard reads.accepts(ticket), !Task.isCancelled, !history.isImporting, history.revision == revision else { return }
            problem = HistoryHome.message(error)
        }
    }
}

private struct HistoryEntryRow: View {
    let entry: HistoryEntrySummary
    let zone: TimeZone

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: entry.title.isEmpty ? HistoryWording.untitled : entry.title).font(.headline)
            Text(verbatim: HistoryDates.span(entry.start, entry.end, zone)).font(.subheadline)
            Text(verbatim: entry.complete ? entry.sourceLabel : "\(entry.sourceLabel) \u{00B7} not finished exporting")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: An entry

private struct HistoryEntryScreen: View {
    let link: HistoryEntryLink
    @State private var history = KeeperHistory.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var shown = Shown.loading
    @State private var audioRows: [HistoryAudioRow] = []
    @State private var reads = HistoryReadClock()
    @State private var attempt = 0
    @State private var scrolled = false
    @AccessibilityFocusState private var focused: Int?
    @Environment(\.timeZone) private var zone

    private enum Shown: Equatable {
        case loading
        case page(HistoryEntryPage)
        case gone
        case failed(String)
    }

    private struct Reload: Hashable {
        let revision: Int
        let importing: Bool
        let active: Bool
        let attempt: Int
    }

    var body: some View {
        ScrollViewReader { proxy in
            List {
                switch shown {
                case .loading:
                    Section {
                        if history.isImporting { Text(verbatim: HistoryWording.waitForImport) } else { ProgressView() }
                    }
                case .gone:
                    Section { Text(verbatim: HistoryWording.entryGone) }
                case .failed(let message):
                    Section {
                        Label(message, systemImage: "exclamationmark.triangle")
                        Button("Try Again") { attempt += 1 }
                    }
                case .page(let page):
                    Section {
                        HistoryEntryHeading(page: page, zone: zone)
                    }
                    HistoryAudioSection(rows: audioRows, zone: zone)
                    Section {
                        ForEach(page.rows) { row in
                            HistorySegmentRow(row: row, zone: zone)
                                .id(row.ordinal)
                                .accessibilityFocused($focused, equals: row.ordinal)
                        }
                    } footer: {
                        Text(verbatim: HistoryWording.onDevice + " " + HistoryWording.privateMarks + " " + HistoryWording.audioHere)
                    }
                }
            }
            .onChange(of: shown) { _, now in
                guard !scrolled, case .page(let page) = now, case .row(let ordinal) = page.match else { return }
                scrolled = true
                // After the rows are laid out: show the matching words, and move VoiceOver there.
                Task { @MainActor in
                    proxy.scrollTo(ordinal, anchor: .center)
                    focused = ordinal
                }
            }
        }
        .navigationTitle(Text(verbatim: HistoryWording.title))
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: history.revision) { reads.historyChanged() }
        .task(id: Reload(revision: history.revision, importing: history.isImporting, active: scenePhase == .active,
                         attempt: attempt)) {
            await load()
        }
    }

    private func load() async {
        guard scenePhase == .active, !history.isImporting else { return }
        guard let store = history.storeIfPresent() else {
            shown = .gone
            return
        }
        let revision = history.revision
        let ticket = reads.begin()
        do {
            let page = try await KeeperHistory.page(for: link, in: store)
            var audio: [HistoryAudioRow] = []
            if let page { audio = try await KeeperHistory.audio(for: page, zone: zone, in: store) }
            guard reads.accepts(ticket), !Task.isCancelled, !history.isImporting, history.revision == revision else { return }
            audioRows = audio
            shown = page.map(Shown.page) ?? .gone
        } catch {
            guard reads.accepts(ticket), !Task.isCancelled, !history.isImporting, history.revision == revision else { return }
            shown = .failed(HistoryHome.message(error))
        }
    }
}

private struct HistoryEntryHeading: View {
    let page: HistoryEntryPage
    let zone: TimeZone

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: page.title.isEmpty ? HistoryWording.untitled : page.title)
                .font(.title3.bold())
            Text(verbatim: HistoryDates.dateTime(page.start, zone) + " \u{2013} " + HistoryDates.endTime(page.start, page.end, zone))
                .font(.subheadline)
            Text(verbatim: page.sourceLabel + " \u{00B7} " + (page.complete ? HistoryWording.completeDay : HistoryWording.provisionalDay))
                .font(.footnote)
                .foregroundStyle(.secondary)
            switch page.match {
            case .title:
                Label(HistoryWording.matchInTitle, systemImage: "magnifyingglass").font(.footnote)
            case .changed:
                Label(HistoryWording.matchChanged, systemImage: "exclamationmark.circle").font(.footnote)
            case .start, .row:
                EmptyView()
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct HistorySegmentRow: View {
    let row: HistoryEntryPage.Row
    let zone: TimeZone
    @ScaledMetric(relativeTo: .body) private var indentStep: CGFloat = 12

    private var details: String? {
        var parts: [String] = []
        if let speaker = row.speaker, !speaker.isEmpty { parts.append(speaker) }
        if let start = row.start { parts.append(HistoryDates.time(start, zone)) }
        return parts.isEmpty ? nil : parts.joined(separator: " \u{00B7} ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if row.isMatch {
                Label("Search match", systemImage: "magnifyingglass")
                    .font(.caption.bold())
            }
            if let details {
                Text(verbatim: details).font(.caption).foregroundStyle(.secondary)
            }
            Text(verbatim: row.text)
                .font(row.isHeading ? .headline : .body)
        }
        .padding(.leading, CGFloat(row.indent) * indentStep)
        .listRowBackground(row.isMatch ? Color.accentColor.opacity(0.15) : nil)
        .accessibilityElement(children: .combine)
    }
}

// MARK: Dates

/// Dates and times as the history screens show them, in a given zone.
enum HistoryDates {
    static func day(_ link: HistoryDayLink) -> String {
        guard let start = link.start else { return link.day }
        return start.formatted(Date.FormatStyle(date: .complete, time: .omitted, timeZone: link.timeZone))
    }

    static func time(_ date: Date, _ zone: TimeZone) -> String {
        date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, timeZone: zone))
    }

    static func dateTime(_ date: Date, _ zone: TimeZone) -> String {
        date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, timeZone: zone))
    }

    /// The end time, with its date when it ends on a later day than it starts.
    static func endTime(_ start: Date, _ end: Date, _ zone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar.isDate(start, inSameDayAs: end) ? time(end, zone) : dateTime(end, zone)
    }

    static func span(_ start: Date, _ end: Date, _ zone: TimeZone) -> String {
        time(start, zone) + " \u{2013} " + endTime(start, end, zone)
    }

    /// An audio window's times, with a date wherever it leaves the page's day or crosses midnight.
    static func window(_ row: HistoryAudioRow, _ zone: TimeZone) -> String {
        let start = row.showsStartDate ? dateTime(row.start, zone) : time(row.start, zone)
        let end = row.showsEndDate ? dateTime(row.end, zone) : time(row.end, zone)
        return start + " \u{2013} " + end
    }
}
