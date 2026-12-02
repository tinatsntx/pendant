import PendantTranscripts
import SwiftUI

public struct TranscriptSearchView: View {
    private enum SearchState {
        case idle, searching, results([TranscriptSearchHit]), failed(String)
    }

    private let store: TranscriptStore
    private let onSelect: (String, TimeInterval) -> Void
    @State private var query = ""
    @State private var state = SearchState.idle

    public init(store: TranscriptStore, onSelect: @escaping (String, TimeInterval) -> Void) {
        self.store = store
        self.onSelect = onSelect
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
                List(hits.indices, id: \.self) { index in
                    let hit = hits[index]
                    Button { onSelect(hit.recordingID, hit.offsetSeconds) } label: {
                        TranscriptRow(offset: hit.offsetSeconds, text: hit.snippet)
                    }
                    .buttonStyle(.plain)
                }
            case .failed(let detail):
                ContentUnavailableView("Search Unavailable", systemImage: "exclamationmark.circle", description: Text(detail))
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
            let results = try await store.search(phrase)
            try Task.checkCancellation()
            state = .results(results)
        } catch is CancellationError {
            return
        } catch {
            if !Task.isCancelled { state = .failed(error.localizedDescription) }
        }
    }
}
