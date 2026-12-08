import PendantTodayListing
import PendantTranscripts
import SwiftUI

/// Daily notes by day. A host can add its own content: `extraDays` names further days to list for a
/// search phrase (all of them for an empty phrase), such as days with notes the host keeps, and
/// `dayAccessory` adds sections to the top of a day. Changing `extrasRevision` reloads the list. The
/// `listedDayAccessory` form passes the day as it was read (`TranscriptDay`), with the absolute
/// interval its passages were grouped by. A day listed only through `extraDays` shows just the host's
/// `notesOnlyDay` content: nothing reads a transcript or a summary for it (`TodayListing.content`).
public struct TodayView<DayAccessory: View, NotesOnlyDay: View>: View {
    private struct DaySelection: Hashable { let day: String; let content: TodayDayContent }
    private struct Reload: Hashable { let query: String; let revision: Int }
    private let store: TranscriptStore
    private let onSelectPassage: (String, TimeInterval) -> Void
    private let extraDays: @Sendable (String) async -> [String]
    private let extrasRevision: Int
    private let dayAccessory: (TranscriptDay) -> DayAccessory
    private let notesOnlyDay: (String) -> NotesOnlyDay
    @State private var query = ""
    @State private var days: [String]?
    /// The days `main`'s query returned, and the host's note days, from the same reload as `days`.
    @State private var qualifying: Set<String> = []
    @State private var noteDays: Set<String> = []
    @State private var problem: String?

    /// Embed in the host's navigation stack. The callback opens the recording at its audio offset.
    public init(store: TranscriptStore, onSelectPassage: @escaping (String, TimeInterval) -> Void,
                extraDays: @escaping @Sendable (String) async -> [String], extrasRevision: Int = 0,
                @ViewBuilder dayAccessory: @escaping (String) -> DayAccessory,
                @ViewBuilder notesOnlyDay: @escaping (String) -> NotesOnlyDay) {
        self.init(store: store, onSelectPassage: onSelectPassage, extraDays: extraDays, extrasRevision: extrasRevision,
                  listedDayAccessory: { dayAccessory($0.day) }, notesOnlyDay: notesOnlyDay)
    }

    public init(store: TranscriptStore, onSelectPassage: @escaping (String, TimeInterval) -> Void,
                extraDays: @escaping @Sendable (String) async -> [String], extrasRevision: Int = 0,
                @ViewBuilder listedDayAccessory: @escaping (TranscriptDay) -> DayAccessory,
                @ViewBuilder notesOnlyDay: @escaping (String) -> NotesOnlyDay) {
        self.store = store
        self.onSelectPassage = onSelectPassage
        self.extraDays = extraDays
        self.extrasRevision = extrasRevision
        self.dayAccessory = listedDayAccessory
        self.notesOnlyDay = notesOnlyDay
    }

    public var body: some View {
        Group {
            if let problem {
                ContentUnavailableView("Daily Notes Unavailable", systemImage: "exclamationmark.circle",
                                       description: Text(problem))
            } else if let days, !days.isEmpty {
                List(days, id: \.self) { day in
                    NavigationLink(day, value: DaySelection(
                        day: day, content: TodayListing.content(for: day, qualifying: qualifying, noteDays: noteDays)))
                }
            } else if days == nil {
                ProgressView("Loading daily notes")
            } else if query.isEmpty {
                ContentUnavailableView("No Daily Notes Yet", systemImage: "calendar",
                                       description: Text("Notes appear after your recordings are transcribed and summarized."))
            } else {
                ContentUnavailableView.search(text: query)
            }
        }
        .navigationTitle("Daily Notes")
        .navigationDestination(for: DaySelection.self) { selection in
            switch selection.content {
            case .full:
                DailySummaryView(day: selection.day, store: store, onSelectPassage: onSelectPassage, listedAccessory: dayAccessory)
            case .notesOnly:
                // Listed only for the host's notes: no transcript or summary is read for this day.
                List { notesOnlyDay(selection.day) }
                    .navigationTitle(selection.day)
            }
        }
        .searchable(text: $query, prompt: "Search daily notes")
        .task(id: Reload(query: query, revision: extrasRevision)) {
            let phrase = query.trimmingCharacters(in: .whitespacesAndNewlines)
            for await _ in await store.updates() {
                do {
                    let noted: [String]
                    if phrase.isEmpty { noted = try await store.daysWithSummaries() }
                    else { noted = try await store.searchSummaries(phrase).map(\.day) }
                    let extra = await extraDays(phrase)
                    try Task.checkCancellation()
                    qualifying = Set(noted)
                    noteDays = Set(extra)
                    days = TodayListing.days(qualifying: noted, noteDays: extra)
                    problem = nil
                } catch {
                    if Task.isCancelled { return }
                    problem = error.localizedDescription
                }
            }
        }
    }
}

/// One day's summary and passages, with the host's `accessory` sections first.
public struct DailySummaryView<Accessory: View>: View {
    private let day: String
    private let store: TranscriptStore
    private let onSelectPassage: (String, TimeInterval) -> Void
    private let accessory: (TranscriptDay) -> Accessory
    @State private var detail: TranscriptDay?
    @State private var problem: String?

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
                List {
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
                }
            } else {
                ProgressView("Loading passages")
            }
        }
        .navigationTitle(day)
        .task(id: day) {
            for await _ in await store.updates() {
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

extension DailySummaryView where Accessory == EmptyView {
    public init(day: String, store: TranscriptStore, onSelectPassage: @escaping (String, TimeInterval) -> Void) {
        self.init(day: day, store: store, onSelectPassage: onSelectPassage, accessory: { _ in EmptyView() })
    }
}
