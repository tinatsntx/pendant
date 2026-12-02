#if !SWIFT_PACKAGE
import Foundation
import PendantAudio
import PendantTranscripts
import UIKit

/// Own one instance alongside the shared KeeperMedia for the current archive.
@MainActor
final class KeeperAutoTranscription {
    private let media: KeeperMedia
    private let store: TranscriptStore
    private let queue: AutoTranscriptionQueue
    private let requestCharging: @MainActor () throws -> Void
    private var running = false

    init(media: KeeperMedia, requestCharging: @escaping @MainActor () throws -> Void) throws {
        let store = try media.openTranscriptStore()
        self.media = media
        self.store = store
        self.queue = OnDeviceTranscriber.automaticQueue(store: store)
        self.requestCharging = requestCharging
    }

    /// Call after the archive commits a sync. The owner submits its existing charging request.
    func scheduleIfNeeded() async throws {
        let snapshot = try await refresh()
        let pending = try await queue.refresh(snapshot.recordings.map(Self.input))
        let dirty = try await store.daysNeedingSummary()
        try Task.checkCancellation()
        if pending > 0 || !dirty.isEmpty { try requestCharging() }
    }

    /// Cancel the enclosing task from the BGProcessingTask expiration handler.
    func runCharging(deadline: Date) async throws {
        guard !running else { throw TranscriptionWorkError.alreadyRunning }
        running = true
        defer { running = false }
        do {
            try await withTranscriptionDeadline(deadline) {
                try await self.process(deadline: deadline)
            }
        } catch {
            // An expired or locked run still needs another charging opportunity.
            try requestCharging()
            throw error
        }
    }

    private func process(deadline: Date) async throws {
        let snapshot = try await refresh()
        let recordings = snapshot.recordings.map(Self.input)
        let byID = Dictionary(uniqueKeysWithValues: snapshot.recordings.map { ($0.id, $0) })
        let index = media.index
        let summarizer = DailySummarizer()
        // Finish notes left by an interrupted run before potentially slow recognition.
        try await summarizer.regenerateChangedDays(in: store)
        try await queue.run(recordings, deadline: deadline) { id in
            guard let recording = byID[id] else { throw CocoaError(.fileReadNoSuchFile) }
            return try await Self.background { try index.exportWAV(recording, sampleRate: 16_000) }
        }
        try await summarizer.regenerateChangedDays(in: store)
        let status = try await store.autoTranscriptionStatus()
        let dirty = try await store.daysNeedingSummary()
        if status.queuedCount > 0 || !dirty.isEmpty { try requestCharging() }
    }

    private func refresh() async throws -> RecordingIndex.Snapshot {
        let index = media.index
        let snapshot = try await Self.background { try index.refresh() }
        try Task.checkCancellation()
        // Closed, protected pages can look like a shorter recording while locked.
        if !UIApplication.shared.isProtectedDataAvailable,
           snapshot.issues.contains(where: { $0.reason == .unreadablePage }) {
            throw CocoaError(.fileReadNoPermission)
        }
        media.update(snapshot)
        return snapshot
    }

    nonisolated static func input(_ recording: Recording) -> TranscriptionRecording {
        TranscriptionRecording(id: recording.id, start: recording.start, duration: recording.duration,
                               revision: "\(recording.firstIndex):\(recording.lastIndex):\(recording.pageCount)",
                               wallClockAt: { recording.transcriptDate(at: $0) })
    }

    private nonisolated static func background<T: Sendable>(
        _ operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let worker = Task.detached(priority: .utility, operation: operation)
        return try await withTaskCancellationHandler {
            return try await worker.value
        } onCancel: { worker.cancel() }
    }
}
#endif
