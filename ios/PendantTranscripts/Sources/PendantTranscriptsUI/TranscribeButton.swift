import PendantTranscripts
import SwiftUI

public struct TranscribeButton: View {
    private let audioURL: URL?
    private let prepareAudio: () async throws -> URL
    private let recordingID: String
    private let recordingStart: Date
    private let transcriber: any Transcriber
    private let store: TranscriptStore
    private let sourceRevision: RecordingRevision?
    private let wallClockAt: (@Sendable (TimeInterval) -> Date)?
    private let wallClockSpan: DateInterval?
    private let sourceAudio: TranscriptAudioRange?
    /// The pages of the recording's session the listing scan could not read; nil when not known. A
    /// transcript from fewer pages than the saved one is refused unless the read was clean
    /// (`TranscriptStore.save`, `TranscriptSaveRefusal.fullerTranscriptKept`).
    private let unreadablePages: [ClosedRange<UInt32>]?
    private let onSaved: (Transcript) -> Void
    // Archive follow-up still runs when the view disappears during the atomic save.
    private let onCommitted: @MainActor () -> Void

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
        sourceRevision: RecordingRevision? = nil,
        wallClockAt: (@Sendable (TimeInterval) -> Date)? = nil,
        wallClockSpan: DateInterval? = nil,
        sourceAudio: TranscriptAudioRange? = nil,
        unreadablePages: [ClosedRange<UInt32>]? = nil,
        onCommitted: @escaping @MainActor () -> Void = {},
        onSaved: @escaping (Transcript) -> Void
    ) {
        self.audioURL = audioURL
        self.onCommitted = onCommitted
        self.prepareAudio = { audioURL }
        self.recordingID = recordingID
        self.recordingStart = recordingStart
        self.transcriber = transcriber
        self.store = store
        self.sourceRevision = sourceRevision
        self.wallClockAt = wallClockAt
        self.wallClockSpan = wallClockSpan
        self.sourceAudio = sourceAudio
        self.unreadablePages = unreadablePages
        self.onSaved = onSaved
    }

    /// Prepares a local input file only when the user starts transcription.
    public init(
        recordingID: String, recordingStart: Date,
        transcriber: any Transcriber = OnDeviceTranscriber(), store: TranscriptStore,
        sourceRevision: RecordingRevision? = nil,
        wallClockAt: (@Sendable (TimeInterval) -> Date)? = nil,
        wallClockSpan: DateInterval? = nil,
        sourceAudio: TranscriptAudioRange? = nil,
        unreadablePages: [ClosedRange<UInt32>]? = nil,
        onCommitted: @escaping @MainActor () -> Void = {},
        prepareAudio: @escaping () async throws -> URL, onSaved: @escaping (Transcript) -> Void
    ) {
        self.audioURL = nil
        self.onCommitted = onCommitted
        self.prepareAudio = prepareAudio
        self.recordingID = recordingID
        self.recordingStart = recordingStart
        self.transcriber = transcriber
        self.store = store
        self.sourceRevision = sourceRevision
        self.wallClockAt = wallClockAt
        self.wallClockSpan = wallClockSpan
        self.sourceAudio = sourceAudio
        self.unreadablePages = unreadablePages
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
                transcriptionAction
            }
            if let message {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .onDisappear(perform: abandon)
        .onChange(of: recordingID) { abandon() }
        .onChange(of: sourceRevision) { abandon() }
        .onChange(of: audioURL) { abandon() }
    }

    @ViewBuilder private var transcriptionAction: some View {
        #if PENDANT_ALLOW_SPEECH_ASSET_INSTALL
        if #available(iOS 26, macOS 26, *), let local = transcriber as? OnDeviceTranscriber {
            SpeechModelStatusView(locale: local.locale, transcribe: start)
        } else {
            Button("Transcribe", systemImage: "waveform", action: start)
        }
        #else
        Button("Transcribe", systemImage: "waveform", action: start)
        #endif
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
                    let saved = try await store.save(transcript, sourceRevision: sourceRevision, wallClockAt: wallClockAt,
                                                wallClockSpan: wallClockSpan, sourceAudio: sourceAudio,
                                                unreadablePages: unreadablePages)
                    onCommitted()
                    if operation == id { onSaved(saved) }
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
