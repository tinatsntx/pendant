import PendantTranscripts
import SwiftUI

public struct TodayView: View {
    private struct DaySelection: Hashable { let day: String }
    private let store: TranscriptStore
    private let onSelectPassage: (String, TimeInterval) -> Void
    @State private var query = ""
    @State private var days: [String]?
    @State private var problem: String?

    /// Embed in the host's navigation stack. The callback opens the recording at its audio offset.
    public init(store: TranscriptStore, onSelectPassage: @escaping (String, TimeInterval) -> Void) {
        self.store = store
        self.onSelectPassage = onSelectPassage
    }

    public var body: some View {
        Group {
            if let problem {
                ContentUnavailableView("Daily Notes Unavailable", systemImage: "exclamationmark.circle",
                                       description: Text(problem))
            } else if let days, !days.isEmpty {
                List(days, id: \.self) { day in
                    NavigationLink(day, value: DaySelection(day: day))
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
            DailySummaryView(day: selection.day, store: store, onSelectPassage: onSelectPassage)
        }
        .searchable(text: $query, prompt: "Search summaries")
        .task(id: query) {
            let phrase = query.trimmingCharacters(in: .whitespacesAndNewlines)
            for await _ in await store.updates() {
                do {
                    let result: [String]
                    if phrase.isEmpty { result = try await store.daysWithSummaries() }
                    else { result = try await store.searchSummaries(phrase).map(\.day).sorted(by: >) }
                    try Task.checkCancellation()
                    days = result
                    problem = nil
                } catch {
                    if Task.isCancelled { return }
                    problem = error.localizedDescription
                }
            }
        }
    }
}

public struct DailySummaryView: View {
    private let day: String
    private let store: TranscriptStore
    private let onSelectPassage: (String, TimeInterval) -> Void
    @State private var detail: TranscriptDay?
    @State private var problem: String?

    public init(day: String, store: TranscriptStore, onSelectPassage: @escaping (String, TimeInterval) -> Void) {
        self.day = day
        self.store = store
        self.onSelectPassage = onSelectPassage
    }

    public var body: some View {
        Group {
            if let problem {
                ContentUnavailableView("Daily Note Unavailable", systemImage: "exclamationmark.circle",
                                       description: Text(problem))
            } else if let detail {
                List {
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
