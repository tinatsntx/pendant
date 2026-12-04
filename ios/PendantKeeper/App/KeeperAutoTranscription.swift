import Foundation

@MainActor
enum KeeperChargingRun {
    static func perform(work: () async throws -> Void, needsCharging: () async throws -> Bool,
                        request: () throws -> Void) async throws {
        do { try await work() }
        catch {
            // Retry an inaccessible backlog. Keep the work error if rescheduling also fails.
            if (try? await needsCharging()) != false {
                do { try request() }
                catch { NSLog("Keeper could not reschedule transcription: %@", error.localizedDescription) }
            }
            throw error
        }
        if try await needsCharging() { try request() }
    }
}

#if !SWIFT_PACKAGE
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
        try await queue.refresh(snapshot.recordings.map(Self.input))
        try Task.checkCancellation()
        if try await queue.needsCharging() { try requestCharging() }
    }

    /// Cancel the enclosing task from the BGProcessingTask expiration handler.
    func runCharging(deadline: Date, expiration: ChargingExpiration) async throws {
        guard !running else { throw TranscriptionWorkError.alreadyRunning }
        running = true
        defer { running = false }
        try await KeeperChargingRun.perform(work: {
            defer { expiration.finishedReadingArchive() }
            try await withTranscriptionDeadline(deadline) {
                try await self.process(deadline: deadline, expiration: expiration)
            }
        }, needsCharging: { try await queue.needsCharging() }, request: requestCharging)
    }

    private func process(deadline: Date, expiration: ChargingExpiration) async throws {
        let snapshot = try await refresh()
        // All later input is a local file read. Neither recognition nor summaries
        // enter the archive or an NSFileCoordinator accessor.
        expiration.finishedReadingArchive()
        let recordings = snapshot.recordings.map(Self.input)
        let byID = Dictionary(uniqueKeysWithValues: snapshot.recordings.map { ($0.id, $0) })
        let index = media.index
        let summarizer = DailySummarizer()
        // Finish notes left by an interrupted run before potentially slow recognition.
        try await summarizer.regenerateChangedDays(in: store)
        try await queue.run(recordings, deadline: deadline) { id in
            guard let recording = byID[id], !recording.inICloudDrive else { throw CocoaError(.fileReadNoSuchFile) }
            return try await Self.background { try index.exportLocalWAV(recording) }
        }
        try await summarizer.regenerateChangedDays(in: store)
    }

    private func refresh() async throws -> RecordingIndex.Snapshot {
        let index = media.index
        // Numbered before it reads, so an older scan never publishes over a newer one, and a failed or
        // cancelled scan leaves the privacy index not current. `finish` also refuses a scan that started
        // or ended locked, or met an unreadable page, for the lists and the privacy index.
        let finish = media.beginScan()
        let snapshot: RecordingIndex.Snapshot
        do {
            snapshot = try await Self.background { try index.refresh() }
            try Task.checkCancellation()
        } catch {
            finish(nil)
            throw error
        }
        // Closed, protected pages can look like a shorter recording while locked.
        if !UIApplication.shared.isProtectedDataAvailable,
           snapshot.issues.contains(where: { $0.reason == .unreadablePage }) {
            finish(nil)
            throw CocoaError(.fileReadNoPermission)
        }
        finish(snapshot)
        return snapshot
    }

    nonisolated static func input(_ recording: Recording) -> TranscriptionRecording {
        TranscriptionRecording(id: recording.id, start: recording.start, duration: recording.duration,
                               revision: "\(recording.firstIndex):\(recording.lastIndex):\(recording.pageCount)",
                               inICloudDrive: recording.inICloudDrive,
                               wallClockAt: { recording.transcriptDate(at: $0) },
                               wallClockSpan: recording.wallClockSpan, sourceAudio: recording.sourceAudio)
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
