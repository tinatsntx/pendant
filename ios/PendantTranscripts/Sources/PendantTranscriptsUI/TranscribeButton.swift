import PendantTranscripts
import SwiftUI

public struct TranscribeButton: View {
    private let audioURL: URL?
    private let prepareAudio: () async throws -> URL
    private let recordingID: String
    private let recordingStart: Date
    private let transcriber: any Transcriber
    private let store: TranscriptStore
    private let onSaved: (Transcript) -> Void

    @State private var task: Task<Void, Never>?
    @State private var operation: UUID?
    @State private var progress = 0.0
    @State private var preparing = false
    @State private var cancelling = false
    @State private var message: String?

    public init(
        audioURL: URL,
        recordingID: String,
        recordingStart: Date,
        transcriber: any Transcriber = OnDeviceTranscriber(),
        store: TranscriptStore,
        onSaved: @escaping (Transcript) -> Void
    ) {
        self.audioURL = audioURL
        self.prepareAudio = { audioURL }
        self.recordingID = recordingID
        self.recordingStart = recordingStart
        self.transcriber = transcriber
        self.store = store
        self.onSaved = onSaved
    }

    /// Prepares a local input file only when the user starts transcription.
    public init(
        recordingID: String, recordingStart: Date,
        transcriber: any Transcriber = OnDeviceTranscriber(), store: TranscriptStore,
        prepareAudio: @escaping () async throws -> URL, onSaved: @escaping (Transcript) -> Void
    ) {
        self.audioURL = nil
        self.prepareAudio = prepareAudio
        self.recordingID = recordingID
        self.recordingStart = recordingStart
        self.transcriber = transcriber
        self.store = store
        self.onSaved = onSaved
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if task != nil {
                if preparing && !cancelling {
                    ProgressView("Preparing audio…")
                } else {
                    ProgressView(cancelling ? "Cancelling…" : "Transcribing", value: progress)
                }
                Button("Cancel", role: .cancel) {
                    cancelling = true
                    task?.cancel()
                }
                .disabled(cancelling)
            } else {
                Button("Transcribe", systemImage: "waveform", action: start)
            }
            if let message {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .onDisappear(perform: abandon)
        .onChange(of: recordingID) { abandon() }
        .onChange(of: audioURL) { abandon() }
    }

    private func start() {
        let id = UUID()
        operation = id
        progress = 0
        message = nil
        cancelling = false
        preparing = audioURL == nil
        task = Task {
            defer {
                if operation == id {
                    operation = nil
                    task = nil
                    cancelling = false
                }
            }
            do {
                let url = try await prepareAudio()
                try Task.checkCancellation()
                preparing = false
                let result = try await transcriber.transcribe(
                    audioURL: url, recordingID: recordingID, recordingStart: recordingStart
                ) { fraction in
                    Task { @MainActor in
                        guard operation == id, !cancelling, fraction.isFinite else { return }
                        progress = max(progress, min(1, fraction))
                    }
                }
                try Task.checkCancellation()
                switch result {
                case .transcribed(let transcript):
                    try await store.save(transcript)
                    if operation == id { onSaved(transcript) }
                case .unavailable(let reason):
                    message = reason
                }
            } catch is CancellationError {
                return
            } catch {
                if operation == id, !Task.isCancelled { message = error.localizedDescription }
            }
        }
    }

    private func abandon() {
        task?.cancel()
        task = nil
        operation = nil
        message = nil
        cancelling = false
    }
}
