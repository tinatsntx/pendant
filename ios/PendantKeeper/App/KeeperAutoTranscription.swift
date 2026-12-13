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

/// When a charging run should start. While the only transcription work waits on a temporarily
/// unavailable recognizer, the queue names a later start, so the retry is spaced instead of looping
/// (#36). Otherwise the system picks the time.
@MainActor
final class KeeperChargingStart {
    private var start: Date?

    /// Records the queue's next charging run from `next`, and whether a run is needed at all.
    func needsCharging(_ next: () async throws -> Date?) async throws -> Bool {
        // A check that fails leaves no start, so a retry request never carries an older spaced start.
        start = nil
        start = try await next()
        return start != nil
    }

    /// The earliest start for the request the latest check led to, while it is still in the future.
    func earliest(now: Date = Date()) -> Date? {
        start.flatMap { $0 > now ? $0 : nil }
    }

    /// Whether a charging request asking to start at `earliest` (nil: whenever the system allows) is
    /// submitted while another may already be queued with `queuedEarliest`. Submitting the same
    /// identifier replaces the queued request, so a spaced retry gives way to one that may start sooner,
    /// such as new work an engine can serve now. A request that may start at any time is kept.
    static func submits(queued: Bool, queuedEarliest: Date?, earliest: Date?) -> Bool {
        guard queued else { return true }
        guard let queuedEarliest else { return false }
        return earliest.map { $0 < queuedEarliest } ?? true
    }
}

/// The scan automatic transcription works from: always its own, exactly as on `main`.
@MainActor
enum KeeperTranscriptionScan {
    /// `main`'s lock rule: closed, protected pages can look like a shorter recording, so a scan made
    /// while the iPhone is locked that met an unreadable page is not used.
    static func mayTranscribe(locked: Bool, unreadablePage: Bool) -> Bool {
        !(locked && unreadablePage)
    }

    /// `main`'s refresh: scan, apply `main`'s lock rule, and return this scan's own snapshot. `finish` only
    /// tells the privacy index about the scan (`KeeperMedia.beginScan`); its outcome
    /// (accepted, superseded by a newer scan, or rejected) never changes what transcription sees (review
    /// of 7dd4031, Codex finding 1: transcribing from a newer scan let one that could not read a page
    /// replace a complete transcript). A scan that fails, or that the lock rule refuses, is finished as
    /// failed and never published; a cancelled one is abandoned (left unfinished, it changes nothing).
    static func scan<Snapshot: Sendable, Outcome>(
        read: () async throws -> Snapshot, finish: @MainActor (Snapshot?) -> Outcome,
        locked: () -> Bool, unreadablePage: (Snapshot) -> Bool
    ) async throws -> Snapshot {
        let snapshot: Snapshot
        do {
            snapshot = try await read()
            try Task.checkCancellation()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            _ = finish(nil)
            throw error
        }
        guard mayTranscribe(locked: locked(), unreadablePage: unreadablePage(snapshot)) else {
            _ = finish(nil)
            throw CocoaError(.fileReadNoPermission)
        }
        _ = finish(snapshot)
        return snapshot
    }

    /// `main`'s scheduling after a sync: refresh the queue from the scan, then ask for a charging run if
    /// work remains. Every scan that returns schedules, superseded or not (Codex finding 2).
    static func schedule<Snapshot: Sendable>(
        scan: () async throws -> Snapshot, refreshQueue: (Snapshot) async throws -> Void,
        needsCharging: () async throws -> Bool, request: () throws -> Void
    ) async throws {
        let snapshot = try await scan()
        try await refreshQueue(snapshot)
        try Task.checkCancellation()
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
    private let requestCharging: @MainActor (_ earliest: Date?) throws -> Void
    private var running = false
    private let chargingStart = KeeperChargingStart()

    init(media: KeeperMedia, requestCharging: @escaping @MainActor (_ earliest: Date?) throws -> Void) throws {
        let store = try media.openTranscriptStore()
        self.media = media
        self.store = store
        self.queue = OnDeviceTranscriber.automaticQueue(store: store) { TranscriptionLanguageSettings.shared.transcriptionLocale(for: $0) }
        self.requestCharging = requestCharging
    }

    /// Call after the archive commits a sync. The owner submits its existing charging request.
    func scheduleIfNeeded() async throws {
        let queue = queue
        try await KeeperTranscriptionScan.schedule(scan: { try await refresh() },
                                                   refreshQueue: { try await queue.refresh($0.recordings.map(Self.input)) },
                                                   needsCharging: { try await needsCharging() }, request: { try requestChargingRun() })
    }

    private func needsCharging() async throws -> Bool {
        let queue = queue
        return try await chargingStart.needsCharging { try await queue.nextChargingRun() }
    }

    private func requestChargingRun() throws {
        try requestCharging(chargingStart.earliest())
    }

    /// Only while Today is visible. Leave older work to the ordinary charging pass.
    func runRecent() async throws -> String? {
        guard !running else { return "Already processing recordings…" }
        running = true
        defer { running = false }
        let snapshot = try await refresh()
        let inputs = snapshot.recordings.map(Self.input)
        let since = Date().addingTimeInterval(-4 * 3600)
        let pending = try await queue.pending(in: inputs)
        guard pending.contains(where: { $0.source.start.addingTimeInterval($0.source.duration) >= since }) else {
            return nil
        }
        let byID = Dictionary(uniqueKeysWithValues: snapshot.recordings.map { ($0.id, $0) })
        let index = media.index
        try await queue.run(inputs, deadline: Date().addingTimeInterval(8 * 60), recentSince: since) { id in
            try Task.checkCancellation()
            guard let recording = byID[id], !recording.inICloudDrive else { throw CocoaError(.fileReadNoSuchFile) }
            return try await Self.background { try index.exportLocalWAV(recording) }
        }
        if try await needsCharging() { try requestChargingRun() }
        let status = try await store.autoTranscriptionStatus()
        if let reason = status.engineUnavailableReason { return reason }
        if status.lastFailure != nil { return "Some audio needs attention. Open Recordings to retry transcription." }
        return nil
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
        }, needsCharging: { try await needsCharging() }, request: { try requestChargingRun() })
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

    /// This run's own scan, as on `main` (`KeeperTranscriptionScan.scan`), shown in the lists as on `main`
    /// (`KeeperMedia.update`). The privacy index hears of it through `KeeperMedia.beginScan`, which numbers
    /// it before it reads, so an older scan never publishes over a newer one there.
    private func refresh() async throws -> RecordingIndex.Snapshot {
        let index = media.index
        let snapshot = try await KeeperTranscriptionScan.scan(
            read: { try await Self.background { try index.refresh() } }, finish: media.beginScan(),
            locked: { !UIApplication.shared.isProtectedDataAvailable },
            unreadablePage: { $0.issues.contains { $0.reason == .unreadablePage } })
        media.update(snapshot)
        return snapshot
    }

    nonisolated static func input(_ recording: Recording) -> TranscriptionRecording {
        TranscriptionRecording(id: recording.id, start: recording.start, duration: recording.duration,
                               firstPage: recording.firstIndex, lastPage: recording.lastIndex,
                               pageCount: recording.pageCount,
                               inICloudDrive: recording.inICloudDrive,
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
