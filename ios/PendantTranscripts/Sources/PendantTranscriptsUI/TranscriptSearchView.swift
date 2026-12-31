import PendantTranscripts
import SwiftUI

/// Phrase search over transcripts. A host can add a toolbar item for the current results, such as a
/// hand-off of the matching passages, with `resultsAccessory`, and open it with words already in the field
/// (`query`, a scheduled prompt no model answered), which the owner can change.
public struct TranscriptSearchView<ResultsAccessory: View>: View {
    private enum SearchState {
        case idle, searching, results([TranscriptSearchHit]), failed(String)
    }

    private let store: TranscriptStore
    private let onSelect: (String, TimeInterval) -> Void
    private let recordingDate: (String) -> Date?
    private let resultsAccessory: (String, [TranscriptSearchHit]) -> ResultsAccessory
    @State private var query = ""
    @State private var state = SearchState.idle

    public init(store: TranscriptStore, query: String = "", onSelect: @escaping (String, TimeInterval) -> Void,
                recordingDate: @escaping (String) -> Date? = { _ in nil },
                @ViewBuilder resultsAccessory: @escaping (String, [TranscriptSearchHit]) -> ResultsAccessory) {
        self.store = store
        self.onSelect = onSelect
        self.recordingDate = recordingDate
        self.resultsAccessory = resultsAccessory
        _query = State(initialValue: query)
    }

    public var body: some View {
        Group {
            switch state {
            case .idle:
                ContentUnavailableView("Search Transcripts", systemImage: "magnifyingglass")
            case .searching:
                ProgressView("Searching")
            case .results(let hits) where hits.isEmpty:
                ContentUnavailableView.search(text: query)
            case .results(let hits):
                // Keep the search index's relevance order. A recording can
                // have several matches, including more than one per passage.
                let groups = Dictionary(grouping: hits, by: \.recordingID)
                let order = hits.map(\.recordingID).reduce(into: [String]()) { ids, id in
                    if !ids.contains(id) { ids.append(id) }
                }
                List {
                    ForEach(order.indices, id: \.self) { position in
                        let id = order[position]
                        let matches = groups[id] ?? []
                        Section {
                            ForEach(matches.indices, id: \.self) { index in
                                let hit = matches[index]
                                Button { onSelect(hit.recordingID, hit.offsetSeconds) } label: {
                                    TranscriptRow(offset: hit.offsetSeconds, text: hit.snippet)
                                }
                                .buttonStyle(.plain)
                            }
                        } header: {
                            if let date = recordingDate(id) {
                                Text(date.formatted(date: .abbreviated, time: .shortened))
                            } else {
                                Text("Recording \(position + 1)")
                            }
                        }
                    }
                }
            case .failed(let detail):
                ContentUnavailableView("Search Unavailable", systemImage: "exclamationmark.circle", description: Text(detail))
            }
        }
        .toolbar {
            if case .results(let hits) = state, !hits.isEmpty {
                ToolbarItem(placement: .primaryAction) { resultsAccessory(query, hits) }
            }
        }
        .searchable(text: $query, prompt: "Search transcripts")
        .task(id: query) { await search(query) }
    }

    private func search(_ phrase: String) async {
        guard !phrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            state = .idle
            return
        }
        state = .searching
        do {
            try await Task.sleep(for: .milliseconds(200))
            for await _ in await store.updates(includeStatus: false) {
                try Task.checkCancellation()
                let results = try await store.search(phrase)
                try Task.checkCancellation()
                state = .results(results)
            }
        } catch is CancellationError {
            return
        } catch {
            if !Task.isCancelled { state = .failed(error.localizedDescription) }
        }
    }
}

extension TranscriptSearchView where ResultsAccessory == EmptyView {
    public init(store: TranscriptStore, query: String = "", onSelect: @escaping (String, TimeInterval) -> Void) {
        self.init(store: store, query: query, onSelect: onSelect, resultsAccessory: { _, _ in EmptyView() })
    }
}
