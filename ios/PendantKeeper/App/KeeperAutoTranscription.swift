import Foundation

@MainActor
enum KeeperChargingRun {
    /// `deferred` names a work error that asks for no wake, as a run refused because free space is
    /// below what transcripts need (`TranscriptSaveRefusal.notEnoughSpace`): another charge could do
    /// nothing until space is freed, and the next sync or charge looks again.
    static func perform(work: () async throws -> Void, needsCharging: () async throws -> Bool,
                        deferred: (any Error) -> Bool = { _ in false },
                        request: () throws -> Void) async throws {
        do { try await work() }
        catch {
            // Retry an inaccessible backlog. Keep the work error if rescheduling also fails.
            if !deferred(error), (try? await needsCharging()) != false {
                do { try request() }
                catch { NSLog("Keeper could not reschedule transcription: %@", error.localizedDescription) }
            }
            throw error
        }
        if try await needsCharging() { try request() }
    }
}

/// Whether the archive just came back from a full disk, so automatic transcription should be
/// scheduled again. "Retry after freeing space" reopens the archive without asking for transcription
/// (`SyncEngine` is unchanged), so the Sync tab asks once `diskFull` clears while unlocked, the same
/// condition the archive-open path uses. Sync, the ACK and storage freeing are untouched.
enum KeeperSpaceRecovery {
    static func reschedules(wasFull: Bool, isFull: Bool, unlocked: Bool) -> Bool {
        wasFull && !isFull && unlocked
    }
}

/// Whether automatic transcription may use a scan the privacy index did not accept because the iPhone
/// was locked, or locked or unlocked, while it ran. `main`'s rule, unchanged: refused only while locked
/// with a page the scan could not read, since closed, protected pages can look like a shorter recording.
/// Such a scan never updates the lists or the privacy index; while locked with every page read, the
/// run goes on as on `main`, so it never asks for another charging wake just for being locked.
enum KeeperTranscriptionScan {
    static func mayTranscribe(locked: Bool, unreadablePage: Bool) -> Bool {
        !(locked && unreadablePage)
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
        // Superseded by an archive change with no newer accepted scan yet: the scan that change
        // schedules does this. Not an error.
        guard let snapshot = try await refresh() else { return }
        try await queue.refresh(Self.inputs(snapshot))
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
        }, needsCharging: { try await queue.needsCharging() },
           deferred: { ($0 as? TranscriptSaveRefusal) == .notEnoughSpace }, request: requestCharging)
    }

    private func process(deadline: Date, expiration: ChargingExpiration) async throws {
        guard let snapshot = try await refresh() else { return }
        // All later input is a local file read. Neither recognition nor summaries
        // enter the archive or an NSFileCoordinator accessor.
        expiration.finishedReadingArchive()
        let recordings = Self.inputs(snapshot)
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

    /// A snapshot from an accepted scan (`KeeperMedia.beginScan`): this scan's, or, when a newer scan got
    /// there first, the newer accepted one. Nil, without an error, when the archive changed while it
    /// ran and no newer scan has been accepted yet (the change schedules one). A scan rejected for the
    /// lock changes neither the lists nor the privacy index, and feeds transcription under `main`'s rule
    /// (`KeeperTranscriptionScan`): it throws only while locked with a page it could not read.
    private func refresh() async throws -> RecordingIndex.Snapshot? {
        let index = media.index
        // Numbered before it reads, so an older scan never publishes over a newer one, and a failed scan
        // leaves the privacy index not current. A cancelled one is abandoned: left unfinished, it
        // changes nothing (`AcceptedScans.abandon`).
        let finish = media.beginScan()
        let snapshot: RecordingIndex.Snapshot
        do {
            snapshot = try await Self.background { try index.refresh() }
            try Task.checkCancellation()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            _ = finish(nil)
            throw error
        }
        switch finish(snapshot) {
        case .accepted: return snapshot
        case .superseded(let newer): return newer
        case .rejected:
            let locked = !UIApplication.shared.isProtectedDataAvailable
            let unreadablePage = snapshot.issues.contains { $0.reason == .unreadablePage }
            guard KeeperTranscriptionScan.mayTranscribe(locked: locked, unreadablePage: unreadablePage) else {
                throw CocoaError(.fileReadNoPermission)
            }
            return snapshot
        }
    }

    /// Each recording of an accepted snapshot, with the pages of its session the scan could not read.
    nonisolated static func inputs(_ snapshot: RecordingIndex.Snapshot) -> [TranscriptionRecording] {
        snapshot.recordings.map { recording in
            input(recording, unreadablePages: snapshot.issues.filter { $0.scope == recording.scope }.map(\.indices))
        }
    }

    /// `unreadablePages`: nil when not known, which keeps a fuller saved transcript.
    nonisolated static func input(_ recording: Recording, unreadablePages: [ClosedRange<UInt32>]? = nil) -> TranscriptionRecording {
        TranscriptionRecording(id: recording.id, start: recording.start, duration: recording.duration,
                               revision: "\(recording.firstIndex):\(recording.lastIndex):\(recording.pageCount)",
                               inICloudDrive: recording.inICloudDrive,
                               wallClockAt: { recording.transcriptDate(at: $0) }, unreadablePages: unreadablePages)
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
