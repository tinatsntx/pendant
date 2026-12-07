import PendantTranscripts
import SwiftUI

public struct AutoTranscriptionStatusView: View {
    private let store: TranscriptStore
    @State private var status: AutoTranscriptionStatus?
    @State private var problem: String?
    @State private var damaged = false

    public init(store: TranscriptStore) { self.store = store }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let problem {
                Label(problem, systemImage: "exclamationmark.circle")
            } else if let status {
                LabeledContent("Queued recordings", value: status.queuedCount.formatted())
                LabeledContent("Last run", value: status.lastRun?.formatted() ?? "Never")
                if let reason = status.engineUnavailableReason {
                    Label(reason, systemImage: "waveform.slash")
                }
                if let failure = status.lastFailure {
                    Label(failure, systemImage: "exclamationmark.circle")
                }
                if damaged {
                    Label(TranscriptDamage.message, systemImage: "exclamationmark.triangle")
                }
            } else {
                ProgressView("Loading transcription status")
            }
        }
        .task {
            for await _ in await store.updates() {
                do {
                    let result = try await store.autoTranscriptionStatus()
                    let rebuildFound = await !store.damagedRecordFiles.isEmpty
                    try Task.checkCancellation()
                    status = result
                    damaged = rebuildFound || result.damagedRecordIDs?.isEmpty == false
                    problem = nil
                } catch {
                    if Task.isCancelled { return }
                    problem = error.localizedDescription
                }
            }
        }
    }
}
