import Observation
import Foundation
import PendantCore

@MainActor
protocol SyncTimer: AnyObject { func cancel() }

@MainActor
protocol SyncScheduler: AnyObject {
    var now: Date { get }
    func after(_ seconds: Double, _ action: @escaping @MainActor () -> Void) -> any SyncTimer
}

@MainActor
final class TaskScheduler: SyncScheduler {
    var now: Date { Date() }
    private final class Handle: SyncTimer {
        var item: DispatchWorkItem?
        func cancel() {
            item?.cancel()
            item = nil
        }
    }

    func after(_ seconds: Double, _ action: @escaping @MainActor () -> Void) -> any SyncTimer {
        let handle = Handle()
        let item = DispatchWorkItem { [weak handle] in
            MainActor.assumeIsolated {
                guard handle?.item != nil else { return }
                handle?.item = nil
                action()
            }
        }
        handle.item = item
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, seconds), execute: item)
        return handle
    }
}

/// Pendant Keeper's sync state machine. It keeps Pendant Trial's hardware-validated rules:
/// a correlated status reply with downloads OFF before any batch, a durable journal entry before
/// the batch request, and a correlated OFF reply before the batch gate is cleared.
@MainActor
@Observable
final class SyncEngine {
    enum Phase: Equatable {
        case idle, choosing, finding, connecting, checkingStatus, receiving, stopping
        case stoppingInterrupted, disconnecting, freeing
    }

    enum Purpose: Equatable { case sync, cleanup(thenSync: Bool), freshStatus, reconcile, freeBacklog }

    struct BacklogFreeingProgress: Equatable {
        let freed: Int
        let target: Int
        let percentFree: String

        /// Rounding 95,168 out of 95,232 to 100% made the protected tail
        /// appear to have been erased. Reserve 100 for an empty Pendant.
        static func percent(free: UInt64, total: UInt64) -> String {
            guard total > 0, free <= total else { return "unknown" }
            return AutoSyncScheduler.storagePercent(Double(free) / Double(total))
        }
    }

    struct ExportProgress: Equatable {
        let completed: Int
        let total: Int
        let stage: String
    }

    private final class ExportCancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        private var lastStage = ""
        private var lastPublish = ContinuousClock.now - .seconds(1)

        func cancel() { lock.withLock { cancelled = true } }
        func isCancelled() -> Bool { lock.withLock { cancelled } }

        func shouldPublish(stage: String, completed: Int, total: Int) -> Bool {
            lock.withLock {
                if cancelled { return false }
                let now = ContinuousClock.now
                let changedStage = stage != lastStage
                let finished = total > 0 && completed >= total
                if changedStage || finished || lastPublish.duration(to: now) >= .milliseconds(120) {
                    lastStage = stage
                    lastPublish = now
                    return true
                }
                return false
            }
        }
    }

    private struct AutoFreeSetting: Codable {
        var enabled: Bool
        var retry: AutoFreeRetry?
    }

    /// A reason to reconnect, never permission to clear a page. No plan, token or link survives a lock.
    private struct AutoFreeRetry: Codable {
        let sync: UUID
        let recorder: UUID
        let stop: SyncWindow
        var oldest: UInt32
        // Set only at a fully validated batch STOP. A recent-status shortcut (or a legacy
        // retry hint) must never grant the packetless exception.
        var completedBatch: Bool?

        func limit(for outcome: SyncOutcome?) -> UInt32? {
            guard let outcome, outcome.id == sync, outcome.peripheral == recorder,
                  outcome.hasVerifiedCoverage, outcome.isClean || outcome.confirmedRecordingGrowth == true,
                  let window = outcome.window, window.count > 64, outcome.received == window.count,
                  let stored = window.stored, stop.agreesWithOccupiedSlots,
                  stop.totalPages == window.totalPages, stop.session >= window.session,
                  stop.oldest == window.oldest, stop.count >= window.count,
                  oldest >= window.oldest, oldest <= stored.last - 64 else { return nil }
            return stored.last - 64
        }

        func matches(_ status: StorageFreeingStatus) -> Bool {
            status.scope.device == recorder.uuidString && status.state.session == stop.session &&
                status.state.totalPages == stop.totalPages && status.state.oldest == oldest &&
                status.storedRange.map { $0.upperBound >= (stop.stored?.last ?? UInt32.max) } == true
        }
    }

    private var waitingAutoFree: AutoFreeRetry?
    private var activeAutoFree: AutoFreeRetry?
    private var lockedDuringSync = false
    private var backlogWriteUnconfirmed = false
    var autoFreeWaitingForUnlock: Bool { waitingAutoFree != nil }

    /// Presentation only. A recent Bluetooth contact, even in Listening mode,
    /// isn't evidence of new audio. Avoid carrying a warning to a different device.
    var fullStorageObserved: Date? {
        guard protectedDataAvailable, let recorder = pendant?.id, let state = automation?.state,
              state.storageRecorder == recorder, state.storageFraction == 1 else { return nil }
        return state.storageObserved
    }

    struct Progress: Equatable {
        let window: SyncWindow
        let started: Date
        var firstPage: Date?
        var lastPage: Date?
        var oldestPageReport: OldestPageReport?
        /// Required stored pages covered by a verified archive copy.
        var received = 0
        /// Required stored pages delivered at least once, verified or kept as unverified evidence.
        var delivered = 0
        var newPages = 0
        var replayed = 0
        /// The transfer bar counts distinct, required indices. Keep raw arrival
        /// totals above for diagnostics, the journal and all safety decisions.
        var newInWindow = 0
        var savedInWindow = 0
        var conflicts = 0
        var unverified = 0
        var outsideWindow = 0
        var malformedNotifications = 0
        var oldestExtra: UInt32?
        var newestExtra: UInt32?
        var stopWindow: SyncWindow?
        var backlogStopValidated = false
        /// Consecutive extra pages seen beyond the original bounds. This never increases batch
        /// progress, repairs a gap in the journal or qualifies a storage-freeing request.
        var extraPrefix = 0
        var invalidatedPage = false

        /// Only after every required page passed verification. A STOP can describe a larger range
        /// than START. The former open page and every new sealed page must have arrived too.
        func coversStop(_ stop: SyncWindow, receivedNewest: Bool) -> Bool {
            guard !invalidatedPage, window.agreesWithOccupiedSlots, stop.agreesWithOccupiedSlots,
                  stop.oldest == window.oldest, stop.newest >= window.newest,
                  stop.session == window.session, stop.totalPages == window.totalPages,
                  stop.count >= window.count, received == window.count,
                  outsideWindow == 0 || confirmedRecordingGrowth else { return false }
            if stop.count == window.count { return true }
            guard receivedNewest else { return false }
            return stop.count == Int(window.newest - window.oldest) + 1 + extraPrefix
        }

        // Evaluate after draining the archive queue, including pages that arrived during STOP.
        // The recorder may have started another session while the original range downloaded.
        var confirmedRecordingGrowth: Bool {
            guard let oldestExtra, let newestExtra, let stopWindow,
                  oldestExtra > window.newest, stopWindow.oldest == window.oldest,
                  stopWindow.totalPages == window.totalPages, stopWindow.agreesWithOccupiedSlots,
                  let stored = stopWindow.stored else { return false }
            return newestExtra <= stored.last
        }

        var fraction: Double { window.count == 0 ? 1 : min(1, Double(received) / Double(window.count)) }
        var rate: Double? {
            guard let firstPage, let lastPage, received > 1 else { return nil }
            let elapsed = lastPage.timeIntervalSince(firstPage)
            return elapsed > 0 ? Double(received - 1) / elapsed : nil
        }
        var remainingSeconds: Double? {
            guard let rate, rate > 0 else { return nil }
            return Double(max(0, window.count - received)) / rate
        }

        var transferEstimate: Double? {
            guard !invalidatedPage, received >= 32, received < window.count,
                  let firstPage, let lastPage, lastPage.timeIntervalSince(firstPage) >= 3,
                  let seconds = remainingSeconds, seconds.isFinite, seconds > 0 else { return nil }
            return seconds
        }

        var transferBreakdown: String {
            guard !invalidatedPage else { return "A saved page needs to be checked again." }
            return "\(newInWindow.formatted()) new · \(savedInWindow.formatted()) already saved"
        }
    }

    struct Timing {
        var find: Double = 30
        var choose: Double = 120
        var connect: Double = 25
        var status: Double = 15
        var archiveReadiness: Double = 60
        var firstPage: Double = 30
        var stall: Double = 45
        /// Longer stall tolerance while the iPhone screen is locked and CoreBluetooth background delivery can pause.
        var backgroundStall: Double = 120
        var stop: Double = 10
        var disconnect: Double = 8
        /// The shortest background search worth starting. Less than this says nothing about range and would
        /// spend the recorder's return on a search that expires before it can find the link.
        var minimumSearch: Double = 5
        /// Automatic reconnect/stall retries when a clean manual sync is interrupted unexpectedly.
        var foregroundReconnectRetries: Int = 3
        /// Delay before retrying a manual sync that dropped or stalled cleanly.
        var reconnectDelay: Double = 2
    }

    private(set) var phase = Phase.idle {
        didSet {
            if phase != .idle { cancelDateSlice() }
            notifyKeepScreenAwakeIfNeeded()
        }
    }
    private(set) var message = ""
    private(set) var progress: Progress?
    /// Throttled snapshot of `progress` for SwiftUI views so rapid page ingestion doesn't saturate `.main`.
    private(set) var displayedProgress: Progress?
    private var lastProgressPublish: Date?
    private(set) var candidates: [UUID: String] = [:]
    private(set) var pendant: RememberedPendant?
    struct RecordingObservation {
        let pendantID: UUID
        let mode: TrialStorageSnapshot.RecordingMode
        let observed: Date

        var label: String {
            switch mode {
            case .notRecording: "Not recording"
            case .listening: "Listening"
            case .recording: "Recording"
            }
        }
    }
    private var observedRecording: RecordingObservation?
    var recordingAtCheck: RecordingObservation? {
        observedRecording?.pendantID == pendant?.id ? observedRecording : nil
    }
    private(set) var recoveryNeeded = false
    private var recoveryFailure: String?
    /// The unfinished download whose Pendant the last search or connection request didn't reach. Memory only: after a
    /// relaunch another search has to miss it. Cleared as soon as that Pendant links, also between attempts.
    private var missedDownload: UUID?
    // Remember only the interrupted copy, never a storage operation or permission to delete.
    private var returningBatch: UUID?
    private var recoveryCheck: Date?
    private var retryingReturn = false
    private var usedImmediateResume = false
    private var recoveryExpired = false
    private var standbyGeneration = UUID()
    private var lostTransfer = false
    private(set) var journalProblem: String?
    private(set) var lastOutcome: SyncOutcome?
    var speechDownload: SyncOutcome? {
        guard let lastOutcome, let recorder = pendant?.id, lastOutcome.peripheral == recorder,
              lastOutcome.isClean, let window = lastOutcome.window, window.count > 0,
              lastOutcome.received == window.count else { return nil }
        return lastOutcome
    }
    private(set) var summary = ArchiveSummary()
    private(set) var inspectingCopies = false
    private(set) var lastCopyInspection: Date?
    private var inspectionGeneration = 0
    var interruptedCopies: InterruptedCopyReview? {
        guard protectedDataAvailable, archiveReady, let review = summary.interruptedReview,
              review.recorder == pendant?.id, review.copies.count == summary.recoveredPendingFiles else { return nil }
        return review
    }

    /// Explain the last completed check, never predict the next radio result.
    /// A new selection, a repair or another sync retires this message.
    var lastUnresolvedCopyCheck: Date? {
        guard let review = interruptedCopies, review.unresolvedAfterComparison,
              let last = journal.history.last, last.isClean, last.peripheral == review.recorder,
              last.id == automation?.state.interruptedMismatch else { return nil }
        return last.finished
    }

    /// A refusal of the oldest page is independent of the interrupted-file count.
    /// Bind it to the same saved download even after a status-only wake or relaunch.
    var lastOldestPageStop: AutoSyncScheduler.OldestPageStop? {
        guard protectedDataAvailable, usesBacklogAutoFree, phase == .idle, journal.active == nil,
              let block = automation?.state.oldestPageStop, block.recorder == pendant?.id,
              let last = lastOutcome, block.matches(last), block.issue != nil,
              lastAutoFreeProgress?.sync != last.id, lastConfirmedAutoFree?.sync != last.id else { return nil }
        return block
    }

    var oldestPageNotice: String? {
        guard let stop = lastOldestPageStop, let issue = stop.issue else { return nil }
        return issue.explanation(page: stop.page) + " The Pendant can only clear pages in order. Nothing was cleared."
    }

    /// The last download can predate this version. Review just its first index
    /// locally without connecting, initiating a replay or recording a refusal.
    struct PageReviewTarget: Hashable, Sendable {
        let sync: UUID
        let recorder: UUID
        let page: UInt32
        let session: UInt32
    }

    var pageReviewTarget: PageReviewTarget? {
        guard phase == .idle, journal.active == nil, protectedDataAvailable, archiveReady,
              !exporting, !maintainingStorage, !storagePending, !recoveryNeeded, !ioFaulted,
              usesBacklogAutoFree, !autoFreeWaitingForUnlock, lastOldestPageStop == nil,
              let last = speechDownload, let recorder = last.peripheral, let window = last.window,
              window.count > 64, lastConfirmedAutoFree?.sync != last.id,
              lastAutoFreeProgress?.sync != last.id else { return nil }
        return PageReviewTarget(sync: last.id, recorder: recorder, page: window.oldest,
                                session: last.fullWindowStopSession ?? window.session)
    }

    func reviewSavedPage(_ target: PageReviewTarget) async -> String? {
        guard pageReviewTarget == target, let library else { return nil }
        let generation = inspectionGeneration
        let result: Result<OldestPageIssue?, Error> = await withCheckedContinuation { waiter in
            work.submit({
                try OldestPageIssue.inspect(archive: library.archive, device: target.recorder.uuidString,
                                            epoch: KeeperArchive.epoch, sessionLimit: target.session, index: target.page)
            }) { waiter.resume(returning: $0) }
        }
        guard !Task.isCancelled, self.library === library, generation == inspectionGeneration,
              pageReviewTarget == target else { return nil }
        switch result {
        case .success(let issue?):
            return issue.explanation(page: target.page) + " The Pendant can only clear pages in order."
        case .success(nil):
            return "Keeper found one record for page \(target.page.formatted()) in the last download. Only a fresh storage check can confirm space was freed."
        case .failure:
            return "Keeper couldn’t check the saved index. Keep your recordings and save a backup."
        }
    }

    var copyCheckWithinLimit: Bool {
        (1...InterruptedCopyReview.limit).contains(summary.recoveredPendingFiles)
    }

    // A successful check keeps the recovery files in place. Restore ordinary
    // clock maintenance, but never use this receipt as permission to free space.
    private var confirmedAutoFree: AutoSyncScheduler.AutoFreeConfirmation?
    var lastConfirmedAutoFree: AutoSyncScheduler.AutoFreeConfirmation? {
        guard protectedDataAvailable, let result = confirmedAutoFree ?? automation?.state.lastAutoFree,
              result.recorder == pendant?.id else { return nil }
        return result
    }

    /// A status reply can confirm a smaller advance even if a later write
    /// never receives a reply. Keep this distinct from a successful full run.
    var lastAutoFreeProgress: AutoSyncScheduler.AutoFreeProgress? {
        guard protectedDataAvailable, let result = automation?.state.lastAutoFreeProgress,
              result.recorder == pendant?.id else { return nil }
        return result
    }

    /// Even two syncs within the same minute must be distinguishable.
    /// An older receipt is history, never confirmation of the new download.
    func isEarlierSync(_ id: UUID) -> Bool {
        guard let latest = journal.active?.id ?? lastOutcome?.id else { return false }
        return latest != id
    }

    enum SpaceStep: Equatable {
        case off, downloading, finishing, waitingForUnlock, checking, confirming, paused, keepingTail, unconfirmed

        var title: String {
            switch self {
            case .off: "Auto-free is off"
            case .downloading: "Auto-free waits for the download"
            case .finishing: "Checking that the download is complete"
            case .waitingForUnlock: "Auto-free is waiting for unlock"
            case .checking: "Checking saved pages and Pendant storage"
            case .confirming: "Waiting for the Pendant to confirm space freed"
            case .paused: "Auto-free paused"
            case .keepingTail: "Keeping the newest pages"
            case .unconfirmed: "No space confirmed freed for this sync"
            }
        }

        var detail: String? {
            switch self {
            case .off: "Downloading alone leaves recordings on your Pendant."
            case .downloading, .finishing: "Keeper verifies saved copies before clearing older pages. At least the newest 64 stay on your Pendant."
            case .waitingForUnlock: "Keep your Pendant nearby when you unlock this iPhone."
            case .paused: "Keeper needs a verified download and a fresh Pendant storage check before it can clear space."
            case .keepingTail: "Auto-free leaves at least 64 pages on your Pendant when available."
            case .checking, .confirming, .unconfirmed: nil
            }
        }
    }

    /// Presentation only. Neither a page count nor a completed download is
    /// proof that the Pendant cleared space. Never infer a release from them.
    var spaceStep: SpaceStep? {
        guard pendant != nil else { return nil }
        if autoFreeWaitingForUnlock { return .waitingForUnlock }
        guard protectedDataAvailable else { return nil }
        if isFreeingBacklog, phase != .disconnecting {
            return backlogWriteUnconfirmed ? .confirming : .checking
        }
        guard !storageTrialPassed, trialRecorder == nil, !storagePending else { return nil }
        guard autoFreeAfterSync else { return .off }
        if reconciliationBlocked || summary.hasNonPendingEvidence || journalProblem != nil { return .paused }
        if purpose == .sync, phase == .receiving || phase == .stopping {
            if anomalyReported || sawUnresolvedFragment || batchProblem != nil || suppressStorageWork { return .paused }
            if let window = displayedProgress?.window, window.count <= 64 { return .keepingTail }
            return phase == .receiving ? .downloading : .finishing
        }
        guard phase == .idle else { return nil }
        if recoveryNeeded || ioFaulted || diskFull || lastUnresolvedCopyCheck != nil || lastOldestPageStop != nil ||
            interruptedCopies?.requiresLocalRepair == true { return .paused }
        guard let last = lastOutcome, last.peripheral == pendant?.id else { return nil }
        if lastAutoFreeProgress?.sync == last.id { return nil }
        if lastConfirmedAutoFree?.sync == last.id { return nil }
        if last.result == .complete, let window = last.window, window.count <= 64 { return .keepingTail }
        return .unconfirmed
    }

    var lastAutoFreeKeptTail: Bool {
        guard let result = lastConfirmedAutoFree, result.sync == lastOutcome?.id,
              result.remaining == 64, result.verifiedFiles > 0,
              !summary.hasNonPendingEvidence, let review = interruptedCopies else { return false }
        return review.matchesAll && review.copies.count == result.verifiedFiles
    }

    var offerVerificationSync: Bool {
        syncToVerifyCopies && !lastAutoFreeKeptTail && copyCheckWithinLimit && lastUnresolvedCopyCheck == nil &&
            lastOldestPageStop?.issue?.repeatedDownloadCannotResolve != true &&
            interruptedCopies?.requiresLocalRepair != true
    }

    /// A direct local recheck is safe even during a long replay. Use the capture queue,
    /// without scheduling a sync, changing settings, or starting a maintenance job.
    func inspectInterruptedCopies() {
        guard !inspectingCopies, protectedDataAvailable, archiveReady, let library,
              let recorder = pendant?.id, copyCheckWithinLimit else { return }
        inspectingCopies = true
        let generation = inspectionGeneration
        work.submit({ try KeeperFreeing.inspectCopies(archive: library.archive, recorder: recorder) }) { [weak self] result in
            guard let self else { return }
            self.inspectingCopies = false
            guard self.library === library, self.pendant?.id == recorder, self.protectedDataAvailable,
                  generation == self.inspectionGeneration else { return }
            self.summary.interruptedReview = try? result.get()
            self.lastCopyInspection = self.interruptedCopies == nil ? nil : self.now()
        }
    }
    private(set) var exportMessage: String?

    private(set) var library: KeeperArchive?
    private(set) var storage: KeeperStorageOffload?
    private(set) var storageRevision = 0
    private(set) var maintenanceProblem: String?
    private(set) var maintenanceOutcome: KeeperMaintenanceOutcome?
    private(set) var maintenanceMessage: String?
    private(set) var clearingReviewEvidence = false
    private(set) var reviewEvidenceMessage: String?
    private var maintenanceDue = false
    private var maintenanceProgress: Foundation.Progress? { didSet { notifyKeepScreenAwakeIfNeeded() } }
    private var maintenanceWaiters: [CheckedContinuation<Bool, Never>] = []
    private var activeFreeingJobs = 0
    var maintainingStorage: Bool { maintenanceProgress != nil }
    private(set) var libraryProblem: String?
    private(set) var diskFull = false
    private(set) var ioFaulted = false
    private(set) var archiveProtectionReason: String?
    var archiveStoppedForProtection: Bool { archiveProtectionReason != nil }
    private(set) var archivePausedUnlocked = false
    private(set) var lastFaultDetail: String?
    private(set) var recoveringArchive = false { didSet { notifyKeepScreenAwakeIfNeeded() } }
    private(set) var outstanding: [OutstandingWindow] = []
    private(set) var exporting = false { didSet { notifyKeepScreenAwakeIfNeeded() } }
    private(set) var exportProgress: ExportProgress?
    private var exportCancel: ExportCancellation?
    private var lastReconciledGeneration: UInt64?
    private var lastReconciledOutstanding: [OutstandingWindow] = []
    /// A stopped record found during an export: retired when the export ends, and no batch starts before then.
    private var retirementWaitsForExport: Bool { exporting && journal.active?.batchMayBeActive == false }
    /// The owner's Sync now, kept while a stopped record waits for the export to end. Spent only when its attempt
    /// starts; dropped when the owner leaves Keeper, since nothing they asked for in the foreground starts later.
    private var syncAfterExport = false
    private(set) var archiveReady = false
    private(set) var protectedDataAvailable: Bool
    private var lockedCaptureReady = false
    private var waitForUnlock = false
    private(set) var archiveOpening = false { didSet { notifyKeepScreenAwakeIfNeeded() } }
    private var openingGeneration = 0
    // Keep every slice for diagnostics. Only the progress screen needs the counts.
    @ObservationIgnored private(set) var recordingDates = (done: 0, total: 0, complete: false)
    private(set) var recordingDatesComplete = false
    private(set) var displayedRecordingDates = (done: 0, total: 0)
    private var lastDatePublish: Date?
    private(set) var recordingUpdateError: String?
    private(set) var lastRecordingUpdateError: String?
    private var dateSlice: Foundation.Progress?
    private var datesSuspended = false

    var showsRecordingUpdate: Bool {
        !recordingDatesComplete && library != nil && (archiveReady || !protectedDataAvailable)
    }

    var recordingUpdatePause: String? {
        if recordingDatesComplete { return nil }
        if !protectedDataAvailable { return "Unlock this iPhone to continue." }
        if datesSuspended { return "Waiting for Keeper to return to the foreground." }
        if !archiveReady || archiveOpening { return "Waiting for the archive to open." }
        if let recordingUpdateError { return recordingUpdateError }
        if phase != .idle || activeFreeingJobs > 0 { return "Waiting for sync or Pendant storage work to finish." }
        if exporting { return "Waiting for export to finish." }
        return nil
    }
    var onKeepScreenAwakeChanged: (@MainActor (Bool) -> Void)?
    var shouldKeepScreenAwake: Bool {
        phase != .idle || archiveOpening || recoveringArchive || exporting || maintainingStorage
    }
    private var lastKeepScreenAwake = false
    private var archiveWaiters: [UUID: AsyncStream<Result<KeeperArchive, Error>>.Continuation] = [:]
    var makeFreeing: (@MainActor (KeeperArchive, @escaping (String) -> Void) throws -> KeeperFreeing)?
    private var freeing: KeeperFreeing?
    private var freeingAvailable = false
    private var batch: StorageFreeingBatch?
    private var stoppedWitness: StorageFreeingBatch?
    private var reserved: KeeperFreeingConnection?
    private var freeingJob: Task<Void, Never>?
    private var trialRecorder: UUID?
    private var batchProblem: String?
    private var suppressStorageWork = false
    /// `storageAnomaly` already ran this attempt. Only this gates the one-shot anomaly reports; `suppressStorageWork`
    /// (this attempt cannot be used for freeing) never silences them.
    private var anomalyReported = false
    /// This attempt's reassembler held a message that did not complete through the normal path: one discarded (at
    /// START, at STOP, at the early-traffic limit, at the end of the attempt or by a closed link) or found still open
    /// at a storage-freeing decision. Set together with a storage anomaly; every commit point refuses while it is set.
    private var sawUnresolvedFragment = false
    private var foreground = false
    private var reconciliationRequested = false
    /// The owner asked for the pending storage request to be checked. A real fault's backoff does not hold that.
    private var ownerRequestedReconciliation = false
    private var nextReconciliation: Date?
    private var qualifiedStorageDevice: String?
    var storageTrialPassed: Bool {
        guard let pendant, !storageLockOutstanding else { return false }
        return qualifiedStorageDevice == pendant.id.uuidString
    }
    private(set) var storagePending = false
    private(set) var ownerWantsStorageFreeing = false
    private(set) var autoFreeAfterSync = false
    private(set) var storageFreeingNotice: String?
    /// Keep the original coordinator notice in Diagnostics. A supervised trial
    /// cannot resolve a failed verification in the separate Auto-free path.
    var storageNoticeForDisplay: String? {
        if let oldestPageNotice, storageFreeingNotice == nil { return oldestPageNotice }
        guard let notice = storageFreeingNotice, !notice.isEmpty else { return nil }
        guard usesBacklogAutoFree, !storagePending, !storageTrialStarted,
              notice.contains("Run the first storage-free trial again") else { return notice }
        if reconciliationBlocked {
            return "Auto-free is paused. Keeper couldn’t finish updating the storage journal. Unlock this iPhone and check Archive."
        }
        if phase == .receiving && !sawUnresolvedFragment && !anomalyReported { return nil }
        return "Keeper needs a complete, verified sync and a fresh Pendant check before Auto-free can clear space."
    }

    /// The first received envelope can explain a likely stop before a long
    /// transfer finishes. It cannot decide eligibility or stop the download.
    var currentFormatWarning: String? {
        guard protectedDataAvailable, phase == .receiving, purpose == .sync, usesBacklogAutoFree,
              let current = displayedProgress, current.window.count > 64,
              let report = current.oldestPageReport else { return nil }
        if report.encryptedAudio {
            return "The oldest page includes encrypted audio. Keeper can save the download, but Auto-free can’t clear that page."
        }
        if report.layout != nil && !report.deviceReport {
            return "Keeper can’t verify the format of the oldest page. The download can continue, but Auto-free may stay paused."
        }
        return nil
    }

    var verificationDownloadMessage: String? {
        guard phase == .receiving, purpose == .sync, usesBacklogAutoFree,
              let window = displayedProgress?.window, window.count > 64 else { return nil }
        if anomalyReported || sawUnresolvedFragment || batchProblem != nil || reconciliationBlocked {
            return "Keeper can still save pages, but this transfer can’t be used to free space."
        }
        if summary.hasNonPendingEvidence { return autoFreeEvidenceNotice }
        if let warning = currentFormatWarning { return warning }
        guard summary.recoveredPendingFiles > 0 || window.freePages == 0 else { return nil }
        return "Keeper is checking the pages against this download. Auto-free also needs a fresh Pendant storage check. It keeps the newest 64 pages."
    }
    // Replay at most once per recently verified window for pending evidence.
    // A failed check must not start the entire download again on every wake.
    private var pendingCheckSync: UUID?
    private(set) var backlogFreeingProgress: BacklogFreeingProgress?
    private var backlogSessionFreed = 0
    private var backlogSessionTarget: Int?
    private var backlogInitialOldest: UInt32?
    private var backlogMaxChunk: UInt32 = 256
    private var backlogZeroProgressRetries = 0
    private var backlogTotalRetries = 0
    private var backlogUserCancelled = false
    private var backlogProgressThisConnection = false
    private var backlogAutomatic = false
    private var pendingAutoBacklogFree = false
    private var autoBacklogFreePrefix: String?
    var storageFreeingAlert: String?
    /// Storage freeing is in use once a supervised trial passed or was started in this session, a storage-free
    /// request awaits its status check, or any recorder confirmed an earlier one (app-wide, not only the selected
    /// recorder). The automatic preference alone
    /// does not count: it defaults to on and frees nothing before a trial passes. Until then its locks and
    /// rejections are recorded in Diagnostics and Archive → Pendant storage without an alert.
    var storageFreeingInUse: Bool {
        storageTrialPassed || storageTrialStarted || trialRecorder != nil || storagePending || freeing?.hasConfirmedFrees == true
    }
    /// The owner started a supervised trial in this session. Kept after the attempt ends, so a lock that the
    /// trial's own failure reports afterwards still alerts.
    private var storageTrialStarted = false
    /// Refused status replies and quiet storage-freeing notices, mirrored from `diagnosticsStore` for the views.
    private(set) var diagnostics = KeeperDiagnostics()
    private let diagnosticsStore: KeeperDiagnosticsStore
    var diagnosticsURL: URL { diagnosticsStore.file }
    /// Mirrors `diagnosticsStore.problem` on the main actor; updated when a background diagnostics write completes.
    private(set) var diagnosticsProblem: String?
    var canStartStorageTrial: Bool {
        foreground && freeingAvailable && !storageLockOutstanding && freeing?.faulted != true && !storageTrialPassed && pendant != nil &&
            !isBusy && !recoveryNeeded &&
            !storagePending && !exporting && protectedDataAvailable && canSync
    }
    var canFreeArchivedBacklog: Bool {
        foreground && archiveReady && protectedDataAvailable && pendant != nil &&
            !isBusy && !recoveryNeeded && !storagePending && !exporting &&
            !maintainingStorage && journalProblem == nil && libraryProblem == nil &&
            summary.pages > 64 && !summary.hasEvidence
    }

    // Manual freeing cannot supply a completed download's witnesses. Show the
    // existing sync path instead of connecting just to cancel at reservation.
    var syncToVerifyCopies: Bool {
        usesBacklogAutoFree && summary.recoveredPendingFiles > 0 && !summary.hasNonPendingEvidence &&
            !storagePending && !recoveryNeeded && !autoFreeWaitingForUnlock
    }

    var manualFreeBlock: String? {
        guard summary.hasEvidence else { return nil }
        if summary.hasNonPendingEvidence {
            return "Freeing space is paused. Check Archive › Review skipped files for unverified or conflicting files."
        }
        let pending = summary.recoveredPendingFiles
        if syncToVerifyCopies {
            if lastAutoFreeKeptTail {
                return "Auto-free verified the files and left the newest 64 pages on the Pendant. Keeper preserves the interrupted saves on this iPhone."
            }
            if let review = interruptedCopies {
                return review.title + ". " + review.explanation
            }
            return "\(pending.formatted()) pending archive \(pending == 1 ? "file needs" : "files need") verification. "
                + "Keep this iPhone unlocked through a full sync. Auto-free checks for identical copies and keeps the newest 64 pages."
        }
        if autoFreeWaitingForUnlock { return "Unlock this iPhone near the Pendant to retry verification." }
        let reason = "Manual freeing is unavailable with \(pending.formatted()) pending archive \(pending == 1 ? "file" : "files")."
        if !autoFreeAfterSync && !storageTrialPassed {
            return reason + " Auto-free can check for identical copies after a complete sync. It is currently off."
        }
        return reason + " Open Check saved copies on the Pendant tab."
    }
    // An ordinary download can still opt out before the STOP reply chooses
    // storage work. Do not interrupt a trial, reconciliation or reserved link.
    private var canOptOutDuringDownload: Bool {
        phase == .receiving && purpose == .sync && usesBacklogAutoFree &&
            reserved == nil && activeFreeingJobs == 0 && !storagePending &&
            !backlogAutomatic && protectedDataAvailable
    }
    var canToggleAutoFreeAfterSync: Bool {
        guard !maintainingStorage, !exporting, journalProblem == nil else { return false }
        if isBusy { return canOptOutDuringDownload }
        if autoFreeAfterSync { return true }
        return pendant != nil && archiveReady && protectedDataAvailable && libraryProblem == nil && !recoveryNeeded && !storagePending
    }
    private var usesBacklogAutoFree: Bool {
        autoFreeAfterSync && trialRecorder == nil && !storageTrialPassed
    }
    var isFreeingBacklog: Bool {
        purpose == .freeBacklog && phase != .idle
    }
    var onArchiveNeedsScheduling: (@MainActor (KeeperArchive) -> Void)?
    /// A scheduling hint only. A locked sync can ask iOS for a later speech pass
    /// without opening protected files or waiting for Today to be visible.
    var onNewAudioArchived: (@MainActor () -> Void)?
    /// Whether to leave the Pendant's clock as it is instead of setting it to this time. Answers at once, from memory.
    var leavesPendantClock: (@MainActor (Date) -> Bool)?
    let automation: AutoSyncScheduler?
    private var attempt: SyncOrigin?
    private var checkedSnapshot: TrialStorageSnapshot?
    private var verified = false
    private var skippedRecent = false
    /// Volatile, status-only optimization for recurring automatic checks. Never authorizes freeing.
    /// Manual sync can always request a full replay, including for a missing local file.
    private struct CoveredDownload {
        let recorder: UUID
        let window: SyncWindow
        let finished: Date
        let archiveGeneration: UInt64
    }
    private var coveredDownload: CoveredDownload?
    private var completedWithGrowth = false
    /// This attempt gave up before the recorder's physical link: out of range, not a failure.
    private enum OutOfRange { case timedOut, expired }
    private var outOfRange: OutOfRange?
    /// The radio confirmed the physical connection. A later timeout is a real failure.
    private var linked = false { didSet { if linked { missedDownload = nil } } }
    /// Unresolved pairing problems, by recorder. Display only: nothing decides when to connect, wait or retry from these.
    private var pairingTroubles: [UUID: KeeperPairingTrouble] = [:]
    private var requestedCharging = false
    private var autoTimer: (any SyncTimer)?
    private var lastCancellation: Date?
    /// Wakes that could not start an attempt yet. Each is kept on its own until a search is dispatched or a
    /// verified check satisfies it, so one wake's expiry cannot erase another's.
    private var pendingWakes: Set<AutoSyncScheduler.Trigger> = []
    private var refreshCompletion: ((Bool) -> Void)?
    private var refreshOwner: UUID?
    private let openArchive: (@Sendable (Bool) throws -> KeeperArchive)?
    /// Removes the owner permit without an open archive or a coordinator (Core's `revokePermit(in:)`), so the
    /// unverified-batch hold can fail closed on a cold launch. Without it, only an open archive can.
    private let revokePermit: (@MainActor () throws -> Void)?
    private let work: any ArchiveWork
    private var historyCheck: HistoryCheck?
    private let background: (any KeeperBackgroundTask)?
    private var connection = UUID()
    private var clockAttempt: UUID?
    private var localClockHint: AutoSyncScheduler.ClockHint?
    private var clockRequest: UInt32?
    private var clockWritten = false
    private var clockRetryPending = false
    private var afterClock: (() -> Void)?
    private var skipClock = false
    private let radio: any KeeperRadio
    private let store: SyncJournalStore
    private let scheduler: any SyncScheduler
    private func now() -> Date { scheduler.now }
    let timing: Timing

    private var purpose = Purpose.sync
    private var target: UUID?
    private var timer: (any SyncTimer)?
    private var backgroundDeadline: (any SyncTimer)?
    private var radioClosed = true
    private var preflightRequest: UInt32?
    private var stopStatusRequest: UInt32?
    private var statusRejection = ""
    /// Diagnostics only: replies during preflight or STOP that the check never even looks at, recorded at most
    /// a few times per attempt so a stream of pages cannot push out the useful entries.
    private var unexaminedRepliesRecorded = 0
    /// The latest refused stop or fresh-status reply, appended to the matching timeout message.
    private var stopRejection = ""
    private var stopReason: String?
    /// Recovery from downloads left on with no Keeper batch journaled, such as by another app or an earlier
    /// session. `stopSent` waits for the STOP write; `awaitingOff` holds the status request sent after it;
    /// `offConfirmed` is the interval after a confirmed OFF until the batch is journaled, including the
    /// asynchronous archive-readiness check. While any of them is set, nothing that arrives is captured or persisted.
    private enum DownloadsOnRecovery: Equatable { case stopSent, awaitingOff(UInt32), offConfirmed }
    private var downloadsOnRecovery: DownloadsOnRecovery?
    /// At most one recovery STOP per sync attempt; reset only when the attempt ends. It is separate from the normal
    /// STOP that ends a journaled Keeper batch, which this flag never counts or limits. A successful recovery
    /// therefore writes two STOPs in one attempt: the recovery STOP, then the batch's own STOP.
    private var downloadsOnStopUsed = false
    /// The batch of this attempt whose START the Pendant acknowledged, kept after its journal entry completes so the
    /// storage-freeing session that follows it still counts as its traffic. Cleared when the attempt ends.
    private var confirmedBatch: UUID?
    /// The one rule for persisting anything that arrives on the radio: archiving or preserving pages, unverified
    /// evidence, quiescent-delivery evidence, finishing the batch observation and opening a storage-freeing
    /// reservation, and stop-status anomalies. True only when the current journaled batch's START write completed
    /// successfully, as recorded durably on its journal entry, or, once that entry has completed, for the rest of the
    /// same attempt. A cleanup connection for a batch whose START was never confirmed keeps refusing, and so does
    /// everything before a batch: preflight, recovery from downloads left on, and a storage check with no batch.
    private var mayPersistBatchTraffic: Bool {
        if let record = journal.active { return record.startConfirmed == true }
        return confirmedBatch != nil
    }
    /// START was submitted and its write response has not arrived. ATT lets notifications arrive before the response
    /// (Core spec Vol 3 Part F §3.3.2), so they are held in `earlyTraffic` instead of being dropped or persisted.
    private var startResponsePending = false
    private struct EnvelopeEvidence {
        let index: UInt32
        let detail: String
    }
    private struct HeldTraffic {
        let event: KeeperRadioEvent
        let receivedAt: Date
        var evidence: EnvelopeEvidence?
    }
    /// Messages received while `startResponsePending`, in arrival order, in memory only. After `confirmStart` has
    /// journaled the confirmation they are replayed through `receive`. A write error, STOP, disconnect or the end of
    /// the attempt discards them without capture.
    private var earlyTraffic: [HeldTraffic] = []
    private var earlyTrafficBytes = 0
    /// True only while `confirmStart` replays `earlyTraffic`. Every held fragment error was already reported.
    private var replayingHeldTraffic = false
    /// The held messages examined on arrival (`examineEarly`) by the batch's rules, on a copy of the batch: among them,
    /// two held copies of one page that differ.
    private var earlyProbe: StorageFreeingBatch?
    /// The confirmed batch whose hold this process may still release (`verifyHeld`): its START was confirmed while
    /// messages were held or multipart messages were unfinished (`awaiting`, their group indices). The release is
    /// queued behind the archive results once the replay is done and none of those messages is still unfinished, on
    /// the connection that confirmed START. Any archive failure, skipped capture or link loss while the gate is set
    /// marks it failed for good: the hold then stays and is settled as a lock. Only this process's own release can
    /// be waited for.
    private struct HoldRelease {
        let id: UUID
        let generation: UUID
        let awaiting: Set<UInt32>
        var failure: String?
        var queued = false
    }
    private var holdRelease: HoldRelease?
    /// A storage-freeing lock that neither reached the journal nor removed the permit: an anomaly found with no
    /// coordinator, or a hold whose lock could not be written at launch. Until it is durable, no gate clears and no
    /// record retires (`settleHold`). Its incident names it for the coordinator, which records it once.
    private struct UnappliedLock { let reason: String; let incident: UUID }
    private var unappliedStorageLock: UnappliedLock?
    /// The stopped record could not be retired: syncing waits behind Retry, as it does for an unreadable journal.
    private var retirementBlocked = false
    /// Raw GATT notifications (`KeeperRadioEvent.notified`) while `startResponsePending`, counted before reassembly,
    /// so fragments of messages that never complete count as well.
    private var earlyNotifications = (count: 0, bytes: 0)
    /// Memory limits, applied to the raw notifications and, separately, to the held messages. Together they bound what
    /// is held unexamined, partial messages included, to about 1 MiB; 512 KiB is 1024 notifications of 512 bytes, just
    /// under the ATT maximum. Not a timing guarantee: ATT bounds the write response only by its 30-second transaction
    /// timeout. As an estimate, 1024 notifications last about a second at the fastest iOS link and several seconds at
    /// ordinary intervals; the Pendant's real rate is unmeasured. Exceeding either stops the batch, unconfirmed, keeps
    /// nothing, and disqualifies it from storage freeing; its pages stay on the Pendant for the next sync.
    static let earlyTrafficLimit = (notifications: 1024, bytes: 512 << 10)
    static let earlyTrafficOverflow = "The Pendant sent more than Keeper holds before it confirmed the download request. "
        + "Nothing from this batch is kept and storage freeing will not use it. Tap Sync now to try again."
    /// The batch stopped because every required index arrived but some only as unverified evidence.
    /// A valid copy arriving before OFF supersedes that evidence when the sync finishes.
    private var stoppedForUnverified = false
    private var receivedIndices = Set<UInt32>()
    /// Every in-window index the Pendant delivered, including pages kept only as evidence.
    private var deliveredIndices = Set<UInt32>()
    private var afterDisconnect: (() -> Void)?
    /// `afterDisconnect` is the automatic cleanup reconnect. `end` never replaces it.
    private var cleanupScheduled = false
    private var automaticCleanupUsed = false
    /// Disconnect detail carried into automatic cleanup so the retired outcome and status message keep it.
    private var lastInterruptionDetail: String?
    /// Remaining automatic reconnect/stall retries for an active manual sync.
    private var manualReconnectRetries = 0
    private var activeManualRetryLabel: String?
    private var retryAfterStall = false
    private var launched = false
    private var archiveChanged = false
    private var endingBatch: UUID?

    static let idleHint = "Close the Limitless app, keep the Pendant near this iPhone, then tap Sync now."
    private static let recoveryHint = "The last sync was interrupted. Keep your Pendant nearby and tap “Stop interrupted sync”."
    static let notInRange = "Pendant not in range. Automatic sync resumes when it reconnects."

    /// A status whose occupied-slot count fits neither the open nor the inclusive reading of its bounds.
    /// Such a sync never counts as complete or empty, so it cannot qualify or advance automatic sync.
    /// An automatic attempt counts it as an ordinary failure: the exponential backoff spares the battery while
    /// the contradiction lasts, and the failures alert after four in a row tells the owner automatic sync is
    /// not verifying anything. One transient contradiction costs a five-minute retry and no alert.
    static func contradictoryStatus(oldest: Int64, newest: Int64, occupied: UInt64) -> String {
        "The Pendant reported pages \(oldest)–\(newest) with \(occupied.formatted()) occupied "
            + (occupied == 1 ? "slot" : "slots") + ". Those don't agree, so this sync can't be confirmed complete."
    }

    static func unverifiedDelivery(_ kept: Int) -> String {
        "The Pendant sent every page, but \(kept.formatted()) could not be verified. "
            + "Their bytes are kept for review; tap Sync now to try again."
    }

    init(radio: any KeeperRadio, store: SyncJournalStore, library: KeeperArchive?, libraryProblem: String? = nil,
         work: any ArchiveWork = SerialArchiveWork(), protectedDataAvailable: Bool = true,
         openArchive: (@Sendable (Bool) throws -> KeeperArchive)? = nil, background: (any KeeperBackgroundTask)? = nil,
         scheduler: any SyncScheduler = TaskScheduler(), timing: Timing = Timing(), automation: AutoSyncScheduler? = nil,
         diagnosticsWork: (any ArchiveWork)? = nil, revokePermit: (@MainActor () throws -> Void)? = nil) {
        self.revokePermit = revokePermit
        self.automation = automation
        self.work = work
        self.protectedDataAvailable = protectedDataAvailable
        self.openArchive = openArchive
        self.background = background
        self.radio = radio
        self.store = store
        self.library = library
        self.storage = library.map(KeeperStorageOffload.init(library:))
        self.libraryProblem = libraryProblem
        self.scheduler = scheduler
        self.timing = timing
        // Diagnostics are written on their own queue, off the main actor and apart from archive work.
        diagnosticsStore = diagnosticsWork.map {
            KeeperDiagnosticsStore(directory: store.directory, policy: store.policy, now: { scheduler.now }, work: $0)
        } ?? KeeperDiagnosticsStore(directory: store.directory, policy: store.policy, now: { scheduler.now })
        diagnosticsStore.load()
        diagnostics = diagnosticsStore.diagnostics
        diagnosticsProblem = diagnosticsStore.problem
        loadAutoFreeSetting()
        reloadJournal()
        refreshSummary()
        diagnosticsStore.onProblemChange = { [weak self] problem in self?.diagnosticsProblem = problem }
    }

    var journal: SyncJournal { store.journal }
    var journalURL: URL { store.file }
    var isBusy: Bool { phase != .idle }
    /// Bluetooth reads, maintenance and automatic notes require an idle link.
    var linkReadsAllowed: Bool { phase == .idle && activeFreeingJobs == 0 && !maintainingStorage }

    /// A confirmed batch can spend hours proving that a full Pendant still holds
    /// the same recordings. The speech writer only needs immutable local pages.
    /// Do not open the Bluetooth gate, accept an unconfirmed START, or use the
    /// exception during a trial, a repair, a storage operation or a changing scan.
    private var savedAudioReplayBatch: UUID?
    var localSpeechDuringReplay: Bool {
        phase == .receiving && savedAudioReplayBatch != nil && purpose == .sync && !archiveChanged &&
        activeFreeingJobs == 0 && reserved == nil && !maintainingStorage && !exporting &&
        !storagePending && trialRecorder == nil && !sawUnresolvedFragment && !anomalyReported &&
        batchProblem == nil && !startResponsePending && confirmedBatch == savedAudioReplayBatch &&
        confirmedBatch == journal.active?.id && mayPersistBatchTraffic &&
        archiveReady && protectedDataAvailable && !ioFaulted && !diskFull
    }
    /// Only the visible Pendant card uses this permission. Wait for both the START confirmation
    /// and an archived page before sampling. Recheck even for follow-up discovery callbacks.
    var pendantLinkAccess: PendantLinkAccess {
        guard foreground, protectedDataAvailable, activeFreeingJobs == 0, !maintainingStorage else { return .blocked }
        if phase == .idle { return .standby }
        guard phase == .receiving, purpose == .sync, let target, target == pendant?.id,
              !startResponsePending, let confirmedBatch, confirmedBatch == journal.active?.id,
              journal.active?.startConfirmed == true, holdRelease == nil, !sawUnresolvedFragment,
              trialRecorder == nil, reserved == nil, !storagePending, (progress?.received ?? 0) > 0
        else { return .blocked }
        return .receiving(recorder: target, generation: connection)
    }
    var canSync: Bool {
        phase == .idle && activeFreeingJobs == 0 && !maintainingStorage && journalProblem == nil &&
            (recoveryNeeded || (archiveReady && protectedDataAvailable))
    }

    var archiveSetupMessage: String? {
        if !protectedDataAvailable { return "Unlock the iPhone to open the recording archive." }
        if recoveringArchive { return "Recovering recording archive…" }
        if archiveOpening {
            return library == nil ? "Opening the recording archive…" : "Preparing archive files and backup settings…"
        }
        if let archiveProtectionReason { return archiveProtectionReason }
        if diskFull { return "Free space on this iPhone, then retry opening the archive." }
        if ioFaulted { return "The archive stopped after a storage error." }
        if archivePausedUnlocked { return "Archive paused." }
        if !archiveReady && summary.state == String(describing: ArchiveState.ready) {
            return "Checking the recording archive…"
        }
        return nil
    }

    var syncStatusMessage: String {
        guard phase == .idle, !canSync, journalProblem == nil else { return message }
        if maintainingStorage { return "Finishing iPhone storage maintenance before syncing…" }
        if activeFreeingJobs > 0 { return "Finishing the previous storage check before syncing…" }
        return libraryProblem ?? archiveSetupMessage ?? summary.state
    }

    /// Shown even if the transfer began on another tab. Never put raw Bluetooth
    /// diagnostics, journal paths or a stale tap instruction in the Today footer.
    var syncInterruptionNotice: String? {
        if phase != .idle {
            if interruptedSyncMessage != nil { return "Download interrupted. Reconnecting to your Pendant…" }
            return nil
        }
        if pairingTrouble != nil, !archiveComesFirst { return KeeperPairingHelp.notice(other: nextRecorder != pendant?.id) }
        if journalProblem != nil || diskFull || ioFaulted || (recoveryNeeded && !waitingForReturn) {
            return "Sync paused. Open Pendant › Sync for details."
        }
        guard waitingForReturn || lostTransfer else { return nil }
        guard automation?.state.enabled == true else { return "Download interrupted. Open Pendant › Sync to retry." }
        if !automaticArchiveReady { return "Download interrupted. Waiting for the archive to reopen." }
        if backoffPending, let retry = automation?.state.retryAt {
            return "Download interrupted. Automatic retry after \(retry.formatted())."
        }
        return "Download interrupted. Keeper will retry automatically when your Pendant is available."
    }

    /// Steps for a pairing problem, shown between attempts until the Pendant answers.
    var pairingHelp: KeeperPairingHelp? {
        guard phase == .idle, !archiveComesFirst, let pairingTrouble else { return nil }
        return KeeperPairingHelp(pairingTrouble.problem, other: nextRecorder != pendant?.id)
    }

    /// Nothing can sync until the journal or archive is usable, so their own messages show instead of the pairing help.
    /// The pairing problem is kept, and its help shows once they are.
    private var archiveComesFirst: Bool {
        journalProblem != nil || archiveStoppedForProtection || archiveRetryLabel != nil || (protectedDataAvailable && !archiveReady)
    }

    var pairingTrouble: KeeperPairingTrouble? { nextRecorder.flatMap { pairingTroubles[$0] } }

    /// The recorder the next connection without the owner's choice would go to: an interrupted batch's first, then a
    /// pending storage check's, then the current Pendant. The first two can belong to a different recorder.
    private var nextRecorder: UUID? {
        if recoveryNeeded { return journal.active?.peripheral }
        if storagePending, !reconciliationBlocked, let pending = freeing?.pendingScope { return UUID(uuidString: pending.device) }
        return pendant?.id
    }

    private func notePairing(_ problem: KeeperPairingProblem, on recorder: UUID?) {
        guard let recorder else { return }
        let known = pairingTroubles[recorder].flatMap { $0.problem == problem ? $0 : nil }
        pairingTroubles[recorder] = KeeperPairingTrouble(problem: problem, firstSeen: known?.firstSeen ?? now(), lastSeen: now())
    }

    /// Keeper accepted a status, so it got past pairing. Discovery and notifications can succeed first and the first
    /// write still be refused.
    private func pairingAnswered() {
        if let target { pairingTroubles[target] = nil }
    }

    /// The same for a status a storage check accepted. Its job can resume after the connection has ended or changed.
    private func pairingAnswered(on link: KeeperFreeingConnection) {
        guard reserved === link, link.generation == connection, link.scope.device == target?.uuidString else { return }
        pairingAnswered()
    }

    var todayTransferStatus: String? {
        if let notice = syncInterruptionNotice { return notice }
        if isFreeingBacklog, let progress = backlogFreeingProgress {
            return "Pendant storage · \(progress.freed.formatted()) pages confirmed freed"
        }
        guard phase == .receiving, let progress = displayedProgress else { return nil }
        return "Syncing \(progress.received.formatted()) of \(progress.window.count.formatted()) pages · "
            + progress.transferBreakdown
    }

    var autoFreeEvidenceNotice: String? {
        guard usesBacklogAutoFree, summary.hasEvidence else { return nil }
        let pending = summary.recoveredPendingFiles
        guard !summary.hasNonPendingEvidence else {
            return "Auto-free paused. Some saved data still needs verification. Sync can repeat pages still on your Pendant."
        }
        if let review = interruptedCopies {
            if review.matchesAll { return nil }
            return review.title + ". Tap to check the files."
        }
        return "\(pending.formatted()) pending archive \(pending == 1 ? "file needs" : "files need") verification. Keeper checks for identical saved copies before Auto-free."
    }

    /// Keep recovery visible until the recorder confirms the stop. A normal, in-progress
    /// download also has a journal entry, but it belongs in the regular sync progress rows.
    var interruptedSyncMessage: String? {
        if phase == .idle { return journalProblem ?? (recoveryNeeded ? recoveryFailure ?? Self.recoveryHint : nil) }
        guard recoveryNeeded else { return nil }
        switch purpose {
        case .cleanup, .freshStatus: return message
        default: return cleanupScheduled ? message : nil
        }
    }

    // MARK: Journal

    func reloadJournal() {
        guard phase == .idle else { return }
        readJournal()
    }

    /// The journal, and everything taken from it, as it is on disk.
    private func readJournal() {
        recoveryFailure = nil
        lastReconciledGeneration = nil
        do {
            let loaded = try store.load()
            // The unverified-batch hold, found by a new process: the deferred lock is written before anything else
            // touches the record, so a later process death cannot skip it, then applied (or the permit revoked).
            if let record = loaded.active, record.held, record.holdLocked != true {
                let reason = Self.holdReason("found when the journal was loaded")
                do { try store.lockHold(record.id, reason: reason) }
                catch {
                    // The journal was read; only this write failed (such as a full disk). The lock is kept in memory,
                    // storage freeing stays blocked and `settleHold` keeps the gate until the lock can be saved. The
                    // validated record still drives the cleanup STOP, as without a hold.
                    // The record's own ID names the incident, so a lock found again at every Retry is recorded once.
                    unappliedStorageLock = unappliedStorageLock ?? UnappliedLock(reason: reason, incident: record.id)
                }
            }
            applyPendingStorageLock()
            // Killed after a correlated OFF but before completion: the batch is known to be stopped. Until that
            // record is retired nothing else runs: Retry stays, as for an unreadable journal. During an export it is
            // retired when the export ends.
            let retired = exporting || retireStoppedRecord()
            let journal = store.journal
            journalProblem = retired ? nil : Self.retirementProblem
            automation?.migrate(journal.history)
            pendant = journal.pendant
            lastOutcome = journal.history.last
            outstanding = journal.outstanding ?? []
            recoveryNeeded = journal.active?.batchMayBeActive == true
            message = journalProblem ?? (recoveryNeeded ? Self.recoveryHint : Self.idleHint)
        } catch {
            journalProblem = "The sync journal could not be read. Unlock the iPhone and tap Retry. Syncing is blocked until then."
            message = journalProblem ?? ""
        }
    }

    // MARK: Actions

    /// Called at launch. An interrupted batch is stopped before anything else.
    func launch() {
        if !launched, journalProblem == nil {
            launched = true
            if recoveryNeeded && phase == .idle {
                if journal.active?.peripheral != nil {
                    // Launch still does its usual STOP first. If the recorder is away,
                    // its later return must be able to finish that cleanup.
                    returningBatch = resumableBatch
                    begin(.cleanup(thenSync: false))
                }
            } else {
                wakeAutomatic(.launch)
            }
            configureAutomation()
        }
        if journalProblem != nil && protectedDataAvailable && automation?.state.enabled == true {
            automation?.alert(.recovery, active: true)
        }
        // Retry after a retirement that failed when the export ended.
        dispatchKeptTap()
        guard library == nil, !archiveOpening, let openArchive else { return }
        archiveOpening = true
        let available = protectedDataAvailable
        work.submit({ try openArchive(available) }) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let library):
                self.library = library
                self.storage = KeeperStorageOffload(library: library)
                self.libraryProblem = nil
                self.setProtectedDataAvailable(self.protectedDataAvailable, preparingArchive: true)
            case .failure(let error):
                self.libraryProblem = "The archive could not be opened (\(error))."
                self.completeRefresh(false)
                self.finishOpening(result)
            }
        }
    }

    private func finishOpening(_ result: Result<KeeperArchive, Error>) {
        archiveOpening = false
        // Capture can start now. Only library readers wait for the marker.
        if case .success = result, !recordingDates.complete {
            if datesSuspended || recordingUpdateError != nil { finishReaders(.failure(KeeperArchiveError.notIndexed)) }
            return
        }
        finishReaders(result)
    }

    private func finishReaders(_ result: Result<KeeperArchive, Error>) {
        for waiter in archiveWaiters.values {
            waiter.yield(result)
            waiter.finish()
        }
        archiveWaiters.removeAll()
    }

    func pauseRecordingUpdate() {
        // Either background task can deliver its expiration after the scene became active again.
        guard !foreground else { return }
        datesSuspended = true
        cancelDateSlice()
        if !recordingDates.complete && !archiveOpening { finishReaders(.failure(KeeperArchiveError.notIndexed)) }
    }

    func retryRecordingUpdate() {
        recordingUpdateError = nil
        continueRecordingUpdate()
    }

    private func cancelDateSlice() {
        dateSlice?.cancel()
        if !recordingDates.complete { updateRecordingDates(recordingDates, forceDisplay: true) }
    }

    private func updateRecordingDates(_ progress: (done: Int, total: Int, complete: Bool), forceDisplay: Bool = false) {
        recordingDates = progress
        if recordingDatesComplete != progress.complete { recordingDatesComplete = progress.complete }
        let counts = (done: progress.done, total: progress.total)
        guard displayedRecordingDates != counts else { return }
        let time = now()
        let due = lastDatePublish.map { time < $0 || time.timeIntervalSince($0) >= 0.25 } ?? true
        if due || forceDisplay || progress.complete || progress.done == progress.total || progress.done == 0
            || recordingUpdatePause != nil {
            displayedRecordingDates = counts
            lastDatePublish = time
        }
    }

    // Enqueue at most one slice. The main actor and the serial queue both
    // get a turn between slices, and cancellation is checked before each page.
    private func continueRecordingUpdate() {
        guard !recordingDates.complete, recordingUpdatePause == nil, dateSlice == nil, let library else { return }
        let slice = Foundation.Progress(totalUnitCount: 1)
        dateSlice = slice
        work.submit({
            var failure: String?
            do { try library.archive.updateRecordingTimes { slice.isCancelled } }
            catch CoreError.unsafePath { failure = "A recording date file is in an unsafe location." }
            catch CoreError.storageFailure { failure = "Keeper could not verify the recording date update." }
            catch { failure = error.localizedDescription }
            let progress = library.archive.recordingTimeProgress
            if progress.complete { KeeperArchive.archiveChanged() }
            return (progress, failure)
        }) { [weak self] result in
            guard let self else { return }
            self.dateSlice = nil
            guard case let .success((progress, failure)) = result else { return }
            self.updateRecordingDates(progress, forceDisplay: failure != nil || slice.isCancelled)
            if let failure, !slice.isCancelled {
                self.lastRecordingUpdateError = failure
                self.recordingUpdateError = failure
                self.finishReaders(.failure(KeeperArchiveError.notIndexed))
            } else if progress.complete {
                guard self.archiveReady, self.protectedDataAvailable else { return }
                self.archiveChanged = false
                library.notifyConsumers()
                self.onArchiveNeedsScheduling?(library)
                self.finishReaders(.success(library))
                self.startDueMaintenance()
            } else {
                self.continueRecordingUpdate()
            }
        }
    }

    /// Leave the ordinary privacy check deadline in place on migrated archives.
    /// Only the first upgrade can legitimately take longer than that deadline.
    func waitForRecordingUpdate() async throws {
        guard archiveOpening || !recordingDates.complete else { return }
        let directory = store.directory
        let complete = try await Task.detached {
            let root = directory.resolvingSymlinksInPath().appending(path: "Archive")
            return try RecordingTime.backfillComplete(in: root)
        }.value
        if !complete { _ = try await archiveForProcessing() }
    }

    /// A charging wake can arrive during a cold launch. Expiration cancels the wait
    /// without cancelling the archive open that sync and the foreground UI share.
    func archiveForProcessing() async throws -> KeeperArchive {
        try Task.checkCancellation()
        if let library, !archiveOpening {
            guard archiveReady else { throw KeeperArchiveError.notIndexed }
            if recordingDates.complete { return library }
            guard recordingUpdateError == nil, !datesSuspended else { throw KeeperArchiveError.notIndexed }
        } else if !archiveOpening && openArchive == nil { throw KeeperArchiveError.notIndexed }
        let (stream, waiter) = AsyncStream<Result<KeeperArchive, Error>>.makeStream()
        let id = UUID()
        archiveWaiters[id] = waiter
        defer { archiveWaiters[id] = nil }
        if library == nil { launch() }
        for await result in stream {
            try Task.checkCancellation()
            let archive = try result.get()
            guard archiveReady, recordingDates.complete else { throw KeeperArchiveError.notIndexed }
            return archive
        }
        throw CancellationError()
    }

    /// What `syncNow` did, for a caller that reports it (Today's pull). Only a report: nothing in the engine reads it.
    enum SyncNowResult: Equatable {
        /// A sync, check or storage job runs now, started by this call or already running.
        case running
        /// Kept until the export finishes (`syncWaitsForExport`), which then starts it.
        case keptForExport
        /// The owner's storage check is queued and starts as soon as it can.
        case storageCheckQueued
        /// Nothing runs or is queued. The text says why: a journal problem, sync unavailable, or an attempt that
        /// ended at once (Bluetooth off or not allowed).
        case notStarted(String)
    }

    nonisolated static let keptForExportMessage = "Sync now will start when the export finishes."

    /// The owner's Sync now is kept until the running export finishes. Read-only.
    var syncWaitsForExport: Bool { syncAfterExport && exporting }

    /// The owner's kept tap was dropped because Keeper left the foreground, so nothing will start for it. Only a
    /// report for Today's pull (#48): nothing in the engine reads it. Cleared when a tap is kept again.
    private(set) var keptTapDropped = false

    @discardableResult
    func syncNow() -> SyncNowResult {
        guard phase == .idle else { return .running }
        reloadJournal()
        // The owner's storage check is requested first, as before, so it stays queued through a journal problem; but
        // nothing runs until Retry, so that problem is what this tap reports (#48).
        let checking = requestReconciliation()
        if let journalProblem { return .notStarted(journalProblem) }
        if checking { return syncNowResult(storageCheckQueued: reconciliationRequested) }
        // A stopped record waits for the export to end before it is retired, and nothing syncs before then. The tap
        // is kept: the export's end retires the record and starts one ordinary attempt for it.
        if retirementWaitsForExport {
            syncAfterExport = true
            keptTapDropped = false
            message = Self.keptForExportMessage
            return .keptForExport
        }
        guard canSync else {
            message = libraryProblem ?? KeeperArchiveError.notIndexed.errorDescription ?? ""
            return .notStarted(message)
        }
        returningBatch = nil
        attempt = .manual
        automaticCleanupUsed = false
        lastInterruptionDetail = nil
        activeManualRetryLabel = nil
        manualReconnectRetries = foreground ? timing.foregroundReconnectRetries : 0
        if recoveryNeeded { begin(.cleanup(thenSync: true)) } else { begin(.sync) }
        return syncNowResult(storageCheckQueued: false)
    }

    /// After `syncNow` asked for an attempt: it runs, the owner's storage check is still queued, or it ended at once
    /// (`begin` fails synchronously when Bluetooth is off or not allowed) and `message` says why.
    private func syncNowResult(storageCheckQueued: Bool) -> SyncNowResult {
        if phase != .idle { return .running }
        return storageCheckQueued ? .storageCheckQueued : .notStarted(message)
    }

    func stopInterruptedSync() {
        guard phase == .idle, activeFreeingJobs == 0, recoveryNeeded, journalProblem == nil else { return }
        returningBatch = nil
        lostTransfer = false
        automaticCleanupUsed = false
        begin(.cleanup(thenSync: false))
    }

    /// Status only, no stop command: for when a stop write could not be confirmed.
    func checkOnFreshConnection() {
        guard phase == .idle, activeFreeingJobs == 0, recoveryNeeded, journalProblem == nil else { return }
        returningBatch = nil
        lostTransfer = false
        automaticCleanupUsed = false
        begin(.freshStatus)
    }

    func chooseDifferentPendant() {
        guard canSync, !recoveryNeeded, !storagePending else { return }
        // A choice would connect and start a batch the waiting record still blocks.
        if retirementWaitsForExport {
            message = "Wait for the export to finish, then choose a Pendant."
            return
        }
        attempt = .manual
        purpose = .sync
        startChoosing()
    }

    /// The owner can set an unfinished download aside only when nothing else is wrong and a search for its Pendant has
    /// already missed it. A pending storage-free request is never set aside: Core keeps one for the whole archive, so
    /// while one waits, or can't be read yet, this isn't offered either. Nor is it after any load found a damaged journal.
    var canSetDownloadAside: Bool {
        guard recoveryNeeded, let record = journal.active, record.id == missedDownload, record.peripheral != nil,
              record.window != nil else { return false }
        return canSync && archiveReady && protectedDataAvailable && libraryProblem == nil && !diskFull && !ioFaulted
            && !exporting && !storagePending && (makeFreeing == nil || freeingAvailable) && freeing?.faulted != true
            && !store.foundDamage
    }

    static let setAsideWarning = "Do this only if your Pendant is nearby and charged, and Keeper still can’t find it. "
        + "This download stays unfinished. Recordings already saved on this iPhone are safe, and recordings still on the "
        + "Pendant can be saved again. Auto-free turns off until you turn it on again. Keeper then checks new copies before "
        + "clearing anything. If the old connection comes back and you choose it, Keeper stops and checks this download first. "
        + "If it had passed the storage-free trial, it then goes on freeing space by itself."
    static let storageWaitReason = "You can’t switch Pendants until this one confirms the last storage-free request. "
        + "Keeper can’t yet tell whether those pages were cleared."

    var setAsideNote: String? {
        guard let saved = journal.setAside, !saved.isEmpty else { return nil }
        let ids = saved.compactMap { $0.peripheral.map { "…" + $0.uuidString.suffix(6) } }.joined(separator: ", ")
        return saved.count == 1 ? "Unfinished download set aside: \(ids). If that Pendant appears again, choose it to finish."
            : "Unfinished downloads set aside: \(ids). If one of these Pendants appears again, choose it to finish."
    }

    /// Only after the owner confirmed `setAsideWarning`. Nothing is sent. Auto-free is saved as off first and a held
    /// batch's storage-freeing lock is made durable, as before any other retirement; a process death or failure before
    /// the journal's one write leaves the download waiting as before. A failed write can still have landed, so what is on
    /// disk decides.
    func setDownloadAside() {
        guard canSetDownloadAside, let record = journal.active else { return }
        var failure = "The download could not be set aside."
        do {
            try saveAutoFree(false, retry: nil)
            try settleHold(record, "it was set aside")
            try store.setAside(record.id)
        } catch { failure = "The download could not be set aside (\(error))." }
        readJournal()
        guard journalProblem == nil, !recoveryNeeded else {
            if journalProblem == nil {
                message = failure + " It is still waiting for its Pendant."
                recoveryFailure = message
            }
            configureAutomation()
            return
        }
        recordBluetoothDiagnostic(detail: "Unfinished download set aside by the owner")
        missedDownload = nil
        returningBatch = nil
        retryingReturn = false
        recoveryCheck = nil
        lostTransfer = false
        pendingWakes = []
        message = "The unfinished download is set aside. Tap Sync now to choose a Pendant."
        configureAutomation()
    }

    func choose(_ id: UUID) {
        guard phase == .choosing, !recoveryNeeded, let name = candidates[id] else { return }
        guard canStartArchive else { end("The archive is unavailable."); return }
        let unfinished = journal.isSetAside(id)
        do { try unfinished ? store.takeUpSetAside(.init(id: id, name: name)) : store.remember(.init(id: id, name: name)) }
        catch {
            // The failed write can still have landed. Go by what is on disk before anything else runs, and connect to
            // nothing now, also when that is the download just taken up.
            readJournal()
            automaticCleanupUsed = true
            end(journalProblem ?? "Could not save the chosen Pendant (\(error)).")
            return
        }
        pendant = journal.pendant
        if unfinished {
            // From here on this is Sync now with an interrupted download: stop and confirm it, then sync.
            recoveryNeeded = true
            automaticCleanupUsed = false
            disconnect(then: { [weak self] in self?.begin(.cleanup(thenSync: true)) }, cleanup: true)
            return
        }
        target = id
        connect()
    }

    func identifyOriginalRecorder(_ id: UUID) {
        guard phase == .choosing, recoveryNeeded, journal.active?.peripheral == nil,
              let name = candidates[id] else { return }
        do { try store.identifyOriginal(.init(id: id, name: name)) }
        catch { message = "Could not save the original recorder identity (\(error))."; return }
        pendant = journal.pendant
        target = id
        connect()
    }

    /// The user's Stop button. A running batch is stopped cleanly and stays resumable.
    func cancel() {
        clockRetryPending = false
        if isBusy {
            lastCancellation = now()
            returningBatch = nil
            lostTransfer = false
        }
        manualReconnectRetries = 0
        activeManualRetryLabel = nil
        retryAfterStall = false
        if purpose == .freeBacklog {
            backlogUserCancelled = true
            if waitingAutoFree != nil {
                do { try saveAutoFree(autoFreeAfterSync, retry: nil) }
                catch { storageFreeingNotice = "Couldn’t cancel the saved Auto-free check. Turn off Auto-free before trying again." }
            }
        }
        switch phase {
        case .freeing: suspendFreeing()
        case .receiving: stopBatch(reason: "Stopped. Tap Sync now to continue; pages already saved are kept.")
        case .choosing, .finding, .connecting, .checkingStatus:
            automaticCleanupUsed = true
            if purpose == .freeBacklog && backlogSessionFreed > 0 {
                let text = "Stopped after freeing \(backlogSessionFreed.formatted()) pages on Pendant."
                storageFreeingNotice = text
                end(text)
            } else {
                end("Cancelled.")
            }
        default: break
        }
    }

    private var automaticArchiveReady: Bool {
        protectedDataAvailable ? archiveReady : lockedCaptureReady && !waitForUnlock
    }

    private var canContinueLockedCapture: Bool {
        protectedDataAvailable || (lockedCaptureReady && !waitForUnlock && library != nil)
    }

    /// True while a confirmed BLE batch is actively streaming pages over `bluetooth-central`
    /// without a BGAppRefreshTask or storage-freeing operation requiring a hard stop.
    private var canContinueStreamingInBackground: Bool {
        phase == .receiving &&
        !startResponsePending &&
        reserved == nil &&
        refreshCompletion == nil &&
        (progress?.delivered ?? 0) > 0 &&
        canContinueLockedCapture
    }

    private var canStartArchive: Bool {
        let allowLocked = attempt == .automatic || (attempt == .manual && activeManualRetryLabel != nil)
        let ready = allowLocked ? automaticArchiveReady : archiveReady && protectedDataAvailable
        return ready && journalProblem == nil && !recoveryNeeded
    }

    /// A fresh STOP is allowed only for the original saved recorder. Never use
    /// a stale, held, ambiguous or unconfirmed batch as a reason to start a copy.
    private var resumableBatch: UUID? {
        guard let automation, automation.state.enabled, automation.state.qualified,
              journalProblem == nil, let record = journal.active, record.batchMayBeActive,
              record.startConfirmed == true, !record.held, record.holdLocked != true,
              let original = record.peripheral, original == pendant?.id else { return nil }
        return record.id
    }

    private var waitingForReturn: Bool {
        recoveryNeeded && returningBatch != nil && returningBatch == resumableBatch && !storagePending
    }

    private var readyForReturn: Bool {
        automaticArchiveReady && !archiveOpening && !exporting && !maintainingStorage &&
            activeFreeingJobs == 0 && !storagePending && !diskFull && !ioFaulted &&
            libraryProblem == nil && journalProblem == nil && !backoffPending
    }

    var automaticExpectation: String {
        if isBusy {
            if cleanupScheduled { return "Recovering interrupted sync" }
            switch purpose {
            case .cleanup, .freshStatus: return "Recovering interrupted sync"
            case .freeBacklog, .reconcile: return "After storage check"
            case .sync: return attempt == .automatic ? "In progress" : "After current sync"
            }
        }
        if waitingForReturn {
            if backoffPending, let retry = automation?.state.retryAt { return retry.formatted() }
            return automaticArchiveReady ? "When Pendant reconnects" : "When archive is ready"
        }
        if recoveryNeeded || journalProblem != nil { return "After recovery" }
        if diskFull { return "After freeing space" }
        if !automaticArchiveReady { return protectedDataAvailable ? "Waiting for archive" : "After unlock" }
        if let next = automation?.nextExpected, next > now() { return next.formatted() }
        return "Next available wake"
    }

    func setAutomaticEnabled(_ value: Bool) {
        automation?.setEnabled(value)
        configureAutomation()
        if value { wakeAutomatic(.foreground) }
        else {
            pendingWakes = []
            returningBatch = nil
            lostTransfer = false
            if attempt == .automatic { cancel() }
            completeRefresh(false)
        }
    }

    func wakeAutomatic(_ requested: AutoSyncScheduler.Trigger) {
        wake(pendingWakes.union([requested]))
    }

    func enteredBackground() {
        pauseRecordingUpdate()
        let time = now()
        guard let automation, automation.endForegroundVisit(at: time),
              launched, canSync, !recoveryNeeded, !storagePending, !exporting,
              !autoFreeWaitingForUnlock, !diskFull, pendant != nil, !backoffPending else { return }
        if let lastCancellation, time.timeIntervalSince(lastCancellation) < AutoSyncScheduler.appSwitchSpacing { return }
        // Reuse the automatic budget, saved-device, verification and STOP
        // checks. This short opportunity must never displace an active sync
        // or turn into an unspaced wake after a short background grant.
        wakeAutomatic(.appSwitch)
        pendingWakes.remove(.appSwitch)
    }

    /// Deferred wakes are honored together by the next one. Only `.interval` waits for spacing, so any other
    /// pending wake, such as the recorder's return, lets the attempt start. A deferral keeps every wake.
    private func wake(_ wakes: Set<AutoSyncScheduler.Trigger>) {
        guard let trigger = AutoSyncScheduler.Trigger.allCases.first(where: { $0 != .interval && wakes.contains($0) })
                ?? wakes.first else { return }
        if activeFreeingJobs > 0 || maintainingStorage { pendingWakes = wakes; return }
        if storagePending, !recoveryNeeded, reconciliationBlocked {
            // The check waits for the pending lock; the request is kept and ordinary capture goes on below.
            reconciliationRequested = true
        } else if storagePending, !recoveryNeeded {
            // Reconciliation stays ahead of any sync. A wake with too little time to search keeps itself and the
            // reconciliation schedule, so the next wake with enough time, such as the recorder's return, checks.
            // Like a sync, an automatic check waits out the spacing and a real fault's backoff; the timer is set
            // for the later of the two. The owner's queued Sync now waits for neither.
            guard !isBusy, ownerRequestedReconciliation
                    || (nextReconciliation.map({ $0 <= now() }) ?? true) && !backoffPending else { return }
            reconciliationRequested = true
            switch beginReconciliationIfReady() {
            case .deferred: pendingWakes = wakes
            case .started:
                // The search is dispatched with its grant, so the wakes are spent on it.
                pendingWakes = []
            case .unavailable: break
            }
            return
        }
        if resumeAutoFreeIfReady() { return }
        guard let automation, launched else { return }
        let decision = automation.decision(trigger, now: now(), busy: isBusy,
            ready: pendant != nil && automaticArchiveReady && !exporting,
            recovery: recoveryNeeded || journalProblem != nil, diskFull: diskFull)
        switch decision {
        case .start:
            if protectedDataAvailable, !storagePending,
               automation.leaveTimeForSpeech(wakes, recorder: pendant?.id, now: now()) {
                pendingWakes = []
                automation.noteBackground("Recent audio saved, leaving time for transcription", at: now())
                completeRefresh(true)
                return
            }
            guard let grant = backgroundGrant() else {
                if wakes.contains(.refresh) { automation.noteBackground("Too little time to search safely", at: now()) }
                pendingWakes = wakes
                return
            }
            // The search is dispatched below with this grant, so the wakes are spent on it.
            if automation.services.isInBackground {
                automation.noteBackground("Starting automatic sync (\(trigger))", at: now())
            }
            pendingWakes = []
            attempt = .automatic
            automaticCleanupUsed = false
            begin(.sync, grant: grant)
        case .wait:
            if automation.state.enabled && (!automaticArchiveReady || exporting) { pendingWakes = wakes }
        case .recovery:
            guard waitingForReturn else { automation.alert(.recovery, active: true); return }
            // Spend one immediate return wake. If that search itself misses,
            // a fresh standby callback must not start an unbounded reconnect loop.
            let returned = wakes.contains(.reconnect)
            if let check = recoveryCheck, check > now(), !returned || retryingReturn {
                if returned {
                    pendingWakes.insert(.reconnect)
                    scheduleReturnCheck(check, automation: automation)
                }
                return
            }
            guard readyForReturn, radio.unavailable == nil, let grant = backgroundGrant() else {
                pendingWakes = wakes
                return
            }
            pendingWakes = []
            retryingReturn = true
            attempt = .automatic
            automaticCleanupUsed = true
            recoveryExpired = false
            recordBluetoothDiagnostic(detail: "Original Pendant recovery started (\(trigger))")
            begin(.cleanup(thenSync: false), grant: grant)
        case .diskFull: automation.alert(.diskFull, active: true)
        case .busy: break
        }
    }

    /// A speech wake is another opportunity to fetch audio, even if the phone
    /// was locked and speech had to defer. Never borrow an existing transfer or
    /// bring forward a check. The task owns the search until the BLE handoff.
    func checkAfterSpeech(id: UUID, completion: @escaping (Bool) -> Void) {
        let time = now()
        guard let automation, automation.services.isInBackground, launched,
              automation.state.enabled, automation.state.qualified, pendant != nil,
              let due = automation.nextExpected, due <= time,
              lastCancellation.map({ time.timeIntervalSince($0) >= AutoSyncScheduler.appSwitchSpacing }) ?? true,
              !isBusy, activeFreeingJobs == 0, !maintainingStorage, refreshCompletion == nil, pendingWakes.isEmpty,
              !storagePending, !(protectedDataAvailable && autoFreeWaitingForUnlock), !exporting, !archiveOpening,
              !recoveryNeeded, journalProblem == nil, !diskFull, !ioFaulted,
              automaticArchiveReady else { completion(true); return }
        automation.noteBackground("Checking overdue sync after transcription wake", at: time)
        backgroundRefresh(id: id, completion: completion)
    }

    /// Processing and app refresh can be delivered together. An idle wake
    /// must never take ownership of another search, storage job or live stream.
    func backgroundRefresh(id: UUID = UUID(), idle: Bool = false, completion: @escaping (Bool) -> Void) {
        let time = now()
        let source = idle ? "Idle processing" : "App refresh"
        if idle {
            guard let automation else { completion(false); return }
            let due = automation.nextCatchUp(at: time)
            automation.catchUpDelivered(at: time)
            // Requeue even if this opportunity is too early or blocked.
            automation.services.setRefreshEnabled(automation.state.enabled)
            let skip: String?
            if !automation.state.enabled || !automation.state.qualified { skip = "automatic sync off" }
            else if !automation.services.isInBackground { skip = "app active" }
            else if backoffPending { skip = "retry delay" }
            else if time < due { skip = "recent check or wake" }
            else if let lastCancellation, time.timeIntervalSince(lastCancellation) < AutoSyncScheduler.appSwitchSpacing {
                skip = "recent stop"
            } else if isBusy || refreshCompletion != nil { skip = "sync already running" }
            else if (recoveryNeeded && !waitingForReturn) || journalProblem != nil { skip = "waiting for recovery" }
            else if diskFull { skip = "disk full" }
            else if pendant == nil { skip = "no saved Pendant" }
            else if storagePending || activeFreeingJobs > 0 || maintainingStorage || exporting ||
                        (protectedDataAvailable && autoFreeWaitingForUnlock) { skip = "storage work pending" }
            // A cold, unlocked launch can still be indexing. Join the same
            // deferred refresh below instead of wasting this opportunity.
            else if !automaticArchiveReady && !(protectedDataAvailable && (!launched || archiveOpening)) {
                skip = protectedDataAvailable ? "archive not ready" : "waiting for unlock"
            }
            else { skip = nil }
            if let skip {
                automation.noteBackground("\(source) skipped: \(skip)", at: time)
                completion(true)
                return
            }
        }
        guard refreshCompletion == nil else {
            automation?.noteBackground("\(source) overlapped another wake", at: time)
            completion(false)
            return
        }
        automation?.noteBackground("\(source) delivered: \(automaticExpectation)", at: time)
        refreshOwner = id
        refreshCompletion = completion
        launch()
        wakeAutomatic(.refresh)
        let deferred = !pendingWakes.isEmpty && (archiveOpening || activeFreeingJobs > 0 || maintainingStorage)
        if attempt != .automatic, !(purpose == .reconcile && isBusy), !deferred { completeRefresh(true) }
    }

    func expireRefresh(id: UUID? = nil) {
        guard id == nil || id == refreshOwner else { return }
        guard let completion = refreshCompletion else { return }
        automation?.noteBackground("Sync wake expired before handoff", at: now())
        refreshOwner = nil
        refreshCompletion = nil
        // Expiry withdraws only this refresh's own wake. A launch, unlock or return wake that was waiting,
        // such as for the archive to open, is independent of it and stays pending.
        pendingWakes.remove(.refresh)
        if attempt == .automatic || purpose == .reconcile { backgroundTimeExpiring() }
        completion(false)
    }

    private func completeRefresh(_ success: Bool) {
        let completion = refreshCompletion
        refreshOwner = nil
        refreshCompletion = nil
        if completion != nil {
            let result = success ? (phase == .receiving ? "Bluetooth handoff" : "wake finished") : "wake failed"
            automation?.noteBackground("Sync \(result)", at: now())
        }
        completion?(success)
    }

    private func scheduleReturnCheck(_ check: Date, automation: AutoSyncScheduler) {
        let date = max(check, automation.state.retryAt ?? check)
        autoTimer?.cancel()
        autoTimer = scheduler.after(max(1, date.timeIntervalSince(now()))) { [weak self] in
            self?.wakeAutomatic(.interval)
        }
    }

    private func configureAutomation() {
        guard let automation, launched, !isBusy, activeFreeingJobs == 0 else { return }
        autoTimer?.cancel()
        autoTimer = nil
        let enabled = automation.state.enabled
        automation.services.setRefreshEnabled(enabled)
        automation.alert(.recovery, active: enabled && ((recoveryNeeded && !waitingForReturn) || journalProblem != nil))
        automation.alert(.diskFull, active: enabled && diskFull)
        let pendingRecorder = freeing?.pendingScope.flatMap { UUID(uuidString: $0.device) }
        let original = recoveryNeeded ? journal.active?.peripheral : (pendingRecorder ?? pendant?.id)
        let id = enabled && journalProblem == nil ? original : nil
        let generation = UUID()
        standbyGeneration = generation
        radio.standby(id) { [weak self] recorder, link in
            guard let self, self.standbyGeneration == generation, recorder == id, !self.isBusy else { return }
            if case let .pairingFailed(problem) = link { self.notePairing(problem, on: recorder); return }
            self.missedDownload = nil
            // Re-arming after an unreachable attempt clears the radio's loss flag. A pending connect that then
            // completes is still the recorder's return, however soon, and the idle link gives no later wake.
            // A link that was already up when re-armed is not a return, so it cannot restart the attempt.
            let back = link == .returned || (link == .connected && (self.waitingForReturn || automation.state.lastUnreachable != nil))
            self.wakeAutomatic(back ? .reconnect : .interval)
        }
        // A pending storage check waits for both its own spacing and a real fault's retry.
        let reconciliation = [nextReconciliation, backoffPending ? automation.state.retryAt : nil].compactMap { $0 }.max()
        guard id != nil, !isBusy, automaticArchiveReady, !diskFull else { return }
        if recoveryNeeded {
            guard waitingForReturn, let check = recoveryCheck else { return }
            // After the initial retry, an absent recorder only needs normal polling.
            // A real return can still bring the timer forward to the spacing limit.
            let poll = retryingReturn && !pendingWakes.contains(.reconnect)
                ? check.addingTimeInterval(max(0, automation.interval - AutoSyncScheduler.appSwitchSpacing)) : check
            scheduleReturnCheck(poll, automation: automation)
        } else {
            guard let next = storagePending && !reconciliationBlocked ? reconciliation : automation.nextExpected else { return }
            autoTimer = scheduler.after(max(1, next.timeIntervalSince(now()))) { [weak self] in
                self?.wakeAutomatic(.interval)
            }
        }
    }

    /// A real fault's retry that automatic work waits for. An owner's action is not held.
    /// Turning automatic sync off does not cancel a saved retry: a pending storage check still runs on launch,
    /// foreground, unlock and refresh wakes while it is off, so those implicit checks wait for the retry too.
    private var backoffPending: Bool {
        guard let retry = automation?.state.retryAt else { return false }
        return retry > now()
    }

    func returnToForeground(protectedDataAvailable available: Bool) {
        datesSuspended = false
        if diskFull || ioFaulted { libraryProblem = nil }
        defer { continueRecordingUpdate() }
        // A scene can become active without any change to file protection. Reapplying it in that
        // case tells the archive's consumers to cancel and restart their recording scans.
        let needsArchiveRetry = library != nil && !archiveOpening && !archiveReady
        if available != protectedDataAvailable ||
            (available && (journalProblem != nil || libraryProblem != nil || needsArchiveRetry)) {
            setProtectedDataAvailable(available)
        }
        launch()
        wakeAutomatic(.foreground)
    }

    func setProtectedDataAvailable(_ available: Bool, preparingArchive: Bool = false) {
        let unlocked = available && !protectedDataAvailable
        protectedDataAvailable = available
        if unlocked {
            recordingUpdateError = nil
            waitForUnlock = false
            lastReconciledGeneration = nil
            pendingWakes.insert(.unlock)
            if library == nil && journalProblem == nil { launch() }
        }
        if !available {
            inspectionGeneration &+= 1
            summary.interruptedReview = nil
            lastCopyInspection = nil
            // Capture eligibility before suspendFreeing() suppresses every locked attempt.
            // A previous opt-out, even one whose save failed, must not re-arm the retry.
            if purpose == .sync && usesBacklogAutoFree && !suppressStorageWork { lockedDuringSync = true }
            if purpose == .freeBacklog, backlogAutomatic, !backlogUserCancelled, !suppressStorageWork,
               reserved?.failure == nil, radio.unfinishedMessages.isEmpty, let activeAutoFree {
                deferAutoFree(activeAutoFree)
            }
            cancelDateSlice()
            if !archiveOpening { finishReaders(.failure(KeeperArchiveError.notIndexed)) }
            library?.archive.markProtectedDataUnavailable()
            cancelHistoryCheck()
            maintenanceProgress?.cancel()
            freeingAvailable = false
            suspendFreeing()
            archiveReady = false
            archivePausedUnlocked = false
            if activeAutoFree != nil, phase == .finding || phase == .connecting {
                end("Auto-free paused while the iPhone is locked.")
            }
            if phase == .receiving {
                if lockedCaptureReady && !waitForUnlock && library != nil && reserved == nil {
                    recordBluetoothDiagnostic(detail: "Screen locked; continuing sync with open archive")
                    if !deliveredIndices.isEmpty { armStallTimer() }
                } else {
                    manualReconnectRetries = 0
                    retryAfterStall = false
                    stopBatch(reason: "Protected storage became unavailable. Unlock the iPhone to resume.")
                }
            }
        }
        if available && phase == .idle && journalProblem != nil { reloadJournal(); launch() }
        guard let library else { return }
        // A locked cold launch can create the wrapper without opening the ledger.
        // Unlock may even arrive before the queued locked preparation returns.
        let opening = preparingArchive || (available && !lockedCaptureReady && (unlocked || !archiveOpening))
        if opening {
            openingGeneration += 1
            archiveOpening = true
        }
        let generation = openingGeneration
        work.submit({
            try library.setProtectedDataAvailable(available)
            return (state: library.state, indexed: library.indexed, lastFault: library.archive.lastFaultDetail,
                    dates: library.archive.recordingTimeProgress)
        }) { [weak self] result in
            guard let self, generation == self.openingGeneration else { return }
            let wasUnavailable = self.libraryProblem != nil
            if case let .failure(error) = result {
                self.libraryProblem = error.localizedDescription
                self.freeingAvailable = false
                if self.makeFreeing != nil {
                    self.storageFreeingNotice = "Storage freeing unavailable until archive preparation succeeds: \(error.localizedDescription)"
                }
                self.suspendFreeing()
            } else if available, self.protectedDataAvailable, case .success(let readiness) = result,
                      readiness.state == .ready {
                self.libraryProblem = nil
                let hadFreeing = self.freeing != nil
                self.installFreeing(for: library)
                if hadFreeing, self.storageLockOutstanding { _ = self.applyPendingStorageLock() }
                self.freeingAvailable = self.freeing != nil
            }
            if case .success(let readiness) = result, available == self.protectedDataAvailable {
                self.lastFaultDetail = readiness.lastFault
                self.updateRecordingDates(readiness.dates)
                self.updateArchiveReadiness(state: readiness.state, indexed: readiness.indexed)
            }
            if available && self.recordingDates.complete { library.notifyConsumers() }
            if opening || unlocked || (wasUnavailable && !self.archiveOpening && self.protectedDataAvailable && self.libraryProblem == nil),
               case .success(let readiness) = result, readiness.state == .ready, self.protectedDataAvailable, self.recordingDates.complete {
                self.onArchiveNeedsScheduling?(library)
            }
            if opening {
                self.finishOpening(result.flatMap { _ in
                    self.archiveReady ? .success(library) : .failure(KeeperArchiveError.notIndexed)
                })
            }
            self.refreshSummary()
        }
    }

    func noteLockState(idleTimerDisabled: Bool, lowPowerMode: Bool, appState: String? = nil) {
        guard phase != .idle else { return }
        var detail = "Lock state: idleTimerDisabled=\(idleTimerDisabled), lowPowerMode=\(lowPowerMode)"
        if let appState { detail += ", appState=\(appState)" }
        recordBluetoothDiagnostic(detail: detail)
    }

    var archiveRetryLabel: String? {
        if archiveStoppedForProtection { return nil }
        if diskFull { return "Retry after freeing iPhone space" }
        if ioFaulted { return "Recover library" }
        return libraryProblem != nil || archivePausedUnlocked ? "Retry opening library" : nil
    }

    func retryArchivePreparation() {
        guard phase == .idle, protectedDataAvailable, !archiveOpening, !recoveringArchive,
              archiveRetryLabel != nil else { return }
        if diskFull { retryAfterFreeingSpace(); return }
        if ioFaulted { retryAfterIOFault(); return }
        libraryProblem = nil
        guard library != nil else { launch(); return }
        setProtectedDataAvailable(protectedDataAvailable, preparingArchive: true)
    }

    // The fault may already have cleared before indexing throws. Capture readiness
    // on the archive queue so the next tap doesn't retry a fault that no longer exists.
    private struct ArchiveRetryFailure: Error {
        let cause: Error
        let state: ArchiveState
        let indexed: Bool
    }

    private func archiveRetryFailed(_ error: Error) {
        freeingAvailable = false
        let failure = error as? ArchiveRetryFailure
        let cause = (failure?.cause ?? error) as NSError
        let underlying = cause.userInfo[NSUnderlyingErrorKey] as? NSError ?? cause
        let problem: String
        if (cause.domain == NSCocoaErrorDomain && cause.code == NSFileWriteOutOfSpaceError)
            || (underlying.domain == NSPOSIXErrorDomain && underlying.code == Int(ENOSPC)) {
            problem = "There still isn’t enough free space on this iPhone. Free more space, then retry."
        } else {
            problem = "Archive recovery failed: \(cause.localizedDescription)"
        }
        if let failure {
            updateArchiveReadiness(state: failure.state, indexed: failure.indexed, retryProblem: problem)
        } else {
            libraryProblem = problem
        }
    }

    func retryAfterFreeingSpace() {
        guard phase == .idle, diskFull, !recoveringArchive, protectedDataAvailable, let library else { return }
        recoveringArchive = true
        archiveReady = false
        libraryProblem = nil
        work.submit({
            do { try library.retryAfterFreeingSpace() }
            catch { throw ArchiveRetryFailure(cause: error, state: library.state, indexed: library.indexed) }
            return (state: library.state, indexed: library.indexed, lastFault: library.archive.lastFaultDetail,
                    dates: library.archive.recordingTimeProgress)
        }) { [weak self] result in
            guard let self else { return }
            self.recoveringArchive = false
            switch result {
            case .success(let readiness) where readiness.state == .ready && self.protectedDataAvailable:
                self.libraryProblem = nil
                self.lastFaultDetail = readiness.lastFault
                let hadFreeing = self.freeing != nil
                self.installFreeing(for: library)
                if hadFreeing, self.storageLockOutstanding { _ = self.applyPendingStorageLock() }
                self.freeingAvailable = self.freeing != nil
                self.updateArchiveReadiness(state: readiness.state, indexed: readiness.indexed)
                self.updateRecordingDates(readiness.dates)
                if self.archiveReady && !self.archiveOpening && self.recordingDates.complete {
                    library.notifyConsumers()
                    self.onArchiveNeedsScheduling?(library)
                }
            case .success(let readiness):
                self.lastFaultDetail = readiness.lastFault
                self.freeingAvailable = false
                self.updateArchiveReadiness(state: readiness.state, indexed: readiness.indexed)
            case .failure(let error):
                self.archiveRetryFailed(error)
            }
            self.refreshSummary()
        }
    }

    func retryAfterIOFault() {
        guard phase == .idle, ioFaulted, !recoveringArchive, protectedDataAvailable, let library else { return }
        recoveringArchive = true
        archiveReady = false
        libraryProblem = nil
        recordBluetoothDiagnostic(detail: "Retrying archive open after I/O fault")
        work.submit({
            do { try library.retryAfterIOFault() }
            catch { throw ArchiveRetryFailure(cause: error, state: library.state, indexed: library.indexed) }
            return (state: library.state, indexed: library.indexed, lastFault: library.archive.lastFaultDetail,
                    dates: library.archive.recordingTimeProgress)
        }) { [weak self] result in
            guard let self else { return }
            self.recoveringArchive = false
            switch result {
            case .success(let readiness) where readiness.state == .ready && self.protectedDataAvailable:
                self.libraryProblem = nil
                self.lastFaultDetail = readiness.lastFault
                let hadFreeing = self.freeing != nil
                self.installFreeing(for: library)
                if hadFreeing, self.storageLockOutstanding { _ = self.applyPendingStorageLock() }
                self.freeingAvailable = self.freeing != nil
                self.updateArchiveReadiness(state: readiness.state, indexed: readiness.indexed)
                self.updateRecordingDates(readiness.dates)
                if self.recordingDates.complete {
                    library.notifyConsumers()
                    self.onArchiveNeedsScheduling?(library)
                }
                self.recordBluetoothDiagnostic(detail: "Archive recovered to ready state")
            case .success(let readiness):
                self.lastFaultDetail = readiness.lastFault
                self.freeingAvailable = false
                self.updateArchiveReadiness(state: readiness.state, indexed: readiness.indexed)
                self.recordBluetoothDiagnostic(detail: "Archive recovery ended in state: \(readiness.state)")
            case .failure(let error):
                self.archiveRetryFailed(error)
                self.recordBluetoothDiagnostic(detail: "Archive recovery failed: \(error)")
            }
            self.refreshSummary()
        }
    }

    private func updateArchiveReadiness(state: ArchiveState, indexed: Bool, retryProblem: String? = nil) {
        if let retryProblem {
            libraryProblem = retryProblem
        } else if (diskFull && state != .faulted(.diskFull)) || (ioFaulted && state != .faulted(.io)) {
            libraryProblem = nil
        }
        archiveReady = state == .ready && indexed && protectedDataAvailable && libraryProblem == nil
        lockedCaptureReady = indexed && (state == .ready || state == .paused) && libraryProblem == nil
        diskFull = state == .faulted(.diskFull)
        ioFaulted = state == .faulted(.io)
        switch state {
        case .faulted(.integrity):
            archiveProtectionReason = "Keeper could not verify the archive."
        case .faulted(.legacyWriter):
            archiveProtectionReason = "An earlier version left a lock that Keeper cannot safely clear."
        case .faulted(.conflictingReplay):
            archiveProtectionReason = "Keeper found conflicting data or files in the archive’s quarantine folder."
        default:
            archiveProtectionReason = nil
        }
        archivePausedUnlocked = state == .paused && protectedDataAvailable && libraryProblem == nil
    }

    func refreshSummary() {
        guard let library else { return }
        let recorder = protectedDataAvailable ? pendant?.id : nil
        let generation = inspectionGeneration
        work.submit({ (library.summary(checking: recorder), library.state, library.indexed, library.archive.lastFaultDetail,
                       library.archive.recordingTimeProgress) }) { [weak self] result in
            guard let self, case let .success((summary, state, indexed, lastFault, dates)) = result else { return }
            self.updateRecordingDates(dates)
            defer {
                if self.archiveReady { self.continueRecordingUpdate() }
                else if !self.archiveOpening { self.finishReaders(.failure(KeeperArchiveError.notIndexed)) }
            }
            self.summary = summary
            if generation != self.inspectionGeneration { self.summary.interruptedReview = nil }
            self.lastFaultDetail = lastFault
            self.updateArchiveReadiness(state: state, indexed: indexed)
            self.lastCopyInspection = self.interruptedCopies == nil ? nil : self.now()
            if self.phase == .idle {
                guard self.activeFreeingJobs == 0 else { return }
                // One reading of the remaining time per callback. A deferral keeps the wakes for a later run.
                var deferred = false
                if self.reconciliationRequested {
                    switch self.beginReconciliationIfReady() {
                    case .started:
                        // As in `wake`, the search is dispatched with its grant, so the deferred wakes are spent on it.
                        self.pendingWakes = []
                        return
                    case .deferred: deferred = true
                    case .unavailable: break
                    }
                }
                self.startDueMaintenance()
                if self.maintainingStorage { return }
                if !deferred, self.resumeAutoFreeIfReady() { return }
                if !deferred, !self.pendingWakes.isEmpty, self.automaticArchiveReady {
                    let wakes = self.pendingWakes
                    self.pendingWakes = []
                    self.wake(wakes)
                }
                self.configureAutomation()
                if self.attempt != .automatic { self.completeRefresh(!self.diskFull && self.automaticArchiveReady) }
            }
            self.reconcileHistory()
        }
    }

    private final class HistoryCheck: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        func cancel() { lock.withLock { cancelled = true } }

        func checkCancellation() throws {
            if lock.withLock({ cancelled }) { throw CancellationError() }
        }
    }

    private func reconcileHistory() {
        guard phase == .idle, archiveReady, !exporting, !outstanding.isEmpty, historyCheck == nil, let library else { return }
        let generation = KeeperArchive.privacyGeneration
        if lastReconciledGeneration == generation && lastReconciledOutstanding == outstanding { return }
        let check = HistoryCheck()
        historyCheck = check
        let windows = outstanding
        var hadError = false
        for (offset, saved) in windows.enumerated() {
            work.submit({ try library.remaining(in: saved, checkCancellation: check.checkCancellation) }) { [weak self] result in
                guard let self, self.historyCheck === check else { return }
                do {
                    let gaps = try result.get()
                    let pending = self.journal.history.contains { $0.id == saved.id && $0.needsCoverageReconciliation == true }
                    if pending || gaps != saved.gaps { try self.store.reconcile(saved, remaining: gaps) }
                    self.outstanding = self.journal.outstanding ?? []
                    self.lastOutcome = self.journal.history.last
                } catch {
                    hadError = true
                    self.message = "Saved window coverage could not be verified (\(error))."
                }
                if offset == windows.count - 1 {
                    self.historyCheck = nil
                    if !hadError {
                        self.lastReconciledGeneration = generation
                        self.lastReconciledOutstanding = self.outstanding
                    }
                }
            }
        }
    }

    private func cancelHistoryCheck() {
        historyCheck?.cancel()
        historyCheck = nil
    }

    func cancelExport() {
        guard exporting, let cancel = exportCancel else { return }
        cancel.cancel()
        if let current = exportProgress {
            exportProgress = ExportProgress(completed: current.completed, total: current.total, stage: "Cancelling export…")
        }
    }

    func exportArchive(documents: URL, complete: Bool = false) {
        guard phase == .idle, activeFreeingJobs == 0, !maintainingStorage, !exporting, let library else {
            exportMessage = "Export could not start. Wait for the archive to be ready and other work to finish, then retry."
            return
        }
        cancelHistoryCheck()
        let staging = store.directory.appending(path: "ExportStaging", directoryHint: .isDirectory)
        do {
            let extra = ["sync-journal.json": try JSONEncoder.keeper.encode(store.journal)]
            let cancel = ExportCancellation()
            exportCancel = cancel
            exportMessage = nil
            exportProgress = ExportProgress(completed: 0, total: summary.pages, stage: "Checking archive…")
            exporting = true
            work.submit({
                try library.export(
                    documents: documents,
                    staging: staging,
                    extra: extra,
                    complete: complete,
                    isCancelled: { cancel.isCancelled() },
                    onProgress: { [weak self] completed, total, stage in
                        guard cancel.shouldPublish(stage: stage, completed: completed, total: total) else { return }
                        DispatchQueue.main.async {
                            guard let self, self.exportCancel === cancel, self.exporting else { return }
                            self.exportProgress = ExportProgress(completed: completed, total: total, stage: stage)
                        }
                    }
                )
            }) { [weak self] result in
                guard let self else { return }
                self.exportCancel = nil
                self.exportProgress = nil
                self.exporting = false
                defer { self.continueRecordingUpdate() }
                // A stopped record found during the export is retired now.
                if self.phase == .idle { _ = self.retireStoppedRecord() }
                self.dispatchKeptTap()
                self.startDueMaintenance()
                // The export held the archive. Deferred wakes retry through `wake`. Otherwise a storage check
                // queued meanwhile, such as the owner's Sync now, retries once here through the same gates and
                // grant; with automatic sync off no later wake or timer would check it.
                if !self.pendingWakes.isEmpty { self.wake(self.pendingWakes) }
                else if self.reconciliationRequested { _ = self.beginReconciliationIfReady() }
                do {
                    let folder = try result.get()
                    self.storageRevision += 1
                    self.exportMessage = "Exported to Files › On My iPhone › \(KeeperAppName.display) › Exports › \(folder.lastPathComponent)."
                } catch KeeperArchiveError.exportCancelled {
                    self.exportMessage = "Export cancelled."
                } catch { self.exportMessage = "Export failed: \(error.localizedDescription)" }
            }
        } catch {
            exportCancel = nil
            exportProgress = nil
            exportMessage = "Export failed: \(error.localizedDescription)"
        }
    }

    private func backgroundTaskExpired() {
        if canContinueStreamingInBackground {
            backgroundDeadline?.cancel()
            backgroundDeadline = nil
            background?.end()
            recordBluetoothDiagnostic(detail: "Background task window ended; continuing sync over Bluetooth")
            return
        }
        backgroundTimeExpiring()
    }

    func backgroundTimeExpiring() {
        pauseRecordingUpdate()
        clockRetryPending = false
        manualReconnectRetries = 0
        retryAfterStall = false
        suspendFreeing()
        if attempt == .automatic || returningBatch != nil, case .cleanup = purpose {
            recoveryExpired = true
            if phase == .finding || phase == .connecting {
                // Expiration before GATT is ready says nothing about the link,
                // even if the radio has already delivered .linked.
                outOfRange = .expired
                automaticCleanupUsed = true
                end("Waiting for more background time to reconnect.")
            }
            return
        }
        if phase == .receiving {
            stopBatch(reason: "Background time expired. Tap Sync now to resume.")
        } else if (purpose == .sync || purpose == .reconcile || activeAutoFree != nil) && [.finding, .choosing, .connecting, .checkingStatus].contains(phase) {
            if (phase == .finding || (phase == .connecting && !linked)) && radio.unavailable == nil { outOfRange = .expired }
            cancel()
        }
    }

    /// The time left before `backgroundTimeExpiring` must stop the attempt, if iOS limits it.
    private func searchTime(_ remaining: TimeInterval?) -> TimeInterval? {
        guard let remaining, remaining.isFinite, remaining < 86_400 else { return nil }
        // Reserve the normal handshake timeout while iOS still grants execution time.
        return remaining - timing.stop - 1
    }

    /// The background time for an automatic search, read once. The decision to search and the search's
    /// deadline both use this reading. `remaining` is nil when iOS does not limit execution.
    private struct BackgroundGrant { let remaining: TimeInterval? }

    /// iOS can wake Keeper with too little time left to search. Spending that wake would say nothing about
    /// range and would consume the recorder's return, so the wake stays pending for the next execution.
    private func backgroundGrant() -> BackgroundGrant? {
        guard let background else { return BackgroundGrant(remaining: nil) }
        background.begin { [weak self] in self?.backgroundTaskExpired() }
        let remaining = background.remainingBackgroundTime
        if let time = searchTime(remaining), time < timing.minimumSearch {
            background.end()
            return nil
        }
        return BackgroundGrant(remaining: remaining)
    }

    func sceneBackgroundTimeChanged(remaining: TimeInterval?) {
        backgroundDeadline?.cancel()
        backgroundDeadline = nil
        guard let delay = searchTime(remaining),
              phase == .receiving || phase == .checkingStatus || phase == .connecting
                || phase == .freeing || (phase == .finding && (attempt == .automatic || purpose == .reconcile || activeAutoFree != nil)) else { return }
        if delay <= 0 { backgroundTaskExpired() }
        else {
            backgroundDeadline = scheduler.after(delay) { [weak self] in self?.backgroundTaskExpired() }
        }
    }

    // MARK: Phone storage

    func storageUsage() async throws -> KeeperStorageUsage {
        guard let storage else { throw KeeperArchiveError.notIndexed }
        // Don't make Archive storage usage wait minutes behind background saved-window reconciliation.
        cancelHistoryCheck()
        // A usage read must see the receipt and local unlink on the same side of an offload.
        return try await withCheckedThrowingContinuation { waiter in
            work.submit({ try storage.usage() }) { waiter.resume(with: $0) }
        }
    }

    private var canMaintainStorage: Bool {
        recordingDatesComplete && phase == .idle && protectedDataAvailable && journalProblem == nil && !recoveryNeeded &&
            journal.active == nil && !exporting && !storagePending && reserved == nil && activeFreeingJobs == 0
    }

    private func startDueMaintenance() {
        guard phase == .idle, !maintainingStorage, activeFreeingJobs == 0 else { return }
        if maintenanceDue, archiveReady, canMaintainStorage {
            startMaintenance(until: Date(timeIntervalSinceNow: 5), progress: Foundation.Progress(totalUnitCount: 1))
        } else if archiveChanged && recordingDates.complete {
            archiveChanged = false
            library?.notifyConsumers()
        }
    }

    /// A charging wake and post-sync work can join the same transaction. Ownership lasts
    /// until the serial queue returns, even if iOS expires a background task mid-page.
    func backgroundStorageMaintenance(until deadline: Date) async throws -> Bool {
        _ = try await archiveForProcessing()
        try Task.checkCancellation()
        guard protectedDataAvailable, storage != nil, deadline > Date(),
              maintainingStorage || canMaintainStorage else { return false }
        let progress = maintenanceProgress ?? Foundation.Progress(totalUnitCount: 1)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { waiter in
                maintenanceWaiters.append(waiter)
                if !maintainingStorage { startMaintenance(until: deadline, progress: progress) }
            }
        } onCancel: { progress.cancel() }
    }

    var canClearReviewEvidence: Bool {
        phase == .idle && archiveReady && protectedDataAvailable && !exporting &&
            !maintainingStorage && !clearingReviewEvidence && summary.hasNonPendingEvidence
    }

    func inspectReviewEvidence() async -> KeeperArchive.ReviewEvidenceSummary {
        guard let library else {
            return KeeperArchive.ReviewEvidenceSummary(
                unverifiedCount: 0, conflictCount: 0, quarantineCount: 0,
                pendingCount: 0, sampledUnverified: 0, groups: []
            )
        }
        cancelHistoryCheck()
        return await withCheckedContinuation { waiter in
            work.submit({ library.reviewEvidenceSummary(limit: 250) }) { result in
                switch result {
                case .success(let summary): waiter.resume(returning: summary)
                case .failure:
                    waiter.resume(returning: KeeperArchive.ReviewEvidenceSummary(
                        unverifiedCount: 0, conflictCount: 0, quarantineCount: 0,
                        pendingCount: 0, sampledUnverified: 0, groups: []
                    ))
                }
            }
        }
    }

    func clearReviewEvidence() {
        guard canClearReviewEvidence, let library else { return }
        cancelHistoryCheck()
        clearingReviewEvidence = true
        reviewEvidenceMessage = nil
        work.submit({ try library.clearReviewEvidence() }) { [weak self] result in
            guard let self else { return }
            self.clearingReviewEvidence = false
            switch result {
            case .success(let removed):
                self.reviewEvidenceMessage = removed > 0
                    ? "Cleared \(removed.formatted()) review file(s). Verified recordings are untouched."
                    : "No review files to clear."
                self.storageRevision += 1
                if self.recordingDates.complete { library.notifyConsumers() }
                self.refreshSummary()
            case .failure(let error):
                self.reviewEvidenceMessage = "Could not clear review files: \(error.localizedDescription)"
            }
        }
    }

    var canRunStorageMaintenanceNow: Bool {
        canMaintainStorage && archiveReady && !maintainingStorage && storage != nil
    }

    func runStorageMaintenanceNow() {
        guard canRunStorageMaintenanceNow else { return }
        cancelHistoryCheck()
        maintenanceProblem = nil
        maintenanceMessage = nil
        startMaintenance(until: Date(timeIntervalSinceNow: 600), progress: Foundation.Progress(totalUnitCount: 1), userInitiated: true)
    }

    func cancelStorageMaintenance() {
        maintenanceProgress?.cancel()
    }

    private func startMaintenance(until deadline: Date, progress: Foundation.Progress, userInitiated: Bool = false) {
        guard let storage, let library else { return }
        maintenanceDue = false
        maintenanceProgress = progress
        if userInitiated {
            maintenanceOutcome = KeeperMaintenanceOutcome(checked: 0, total: summary.pages, offloaded: 0, awaitingUpload: 0)
        }
        // Publish the committed sync and its maintenance in a single consumer update.
        archiveChanged = false
        let throttle = ExportCancellation()
        work.submit({
            try storage.runMaintenance(
                deadline: deadline,
                shouldContinue: { !progress.isCancelled },
                onProgress: { [weak self] outcome in
                    guard userInitiated,
                          throttle.shouldPublish(stage: "offload", completed: outcome.checked, total: outcome.total) else { return }
                    DispatchQueue.main.async {
                        guard let self, self.maintainingStorage else { return }
                        self.maintenanceOutcome = outcome
                    }
                }
            )
        }) { result in
            self.maintenanceProgress = nil
            self.maintenanceOutcome = nil
            let success: Bool
            switch result {
            case .success(let outcome):
                success = !progress.isCancelled
                self.maintenanceProblem = nil
                if userInitiated {
                    if progress.isCancelled {
                        self.maintenanceMessage = outcome.offloaded > 0
                            ? "Stopped after offloading \(outcome.offloaded.formatted()) pages to cloud."
                            : "Offload stopped."
                    } else if outcome.offloaded > 0 && outcome.awaitingUpload > 0 {
                        self.maintenanceMessage = "Offloaded \(outcome.offloaded.formatted()) pages and staged \(outcome.awaitingUpload.formatted()) more for iCloud upload. Tap again once iCloud finishes uploading to free their iPhone space."
                    } else if outcome.offloaded > 0 {
                        self.maintenanceMessage = "Offloaded \(outcome.offloaded.formatted()) pages to cloud."
                    } else if outcome.awaitingUpload > 0 {
                        self.maintenanceMessage = "Staged \(outcome.awaitingUpload.formatted()) pages for iCloud Drive upload. Once iCloud finishes uploading, tap Offload older recordings now again to free their iPhone space."
                    } else if self.summary.recoveredPendingFiles > 0 {
                        self.maintenanceMessage = "No recordings moved. Keep the interrupted saves on this iPhone. Open Archive › Check saved copies to see their status."
                    } else if self.summary.hasNonPendingEvidence {
                        self.maintenanceMessage = "No recordings moved. Check Archive › Review skipped files."
                    } else {
                        self.maintenanceMessage = "No recordings older than your retention window needed offloading."
                    }
                }
            case .failure(let error):
                success = false
                self.maintenanceProblem = error.localizedDescription
            }
            // An earlier page may already have committed even when a later page failed.
            self.storageRevision += 1
            library.notifyConsumers()
            let waiters = self.maintenanceWaiters
            self.maintenanceWaiters.removeAll()
            for waiter in waiters { waiter.resume(returning: success) }
            self.refreshSummary()
        }
    }

    // MARK: Storage freeing

    private func installFreeing(for library: KeeperArchive) {
        guard freeing == nil, let makeFreeing else { return }
        do {
            let coordinator = try makeFreeing(library) { [weak self] detail in
                self?.storageFreeingNotice = detail
                self?.alertStorageFreeing(detail)
                self?.refreshFreeingState()
            }
            freeing = coordinator
            // A lock deferred while no coordinator was installed is recorded before anything reads its state.
            let applied = applyPendingStorageLock()
            // A retirement that blocked syncing can now succeed; a launch it held back then continues.
            let blocked = retirementBlocked
            let retired = phase == .idle && !exporting ? retireStoppedRecord() : true
            refreshFreeingState()
            // A failure notice from either step stays shown; the coordinator's own notice does not replace it.
            if applied && retired {
                if !autoFreeAfterSync || storageTrialPassed || storagePending {
                    storageFreeingNotice = coordinator.notice
                }
                if let notice = coordinator.notice, notice.contains("locked") { alertStorageFreeing(notice) }
            }
            reconciliationRequested = coordinator.needsReconciliation
            if blocked, retired, phase == .idle { launch() }
        } catch {
            storageFreeingNotice = "Storage freeing unavailable: \(error.localizedDescription)"
        }
    }

    private func refreshFreeingState() {
        qualifiedStorageDevice = freeing?.qualifiedDevice
        storagePending = freeing?.needsReconciliation == true
        if !storagePending { nextReconciliation = nil; reconciliationRequested = false; ownerRequestedReconciliation = false }
        ownerWantsStorageFreeing = freeing?.ownerWantsAutomatic == true
    }

    func setAutomaticStorageFreeing(_ enabled: Bool) {
        guard let freeing else { return }
        if enabled && maintainingStorage {
            storageFreeingNotice = "Wait for iPhone storage maintenance to finish, then turn on automatic freeing."
            return
        }
        do { try freeing.setAutomatic(enabled, for: pendant?.id) }
        catch { storageFreeingNotice = "Storage freeing setting could not be saved: \(error.localizedDescription)" }
        refreshFreeingState()
    }

    func startStorageTrial() {
        // The reload retires a stopped record and applies its lock first, so a lock it finds blocks this trial.
        reloadJournal()
        guard canStartStorageTrial, let id = pendant?.id else { return }
        trialRecorder = id
        syncNow()
        if phase == .idle { trialRecorder = nil } else { storageTrialStarted = true }
    }

    private var autoFreeSettingURL: URL { store.directory.appending(path: "auto-free-setting.json") }

    private func loadAutoFreeSetting() {
        guard let bytes = try? Data(contentsOf: autoFreeSettingURL),
              let saved = try? JSONDecoder.keeper.decode(AutoFreeSetting.self, from: bytes) else {
            autoFreeAfterSync = false
            return
        }
        autoFreeAfterSync = saved.enabled
        waitingAutoFree = saved.enabled ? saved.retry : nil
    }

    private func saveAutoFree(_ enabled: Bool, retry: AutoFreeRetry?) throws {
        let setting = AutoFreeSetting(enabled: enabled, retry: retry)
        try SyncJournalStore.prepare(store.directory, policy: store.policy)
        try store.policy.writeSyncMetadata(JSONEncoder.keeper.encode(setting), to: autoFreeSettingURL)
        waitingAutoFree = retry
        autoFreeAfterSync = enabled
    }

    private func deferAutoFree(_ retry: AutoFreeRetry) {
        guard usesBacklogAutoFree, retry.limit(for: journal.history.last) != nil,
              !backlogWriteUnconfirmed, !anomalyReported, !sawUnresolvedFragment, batchProblem == nil,
              !storagePending, !reconciliationBlocked, !storageTrialStarted else { return }
        do {
            try saveAutoFree(true, retry: retry)
            storageFreeingNotice = "Auto-free will check the saved recordings again after unlock."
            recordBluetoothDiagnostic(detail: "Auto-free waiting for unlock")
        } catch {
            storageFreeingNotice = "Couldn’t save the Auto-free check. Keeper will try again after the next sync."
        }
    }

    /// Consume the hint before connecting. A fresh, downloads-off status and a new archive
    /// check are required even if the phone was already unlocked when the download finished.
    private func resumeAutoFreeIfReady() -> Bool {
        guard let retry = waitingAutoFree, launched || foreground,
              phase == .idle, activeFreeingJobs == 0, protectedDataAvailable, archiveReady,
              !archiveOpening, !recoveringArchive, !maintainingStorage, !exporting,
              journalProblem == nil, libraryProblem == nil, !recoveryNeeded, journal.active == nil,
              !storagePending, !reconciliationBlocked, makeFreeing == nil || freeingAvailable else { return false }
        let eligible = usesBacklogAutoFree && !storageTrialStarted && pendant?.id == retry.recorder &&
            !ioFaulted && !diskFull && !summary.hasNonPendingEvidence && retry.limit(for: journal.history.last) != nil
        let grant = eligible ? backgroundGrant() : nil
        if eligible && grant == nil { return false }
        do { try saveAutoFree(autoFreeAfterSync, retry: nil) }
        catch {
            if eligible { background?.end() }
            storageFreeingNotice = "Couldn’t update the Auto-free check. No space was freed."
            return false
        }
        guard eligible else { return false }
        // This is a standalone storage check like reconciliation. Counting it as an automatic
        // download would charge a connection failure to sync backoff or overwrite a successful sync.
        attempt = nil
        automaticCleanupUsed = false
        manualReconnectRetries = 0
        activeManualRetryLabel = nil
        pendingWakes.remove(.unlock)
        resetBacklogSessionState(automatic: true)
        activeAutoFree = retry
        storageFreeingNotice = "Checking saved recordings after unlock…"
        recordBluetoothDiagnostic(detail: "Rechecking Auto-free after unlock")
        begin(.freeBacklog, grant: grant)
        return true
    }

    func setAutoFreeAfterSync(_ enabled: Bool) {
        if enabled && (isBusy || !canToggleAutoFreeAfterSync) {
            storageFreeingNotice = "Wait for the archive to be ready and current work to finish, then turn on automatic freeing."
            return
        }
        if !enabled && isBusy {
            // A tap can arrive after the UI last checked the gate, including
            // after STOP or the start of a supervised storage operation.
            guard canToggleAutoFreeAfterSync else {
                storageFreeingNotice = "Auto-free hasn’t changed. Try again after the current step finishes."
                return
            }
            // Disabling the backlog path must not select the other storage
            // path at STOP. Clear the lock hint too, so a failed preference
            // write cannot schedule this batch for another try after unlock.
            suppressStorageWork = true
            lockedDuringSync = false
        }
        do {
            try saveAutoFree(enabled, retry: nil)
            storageFreeingNotice = enabled
                ? "Auto-free is on. Keeper checks the saved copies on this iPhone and keeps at least the newest 64 pages on your Pendant."
                : "Automatic storage freeing is off."
        } catch {
            storageFreeingNotice = "Automatic storage freeing setting could not be saved: \(error.localizedDescription)"
        }
    }

    private func resetBacklogSessionState(automatic: Bool, prefix: String? = nil) {
        backlogFreeingProgress = nil
        backlogSessionFreed = 0
        backlogSessionTarget = nil
        backlogInitialOldest = nil
        backlogMaxChunk = 256
        backlogZeroProgressRetries = 0
        backlogTotalRetries = 0
        backlogUserCancelled = false
        backlogProgressThisConnection = false
        activeAutoFree = nil
        backlogWriteUnconfirmed = false
        backlogAutomatic = automatic
        autoBacklogFreePrefix = prefix
    }

    func freeArchivedPendantStorage() {
        reloadJournal()
        guard canFreeArchivedBacklog else {
            if phase == .idle, let reason = manualFreeBlock { message = reason }
            return
        }
        attempt = .manual
        automaticCleanupUsed = false
        lastInterruptionDetail = nil
        activeManualRetryLabel = nil
        manualReconnectRetries = 0
        storageFreeingNotice = nil
        resetBacklogSessionState(automatic: false)
        begin(.freeBacklog)
    }

    func setStorageForeground(_ active: Bool) {
        foreground = active
        radio.searchForeground = active
        if active, let current = progress { setProgress(current, forceDisplay: true) }
        if !active {
            if syncAfterExport { keptTapDropped = true }
            syncAfterExport = false
        }
        if !active, trialRecorder != nil { suspendFreeing() }
    }

    /// The owner's tap kept during an export, once nothing holds it back. A failed retirement keeps it for Retry.
    private func dispatchKeptTap() {
        guard syncAfterExport, foreground, !exporting, phase == .idle else { return }
        syncNow()
        // Spent once the record it waited for is retired, whatever the attempt then did; kept only while that fails.
        if journal.active?.batchMayBeActive != false { syncAfterExport = false }
    }

    private func suspendFreeing() {
        suppressStorageWork = true
        trialRecorder = nil
        guard let reserved else { return }
        reserved.invalidate(CancellationError())
        freeingJob?.cancel()
        if phase == .receiving { stopBatch(reason: "Storage verification was interrupted.") }
    }

    private func requestReconciliation() -> Bool {
        guard storagePending, !recoveryNeeded else { return false }
        reconciliationRequested = true
        ownerRequestedReconciliation = true
        // A pending storage-freeing lock blocks the check. The owner's request is kept for when the lock is recorded,
        // and this Sync now is an ordinary capture, as when storage freeing is unavailable.
        if reconciliationBlocked { return false }
        _ = beginReconciliationIfReady()
        return true
    }

    /// No check can start: a storage-freeing lock is pending, or the coordinator's own state save failed. A faulted
    /// coordinator refuses every check until a fresh launch opens it again, as on `main`; until then the request is
    /// kept and syncing is an ordinary capture.
    private var reconciliationBlocked: Bool { storageLockOutstanding || freeing?.faulted == true }

    private enum ReconciliationStart {
        case started
        /// Too little background time to search. The request and the reconciliation schedule are unchanged.
        case deferred
        /// Not possible now, such as while the archive is unavailable or an automatic check waits out a real
        /// fault's backoff. The request waits.
        case unavailable
    }

    private func beginReconciliationIfReady() -> ReconciliationStart {
        // Nothing is written while an export or maintenance holds the archive; each retries the request when it ends.
        guard phase == .idle, activeFreeingJobs == 0, !maintainingStorage, !exporting else { return .unavailable }
        // Retired before the checks below, as `begin` would: a lock its hold creates keeps the request waiting.
        retireStoppedRecord()
        guard storagePending, freeingAvailable, !reconciliationBlocked, !recoveryNeeded, journalProblem == nil, archiveReady,
              protectedDataAvailable, let scope = freeing?.pendingScope,
              UUID(uuidString: scope.device) != nil else { return .unavailable }
        guard ownerRequestedReconciliation || !backoffPending else { return .unavailable }
        // The same minimum search window as an automatic sync, from a single reading. A search that expires
        // before it can find the link says nothing, and it must not push back the next reconciliation.
        guard let grant = backgroundGrant() else { return .deferred }
        // Every path that dispatches the search spends the pending wakes on it, including the owner's.
        pendingWakes = []
        reconciliationRequested = false
        ownerRequestedReconciliation = false
        nextReconciliation = now().addingTimeInterval(300)
        automaticCleanupUsed = false
        begin(.reconcile, grant: grant)
        return .started
    }

    private func reserve(_ scope: PageScope, allowBacklogStatus: Bool = false, timeout: TimeInterval? = nil) -> KeeperFreeingConnection {
        cancelTimer()
        phase = .freeing
        let link = KeeperFreeingConnection(scope: scope, generation: connection, radio: radio,
                                           scheduler: scheduler, timeout: timeout ?? timing.status,
                                           allowBacklogStatus: allowBacklogStatus)
        reserved = link
        return link
    }

    private func requireResolvedFragments(at decision: String) throws {
        guard fragmentsResolved(at: decision) else {
            throw StorageFreeingError.unexpectedDelivery(batchProblem ?? "Unfinished message at \(decision).")
        }
    }

    private func checkReservation(_ link: KeeperFreeingConnection, supervised: Bool = false) throws {
        try Task.checkCancellation()
        guard !maintainingStorage, reserved === link, link.generation == connection, target?.uuidString == link.scope.device,
              !radioClosed, freeingAvailable, !storageLockOutstanding, protectedDataAvailable, !suppressStorageWork,
              !supervised || (foreground && trialRecorder == target) else { throw CancellationError() }
        if let error = link.failure { throw error }
    }

    private func runFreeing(_ link: KeeperFreeingConnection, operation: @escaping @MainActor () async throws -> Void) {
        message = "Checking archived pages and Pendant storage…"
        activeFreeingJobs += 1
        freeingJob = Task { [weak self] in
            guard let self else { return }
            defer {
                self.activeFreeingJobs -= 1
                if self.activeFreeingJobs == 0 {
                    self.refreshFreeingState()
                    self.configureAutomation()
                    self.startDueMaintenance()
                    self.refreshSummary()
                }
            }
            let priorNotice = self.storageFreeingNotice
            do {
                try self.checkReservation(link)
                try await operation()
            } catch StorageFreeingError.recordingGrew {
                if self.reserved === link, self.storageFreeingNotice == priorNotice {
                    self.storageFreeingNotice = "The Pendant recorded new pages. Storage freeing will wait for the next sync."
                }
            } catch {
                if self.reserved === link, self.storageFreeingNotice == priorNotice {
                    self.storageFreeingNotice = "Storage freeing deferred: \(error.localizedDescription)"
                }
            }
            self.refreshFreeingState()
            guard self.reserved === link else { return }
            // A failed follow-up must still complete its STOP handshake.
            if self.phase == .receiving { self.stopBatch(reason: "Storage verification interrupted."); return }
            if self.phase == .stopping { return }
            self.end(self.lastOutcome?.result == .complete ? "Sync complete." : "Storage check finished.")
        }
    }

    private func observeFollowingBatch(_ after: StorageFreeingStatus, on link: KeeperFreeingConnection) async throws -> StorageFreeingBatch {
        try checkReservation(link)
        guard phase == .freeing, !recoveryNeeded, journal.active == nil, let target,
              after.connection == connection, after.scope == link.scope else { throw StorageFreeingError.wrongConnection }
        let s = after.state
        return try await link.observe {
            try startBatch(state: s, target: target)
        }
    }

    private func checkBacklogReservation(_ link: KeeperFreeingConnection) throws {
        try Task.checkCancellation()
        guard !maintainingStorage, reserved === link, link.generation == connection,
              target?.uuidString == link.scope.device, !radioClosed,
              archiveReady, protectedDataAvailable, !suppressStorageWork, !backlogUserCancelled,
              !sawUnresolvedFragment, !anomalyReported, batchProblem == nil, !reconciliationBlocked,
              !storagePending, !exporting, !recoveryNeeded, journalProblem == nil, libraryProblem == nil,
              !ioFaulted, !diskFull, !summary.hasNonPendingEvidence,
              backlogAutomatic || summary.recoveredPendingFiles == 0,
              !backlogAutomatic || (usesBacklogAutoFree && activeAutoFree != nil) else {
            throw CancellationError()
        }
        if let error = link.failure { throw error }
    }

    private func pauseScheduler(seconds: Double) async throws {
        try Task.checkCancellation()
        final class WaitState: @unchecked Sendable {
            var cancelled = false
            var timer: (any SyncTimer)?
            var continuation: CheckedContinuation<Void, Error>?
        }
        let state = WaitState()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if state.cancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                state.continuation = continuation
                state.timer = scheduler.after(seconds) {
                    let waiter = state.continuation
                    state.continuation = nil
                    state.timer = nil
                    waiter?.resume()
                }
            }
        } onCancel: {
            Task { @MainActor in
                state.cancelled = true
                state.timer?.cancel()
                state.timer = nil
                let waiter = state.continuation
                state.continuation = nil
                waiter?.resume(throwing: CancellationError())
            }
        }
    }

    private var canAutoRetryBacklog: Bool {
        let maxRetries = foreground ? 60 : 3
        return purpose == .freeBacklog && !backlogUserCancelled && protectedDataAvailable && archiveReady &&
            (!backlogAutomatic || !backlogWriteUnconfirmed) &&
            !suppressStorageWork && !maintainingStorage && !exporting &&
            backlogZeroProgressRetries < 5 && backlogTotalRetries < maxRetries
    }

    private func formatBacklogFinalMessage(_ notice: String) -> String {
        if let prefix = autoBacklogFreePrefix, !prefix.isEmpty { return "\(prefix) \(notice)" }
        return notice
    }

    private func runBacklogFreeing(_ link: KeeperFreeingConnection, target: UUID, library: KeeperArchive) {
        let keepMargin: UInt32 = 64
        message = backlogSessionFreed > 0
            ? "Reconnected — checking Pendant storage (\(backlogSessionFreed.formatted()) freed so far)…"
            : "Reading Pendant storage status…"
        backlogProgressThisConnection = false
        activeFreeingJobs += 1
        freeingJob = Task { [weak self] in
            guard let self else { return }
            var freedThisRun = 0
            var shouldAutoRetry = false
            defer {
                if self.phase == .idle || self.purpose != .freeBacklog {
                    self.backlogFreeingProgress = nil
                }
                self.activeFreeingJobs -= 1
                if self.activeFreeingJobs == 0 {
                    self.refreshFreeingState()
                    self.configureAutomation()
                    self.startDueMaintenance()
                    self.refreshSummary()
                }
            }
            var finalMessage = "Finished checking Pendant storage."
            do {
                try self.checkBacklogReservation(link)
                var currentStatus = try await link.readStatus()
                self.pairingAnswered(on: link)
                try self.checkBacklogReservation(link)
                self.automation?.observeStorage(freePages: currentStatus.state.freePages,
                                                totalPages: currentStatus.state.totalPages, at: self.now(), recorder: target)

                guard let initialStored = currentStatus.storedRange else {
                    let verb = self.backlogAutomatic ? "Auto-freed" : "Freed"
                    let notice = self.backlogSessionFreed > 0
                        ? "\(verb) \(self.backlogSessionFreed.formatted()) archived pages on Pendant (100% free)."
                        : "Your Pendant has no stored pages to free."
                    self.storageFreeingNotice = notice
                    finalMessage = self.formatBacklogFinalMessage(notice)
                    if self.reserved === link { self.end(finalMessage) }
                    return
                }
                guard UInt64(initialStored.upperBound) - UInt64(initialStored.lowerBound) >= UInt64(keepMargin) else {
                    let verb = self.backlogAutomatic ? "Auto-freed" : "Freed"
                    let totalSlots = max(1, currentStatus.state.totalPages)
                    let percentFree = BacklogFreeingProgress.percent(free: currentStatus.state.freePages, total: totalSlots)
                    let notice = self.backlogSessionFreed > 0
                        ? "\(verb) \(self.backlogSessionFreed.formatted()) archived pages on Pendant. \(initialStored.count.formatted()) pages remain (\(percentFree) free)."
                        : "Your Pendant only has \(initialStored.count.formatted()) stored pages (keeping the newest \(keepMargin))."
                    self.storageFreeingNotice = notice
                    finalMessage = self.formatBacklogFinalMessage(notice)
                    if self.reserved === link { self.end(finalMessage) }
                    return
                }

                var maxUpTo = initialStored.upperBound - keepMargin
                if let retry = self.activeAutoFree {
                    guard retry.matches(currentStatus), let limit = retry.limit(for: self.journal.history.last) else {
                        throw StorageFreeingError.noLongerEligible
                    }
                    maxUpTo = min(maxUpTo, limit)
                }
                self.message = "Checking archived pages on this iPhone…"
                let device = target.uuidString
                let sessionLimit = currentStatus.state.session
                let scanRange = initialStored.lowerBound...maxUpTo
                // The original window must be complete and clean. The only allowed growth
                // is confirmed recording beyond it, excluded by retry.limit and the margin.
                let observedSync = self.backlogAutomatic && self.activeAutoFree?.completedBatch == true
                    ? self.activeAutoFree?.sync : nil
                if let observedSync, self.summary.recoveredPendingFiles > 0 { self.pendingCheckSync = observedSync }
                let plan: KeeperBacklogPlan = try await withCheckedThrowingContinuation { waiter in
                    self.work.submit({
                        try KeeperFreeing.prepareBacklogPlan(archive: library.archive, device: device,
                                                             epoch: KeeperArchive.epoch,
                                                             sessionLimit: sessionLimit, range: scanRange,
                                                             completedSyncStatusCopies: observedSync.flatMap { library.statusCopies(for: $0) })
                    }) { waiter.resume(with: $0) }
                }
                try self.checkBacklogReservation(link)
                if plan.verifiedPendingCount > 0 {
                    self.recordBluetoothDiagnostic(detail: "Auto-free verified \(plan.verifiedPendingCount) interrupted writes against local copies")
                }

                guard let eligibleUpTo = plan.eligibleUpTo, plan.eligibleCount > 0 else {
                    let totalSlots = max(1, currentStatus.state.totalPages)
                    let percentFree = BacklogFreeingProgress.percent(free: currentStatus.state.freePages, total: totalSlots)
                    let oldest = initialStored.lowerBound
                    let explanation = plan.oldestIssue?.explanation(page: oldest)
                        ?? "Keeper couldn’t verify a unique saved copy of page \(oldest.formatted())."
                    let result = self.backlogSessionFreed > 0
                        ? "Freed \(self.backlogSessionFreed.formatted()) archived pages on Pendant (\(percentFree) free) before stopping."
                        : "Nothing was cleared."
                    finalMessage = "\(explanation) The Pendant can only clear pages in order. \(result)"
                    if let observedSync, let issue = plan.oldestIssue, let automation = self.automation,
                       self.backlogSessionFreed == 0,
                       !self.backlogWriteUnconfirmed, self.lastOutcome?.id == observedSync,
                       self.lastOutcome?.window?.oldest == oldest {
                        automation.noteOldestPageStop(.init(recorder: target, sync: observedSync, page: oldest,
                                                            checked: self.now(), reason: issue.rawValue,
                                                            formatBuild: AutoSyncScheduler.OldestPageStop.currentBuild))
                        // Render the scoped explanation only while it still applies,
                        // never as a stale text notice under the next download.
                        self.storageFreeingNotice = nil
                        self.recordBluetoothDiagnostic(detail: "Oldest page check stopped: \(issue.rawValue)")
                        finalMessage = self.formatBacklogFinalMessage("The oldest page is still on the Pendant.")
                    } else {
                        self.storageFreeingNotice = finalMessage
                    }
                    if self.reserved === link { self.end(finalMessage) }
                    return
                }

                if let startOldest = self.backlogInitialOldest, initialStored.lowerBound > startOldest {
                    let observedFreed = Int(initialStored.lowerBound - startOldest)
                    if observedFreed > self.backlogSessionFreed {
                        self.backlogSessionFreed = observedFreed
                        self.backlogZeroProgressRetries = 0
                    }
                } else if self.backlogInitialOldest == nil {
                    self.backlogInitialOldest = initialStored.lowerBound
                }

                if self.backlogSessionTarget == nil {
                    self.backlogSessionTarget = plan.eligibleCount
                }
                let sessionTarget = max(self.backlogSessionTarget ?? plan.eligibleCount, self.backlogSessionFreed + plan.eligibleCount)
                self.backlogSessionTarget = sessionTarget
                let initialPercentFree = BacklogFreeingProgress.percent(free: currentStatus.state.freePages, total: currentStatus.state.totalPages)
                self.recordBluetoothDiagnostic(detail: "Backlog free start: oldest=\(initialStored.lowerBound), newest=\(currentStatus.state.newest), free=\(currentStatus.state.freePages)/\(currentStatus.state.totalPages), targetUpTo=\(eligibleUpTo) (\(plan.eligibleCount) pages, maxChunk=\(self.backlogMaxChunk))")
                self.backlogFreeingProgress = BacklogFreeingProgress(freed: self.backlogSessionFreed, target: sessionTarget, percentFree: initialPercentFree)
                self.message = "Freeing archived pages on Pendant (\(self.backlogSessionFreed.formatted()) of \(sessionTarget.formatted()) · \(initialPercentFree) free)…"

                var stepIndex = 0
                var haltNotice: String?
                while currentStatus.storedRange.map({ $0.lowerBound <= eligibleUpTo }) == true {
                    try self.checkBacklogReservation(link)
                    if currentStatus.isOlderThan(.seconds(2)) {
                        currentStatus = try await link.readStatus()
                        self.pairingAnswered(on: link)
                        try self.checkBacklogReservation(link)
                        guard currentStatus.storedRange.map({ $0.lowerBound <= eligibleUpTo }) == true else { break }
                    }
                    guard let liveStored = currentStatus.storedRange,
                          UInt64(liveStored.upperBound) - UInt64(liveStored.lowerBound) >= UInt64(keepMargin) else { break }
                    let maxAllowed = min(eligibleUpTo, liveStored.upperBound - keepMargin)
                    guard liveStored.lowerBound <= maxAllowed else { break }
                    // Always run a fast 32-page probe first on each connection, then stay within the safe flash-erase cap.
                    let maxChunk: UInt32 = (stepIndex == 0) ? 32 : self.backlogMaxChunk
                    let remaining = maxAllowed - liveStored.lowerBound
                    let chunkEnd = liveStored.lowerBound + min(remaining, maxChunk - 1)
                    let beforeOldest = liveStored.lowerBound
                    let beforeFree = currentStatus.state.freePages
                    let chunkStarted = ContinuousClock.now

                    if let retry = self.activeAutoFree {
                        guard retry.matches(currentStatus), let limit = retry.limit(for: self.journal.history.last),
                              chunkEnd <= limit else { throw StorageFreeingError.noLongerEligible }
                    }
                    try KeeperFreeing.authorizeBacklogAck(archive: library.archive, status: currentStatus,
                                                          plan: plan, through: chunkEnd,
                                                          keepMargin: keepMargin, on: link) {
                        try self.checkBacklogReservation(link)
                        try self.requireResolvedFragments(at: "the archived storage write")
                        self.backlogWriteUnconfirmed = true
                    }

                    var after = try await link.readStatus()
                    self.pairingAnswered(on: link)
                    var polls = 0
                    while after.state.oldest == beforeOldest && polls < 3 {
                        try self.checkBacklogReservation(link)
                        try await self.pauseScheduler(seconds: 0.5)
                        try self.checkBacklogReservation(link)
                        after = try await link.readStatus()
                        self.pairingAnswered(on: link)
                        polls += 1
                    }
                    try self.checkBacklogReservation(link)

                    let elapsed = chunkStarted.duration(to: .now)
                    let expectedNext = chunkEnd + 1
                    // A reply from a reset recorder or a different window is
                    // not evidence for this write, even if its index lines up.
                    guard after.connection == currentStatus.connection, after.scope == currentStatus.scope,
                          after.state.totalPages == currentStatus.state.totalPages,
                          let remainingStored = after.storedRange,
                          remainingStored.upperBound >= liveStored.upperBound else {
                        throw StorageFreeingError.changedWindow
                    }
                    if after.state.oldest > beforeOldest, after.state.oldest <= expectedNext {
                        self.activeAutoFree?.oldest = after.state.oldest
                        self.backlogWriteUnconfirmed = false
                        let delta = Int(after.state.oldest - beforeOldest)
                        freedThisRun += delta
                        self.backlogSessionFreed += delta
                        self.backlogProgressThisConnection = true
                        self.backlogZeroProgressRetries = 0
                        let date = self.now()
                        var receipt: AutoSyncScheduler.AutoFreeProgress?
                        if self.backlogAutomatic, let retry = self.activeAutoFree, retry.matches(after) {
                            receipt = .init(recorder: target, sync: retry.sync, confirmedAt: date,
                                            freed: self.backlogSessionFreed, remaining: remainingStored.count)
                        }
                        self.automation?.observeStorage(freePages: after.state.freePages, totalPages: after.state.totalPages,
                                                       at: date, recorder: target, autoFreeProgress: receipt)
                        let percentFree = BacklogFreeingProgress.percent(free: after.state.freePages, total: after.state.totalPages)
                        let displayTarget = max(sessionTarget, self.backlogSessionFreed)
                        self.backlogFreeingProgress = BacklogFreeingProgress(freed: self.backlogSessionFreed, target: displayTarget, percentFree: percentFree)
                        self.message = "Freeing archived pages on Pendant (\(self.backlogSessionFreed.formatted()) of \(displayTarget.formatted()) · \(percentFree) free)…"
                    }
                    if after.state.oldest == expectedNext {
                        if stepIndex == 0 {
                            self.recordBluetoothDiagnostic(detail: "Backlog probe confirmed: oldest \(beforeOldest) -> \(after.state.oldest), free \(beforeFree) -> \(after.state.freePages)")
                        } else if elapsed > .seconds(7) && self.backlogMaxChunk > 64 {
                            self.backlogMaxChunk = max(64, self.backlogMaxChunk / 2)
                            self.recordBluetoothDiagnostic(detail: "Backlog chunk took \(elapsed); stepping max chunk down to \(self.backlogMaxChunk)")
                        }
                        stepIndex += 1
                        currentStatus = after
                    } else if after.state.oldest > beforeOldest && after.state.oldest < expectedNext {
                        if self.backlogMaxChunk > 64 {
                            self.backlogMaxChunk = max(64, self.backlogMaxChunk / 2)
                        }
                        self.recordBluetoothDiagnostic(detail: "Backlog chunk partial advance: asked \(chunkEnd), oldest \(beforeOldest) -> \(after.state.oldest), free \(beforeFree) -> \(after.state.freePages), nextMaxChunk=\(self.backlogMaxChunk)")
                        currentStatus = after
                        if after.state.oldest == chunkEnd && chunkEnd == maxAllowed { break }
                    } else if after.state.oldest > expectedNext {
                        let detail = "Stopped early: Pendant advanced oldest to \(after.state.oldest) (past requested \(chunkEnd))."
                        self.recordBluetoothDiagnostic(detail: detail)
                        haltNotice = detail
                        currentStatus = after
                        break
                    } else {
                        let detail = "Stopped: Pendant kept oldest at \(after.state.oldest) after acknowledging up to \(chunkEnd) (free \(after.state.freePages)/\(after.state.totalPages))."
                        self.recordBluetoothDiagnostic(detail: detail)
                        haltNotice = detail
                        currentStatus = after
                        break
                    }
                }

                self.automation?.observeStorage(freePages: currentStatus.state.freePages,
                                                totalPages: currentStatus.state.totalPages, at: self.now(), recorder: target)
                if haltNotice == nil, eligibleUpTo < maxUpTo, currentStatus.state.oldest == eligibleUpTo + 1 {
                    let page = currentStatus.state.oldest
                    haltNotice = "Keeper couldn’t verify page \(page.formatted()). That page and later pages remain on the Pendant."
                    self.recordBluetoothDiagnostic(detail: "Backlog stopped before unverified page \(page)")
                }
                let remainingStored = currentStatus.storedRange?.count ?? 0
                let totalSlots = max(1, currentStatus.state.totalPages)
                let percentFree = BacklogFreeingProgress.percent(free: currentStatus.state.freePages, total: totalSlots)
                let verb = self.backlogAutomatic ? "Auto-freed" : "Freed"
                self.recordBluetoothDiagnostic(detail: "Backlog free finished (\(self.backlogAutomatic ? "auto" : "manual")): freed=\(self.backlogSessionFreed), oldest=\(currentStatus.state.oldest), free=\(currentStatus.state.freePages)/\(currentStatus.state.totalPages)")
                let noticeText: String
                if let haltNotice {
                    noticeText = self.backlogSessionFreed > 0
                        ? "\(verb) \(self.backlogSessionFreed.formatted()) pages. \(haltNotice)"
                        : haltNotice
                } else {
                    noticeText = "\(verb) \(self.backlogSessionFreed.formatted()) archived pages on Pendant. \(remainingStored.formatted()) pages remain (\(percentFree) free)."
                }
                if haltNotice == nil, self.backlogSessionFreed > 0, !self.backlogWriteUnconfirmed,
                   let observedSync, self.activeAutoFree?.matches(currentStatus) == true {
                    let confirmation = AutoSyncScheduler.AutoFreeConfirmation(
                        sync: observedSync, recorder: target, confirmedAt: self.now(), freed: self.backlogSessionFreed,
                        remaining: remainingStored, verifiedFiles: plan.verifiedPendingCount)
                    self.confirmedAutoFree = confirmation
                    self.automation?.noteAutoFree(confirmation)
                    self.rememberClockHint(nil)
                }
                self.storageFreeingNotice = noticeText
                if let prefix = self.autoBacklogFreePrefix, !prefix.isEmpty {
                    finalMessage = "\(prefix) \(noticeText)"
                } else {
                    finalMessage = noticeText
                }
            } catch is CancellationError {
                finalMessage = self.backlogSessionFreed > 0
                    ? "Stopped after freeing \(self.backlogSessionFreed.formatted()) pages on Pendant."
                    : "Storage check stopped. No pages were confirmed freed."
                self.storageFreeingNotice = finalMessage
            } catch StorageTransportError.timedOut {
                if self.canAutoRetryBacklog {
                    shouldAutoRetry = true
                    self.recordBluetoothDiagnostic(detail: "Backlog free timed out after \(self.backlogSessionFreed) total pages (\(freedThisRun) this link); reconnecting with smaller chunks")
                    finalMessage = "Pendant flash erase paused — reconnecting to continue (\(self.backlogSessionFreed.formatted()) freed so far)…"
                } else {
                    self.recordBluetoothDiagnostic(detail: "Backlog free timed out after \(self.backlogSessionFreed) total pages (retries exhausted)")
                    finalMessage = self.backlogSessionFreed > 0
                        ? "Freed \(self.backlogSessionFreed.formatted()) pages before stopping: The recorder did not complete the requested write or status check in time. Tap Free space on Pendant again to finish."
                        : "Could not free Pendant storage: The recorder did not complete the requested write or status check in time."
                    self.storageFreeingNotice = finalMessage
                }
            } catch StorageFreeingError.evidence where self.summary.recoveredPendingFiles > 0 {
                if self.backlogAutomatic, let retry = self.activeAutoFree, retry.completedBatch == true,
                   self.pendingCheckSync == retry.sync, self.backlogSessionFreed == 0,
                   !self.backlogWriteUnconfirmed, !self.summary.hasNonPendingEvidence,
                   self.interruptedCopies?.unresolvedAfterComparison == true {
                    self.automation?.noteInterruptedMismatch(after: retry.sync)
                }
                let progress = self.backlogSessionFreed == 0 ? "No pages were confirmed freed."
                    : "\(self.backlogSessionFreed.formatted()) pages were freed before the check stopped."
                if self.interruptedCopies?.matchesAll == true {
                    finalMessage = "Auto-free paused. \(progress) The interrupted files match, but Keeper couldn’t confirm every copy against this download and the archive index. Keep the files on this iPhone."
                } else {
                    finalMessage = "Auto-free paused. \(progress) Open Pendant → Check saved copies for details. Keep the interrupted files on this iPhone."
                }
                self.recordBluetoothDiagnostic(detail: finalMessage)
                self.storageFreeingNotice = finalMessage
            } catch StorageFreeingError.noLongerEligible where self.backlogAutomatic && self.backlogSessionFreed == 0 {
                finalMessage = "Auto-free paused. The fresh Pendant check didn’t match the completed sync. No pages were confirmed freed. To retry now, sync manually with the Pendant nearby and this iPhone unlocked."
                self.recordBluetoothDiagnostic(detail: finalMessage)
                self.storageFreeingNotice = finalMessage
            } catch StorageFreeingError.unsafePage(let page), StorageFreeingError.missingPage(let page) {
                let progress = self.backlogSessionFreed == 0 ? "No pages were confirmed freed."
                    : "\(self.backlogSessionFreed.formatted()) earlier pages were freed."
                finalMessage = "Keeper couldn’t verify a safe copy of page \(page.formatted()). \(progress) This page and later pages must stay on the Pendant."
                self.recordBluetoothDiagnostic(detail: finalMessage)
                self.storageFreeingNotice = finalMessage
            } catch StorageFreeingError.changedWindow where self.backlogWriteUnconfirmed {
                finalMessage = "The Pendant’s storage changed during the check. Keeper stopped because it couldn’t confirm the last request. Sync again before trying to free more space."
                self.recordBluetoothDiagnostic(detail: "Backlog status changed after a write. Confirmed earlier pages \(self.backlogSessionFreed)")
                self.storageFreeingNotice = finalMessage
            } catch StorageFreeingError.unexpectedStatus where self.backlogSessionFreed == 0 && !self.backlogWriteUnconfirmed {
                finalMessage = "Could not confirm downloads are off on the Pendant. Tap Sync now once, then try again."
                self.recordBluetoothDiagnostic(detail: "Backlog free refused initial status (unexpectedStatus)")
                self.storageFreeingNotice = finalMessage
            } catch {
                self.recordBluetoothDiagnostic(detail: "Backlog free error after \(self.backlogSessionFreed) pages: \(error)")
                finalMessage = self.backlogSessionFreed > 0
                    ? "Freed \(self.backlogSessionFreed.formatted()) pages before stopping: \(error.localizedDescription). Tap Free space on Pendant again to finish."
                    : "Could not free Pendant storage: \(error.localizedDescription)"
                self.storageFreeingNotice = finalMessage
            }
            guard self.reserved === link else { return }
            self.end(finalMessage, retryBacklogAfterDisconnect: shouldAutoRetry)
        }
    }

    private func storageAnomaly(_ detail: String) {
        holdReleaseFailed(detail)
        batchProblem = detail
        suppressStorageWork = true
        anomalyReported = true
        guard protectedDataAvailable, let freeing else {
            guard makeFreeing != nil else { return }
            // No coordinator yet (or none on a locked launch): fail closed. The lock is deferred durably in the
            // journal for the next coordinator to record, and the owner permit is revoked now.
            // One incident for this anomaly, whichever write lands: a journal write that reached the disk and then
            // failed its directory sync must not leave a second incident in memory.
            let incident = UUID()
            do {
                try store.deferStorageLock(detail, incident: incident)
                applyPendingStorageLock()
            } catch {
                // The journal write failed: the permit is still revoked now, on its own. If that fails too, the lock
                // is kept in memory and nothing retires or clears a gate until it applies.
                do { try revokeOwnerPermit() }
                catch { unappliedStorageLock = UnappliedLock(reason: detail, incident: incident) }
                let notice = "Storage freeing locked: \(detail) (\(error))"
                storageFreeingNotice = notice
                alertStorageFreeing(notice)
                return
            }
            storageFreeingNotice = detail
            alertStorageFreeing(detail)
            return
        }
        do { try freeing.reportAnomaly(detail) }
        catch {
            let notice = "Storage freeing locked: \(detail) (\(error))"
            storageFreeingNotice = notice
            alertStorageFreeing(notice)
        }
        refreshFreeingState()
    }

    /// The unverified-batch hold (docs/keeper-downloads-on-recovery.md). A record still held when it is found by a new
    /// process, cleared by OFF (unless this process's own clean replay is queued for release) or retired, locks storage
    /// freeing: the deferred lock and the record's mark in one journal write. Only then may the gate clear or the record
    /// retire. Only the gate clear may wait for this process's pending release: retirement never does.
    /// The gate guards capture and ACK; the lock guards storage freeing. So the gate needs the lock to be durable, not
    /// applied: a lock that reached neither the journal, a coordinator nor the permit is made durable first, and this
    /// throws, leaving the gate and the record as they are, only when that or the hold's write fails. Applying the lock
    /// (the coordinator's record or the permit's removal) may fail without holding the gate: the lock then stays
    /// pending, and storage freeing blocked, until a coordinator records it.
    private func settleHold(_ record: SyncRecord, _ event: String, releaseQueued: Bool = false) throws {
        try persistUnappliedStorageLock()
        // Only a release already queued behind its archive work may be waited for; one still awaiting a message is not.
        let releasing = holdRelease.map { $0.id == record.id && $0.queued && $0.failure == nil } ?? false
        if record.held, !(releaseQueued && releasing), record.holdLocked != true {
            try store.lockHold(record.id, reason: Self.holdReason(event))
            suppressStorageWork = true
            sawUnresolvedFragment = true
        }
        applyPendingStorageLock()
    }

    /// A storage-freeing lock is waiting: in the journal for a coordinator to record, or only in memory. Nothing frees
    /// storage until it is recorded.
    private var storageLockOutstanding: Bool { journal.storageLockIsPending || unappliedStorageLock != nil }

    /// A lock kept only in memory is made durable: recorded by a coordinator, written to the journal or, failing both,
    /// the owner permit removed. Throws, keeping it in memory, when none of these worked.
    private func persistUnappliedStorageLock() throws {
        guard let lock = unappliedStorageLock else { return }
        if protectedDataAvailable, let freeing,
           (try? freeing.reportAnomaly(lock.reason, incident: lock.incident)) != nil {
            refreshFreeingState()
        } else {
            do { try store.deferStorageLock(lock.reason, incident: lock.incident) } catch { try revokeOwnerPermit() }
        }
        unappliedStorageLock = nil
    }

    static func holdReason(_ event: String) -> String {
        "A batch was never verified (\(event)): anything it received before its START was confirmed may have been lost unexamined."
    }

    /// The journal's deferred storage-freeing lock is enforced when a coordinator has recorded it (it is then removed)
    /// or, with no coordinator, when the owner permit is gone (it is kept for the coordinator installed next). Throws
    /// when neither happened; the lock then stays pending. A lock kept only in memory is made durable first.
    /// The coordinator records the lock under its journal incident, once: if removing it from the journal then fails,
    /// that removal is what a retry repeats, and the failure is reported like any other journal write's.
    private func enforcePendingStorageLock() throws {
        try persistUnappliedStorageLock()
        // Either field: a damaged journal may keep the incident without its reason.
        guard journal.storageLockIsPending else { return }
        let reason = journal.storageLockPending ?? SyncJournal.incompleteLockReason
        var unrecorded: Error?
        if protectedDataAvailable, let freeing {
            do { try freeing.reportAnomaly(reason, incident: store.storageLockIncidentForReport()) } catch { unrecorded = error }
            refreshFreeingState()
            if unrecorded == nil {
                do { try store.clearStorageLock() } catch { throw JournalUpdateFailed(underlying: error) }
                // A retry that only cleared the journal replaces the earlier failure notice with the lock's own.
                storageFreeingNotice = freeing.notice
                return
            }
            // Kept for a later report; the permit itself must still go.
        }
        try revokeOwnerPermit()
        // The permit is gone, but the coordinator has not recorded the lock: still reported as not applied.
        if let unrecorded { throw unrecorded }
        if makeFreeing != nil, freeing == nil { storageFreeingNotice = reason }
    }

    private struct JournalUpdateFailed: Error, CustomStringConvertible {
        let underlying: Error
        var description: String { "recorded, but the sync journal could not be updated: \(underlying)" }
    }

    /// Removes the owner permit without a coordinator: through the injected revoker, which needs no open archive, or
    /// the open archive. Throws when neither is available or the removal failed.
    private func revokeOwnerPermit() throws {
        if let revokePermit { try revokePermit() }
        else if let library { try KeeperFreeing.revokePermit(of: library.archive) }
        else { throw StorageFreeingError.unavailable }
    }

    @discardableResult
    private func applyPendingStorageLock() -> Bool {
        do {
            try enforcePendingStorageLock()
            return true
        } catch {
            let notice = "Storage freeing is locked, but the lock could not be applied yet (\(error)). \(KeeperAppName.display) will retry."
            storageFreeingNotice = notice
            alertStorageFreeing(notice)
            return false
        }
    }

    /// A record whose batch was confirmed off but not yet retired: the process ended first, or its hold's lock could
    /// not be saved yet. Retired only through `commit`, which settles the hold first; retried at launch, when a
    /// coordinator is installed and before every attempt, so it never blocks syncing for good.
    @discardableResult
    private func retireStoppedRecord() -> Bool {
        guard let record = journal.active, !record.batchMayBeActive else { return true }
        do {
            try commit(outcome(for: record, result: .interrupted,
                               note: "The app stopped after the Pendant confirmed downloads were off."))
            lastOutcome = journal.history.last
            outstanding = journal.outstanding ?? []
            if retirementBlocked {
                retirementBlocked = false
                if journalProblem == Self.retirementProblem { journalProblem = nil; message = Self.idleHint }
            }
            return true
        } catch {
            let notice = "The last sync could not be closed yet (\(error)). \(KeeperAppName.display) will retry before the next sync."
            storageFreeingNotice = notice
            alertStorageFreeing(notice)
            retirementBlocked = true
            journalProblem = Self.retirementProblem
            message = Self.retirementProblem
            return false
        }
    }

    static let retirementProblem = "The last sync could not be closed. Unlock the iPhone and tap Retry. Syncing is blocked until then."

    /// Presentation only: the notice is already saved and shown in Archive → Pendant storage. While freeing
    /// is not in use the alert is replaced by a quiet Diagnostics entry. No freeing or ACK gate reads this.
    private func alertStorageFreeing(_ detail: String) {
        if storageFreeingInUse {
            storageFreeingAlert = detail
        } else {
            diagnosticsStore.recordQuietStorageFreeing(detail)
            diagnostics = diagnosticsStore.diagnostics
        }
    }

    private func recordStatusRejection(_ data: Data, phase: StatusRejectionEvent.Phase, request: UInt32?,
                                       diagnosis: BatchStopDiagnosis?, note: String? = nil) {
        let code = note == nil ? diagnosis?.code ?? "noOutstandingRequest" : "storageUnreadable"
        let text = note ?? diagnosis?.summary ?? Self.noOutstandingRequest
        diagnosticsStore.recordStatusRejection(phase: phase, requestID: request, code: code, diagnosis: text, payload: data)
        diagnostics = diagnosticsStore.diagnostics
    }

    /// Diagnostics only: records a reply the downloads-off check never examines, such as a response without a
    /// status message or a payload that does not parse. Capped per attempt; it never changes the gate.
    private func noteUnexaminedReply(_ data: Data, phase: StatusRejectionEvent.Phase, request: UInt32?) {
        guard unexaminedRepliesRecorded < 5 else { return }
        unexaminedRepliesRecorded += 1
        let diagnosis = request.map { TrialStorageSnapshot.batchStoppedDiagnosis(data, requestID: $0) }
        let note = "Reply not examined by the downloads-off check (no complete status message): "
            + (diagnosis?.summary ?? Self.noOutstandingRequest)
        diagnosticsStore.recordStatusRejection(phase: phase, requestID: request, code: "unexamined:" + (diagnosis?.code ?? "noOutstandingRequest"),
                                               diagnosis: note, payload: data)
        diagnostics = diagnosticsStore.diagnostics
    }

    /// Diagnostics only: a malformed fragment during recovery from downloads left on. The entry holds the fragment
    /// header values (index, sequence, count) and, for every other field, only its number, wire type and length:
    /// never the fragment's bytes or any other scalar value.
    private func noteRecoveryFragment(_ bytes: Data, detail: String) {
        diagnosticsStore.recordStatusRejection(phase: .preflight, requestID: preflightRequest, code: "recoveryInvalidFragment",
                                               diagnosis: detail, dump: StatusPayloadDump(fragment: bytes))
        diagnostics = diagnosticsStore.diagnostics
    }

    static let noOutstandingRequest = "Keeper had no status request outstanding."

    /// The owner-facing suffix for a refused reply, such as " (Pendant reported downloads on, mode 1.)".
    static func rejectionSuffix(_ diagnosis: BatchStopDiagnosis?) -> String {
        " (\(diagnosis?.summary ?? noOutstandingRequest))"
    }

    private func quiescentDelivery(_ data: Data, on link: KeeperFreeingConnection) -> Bool {
        guard !StorageFreeingStatus.isControlEnvelope(data) else { return false }
        let first = FlashPage.storageBufferPrefix(in: data).buffers.first
        if purpose == .freeBacklog && first == nil { return false }
        let index = first.flatMap { try? FlashPage.trialIndex(of: $0) }
        let session = first.flatMap { try? FlashPage.trialSession(of: $0) }
        let detail = "Unexpected delivery after STOP on \(link.scope.device): page \(index.map(String.init) ?? "?"), "
            + "reported session \(session.map(String.init) ?? "?"), reserved session \(link.scope.session)."
        storageAnomaly(detail)
        link.invalidate(StorageFreeingError.unexpectedDelivery(detail))
        if mayPersistBatchTraffic { preserveUnexpected(data, index: index ?? 0, detail: detail) }
        return true
    }

    private func preserveUnexpected(_ data: Data, index: UInt32, detail: String) {
        if let library {
            work.submit({ try library.preserve(data, index: index, conflict: false) }) { [weak self] result in
                if case let .failure(error) = result { self?.storageFreeingNotice = "\(detail) Evidence write failed: \(error)" }
            }
        }
    }

    // MARK: Connection flow

    /// An automatic sync passes the grant its wake was checked against. A second reading could fall below the
    /// reserve and expire the attempt before any search, after its wake was spent.
    private func begin(_ next: Purpose, grant: BackgroundGrant? = nil, rediscover: Bool = false,
                       skipClock: Bool = false) {
        self.skipClock = skipClock
        recoveryFailure = nil
        // No discovery, sync or reconciliation while a stopped record cannot be retired.
        guard retireStoppedRecord() else {
            activeAutoFree = nil
            backlogAutomatic = false
            abandonAttemptBeforeDiscovery()
            return
        }
        if next == .sync { lostTransfer = false }
        if phase == .idle, recoveryNeeded {
            // Give a fresh check exclusive ownership, just as disabling automatic
            // sync would. Retire any pending or connected standby before discovery.
            standbyGeneration = UUID()
            radio.standby(nil) { _, _ in }
        }
        holdRelease = nil
        retryAfterStall = false
        purpose = next
        lockedDuringSync = next == .sync && usesBacklogAutoFree && !protectedDataAvailable
        suppressStorageWork = false
        anomalyReported = false
        sawUnresolvedFragment = false
        batchProblem = nil
        if next == .sync { setProgress(nil, forceDisplay: true) }
        let wanted: UUID?
        switch next {
        case .sync, .freeBacklog: wanted = pendant?.id
        case .cleanup, .freshStatus: wanted = journal.active?.peripheral
        case .reconcile: wanted = freeing?.pendingScope.flatMap { UUID(uuidString: $0.device) }
        }
        guard let wanted else { startChoosing(); return }
        target = wanted
        phase = .finding
        switch next {
        case .sync: message = "Looking for your Pendant…"
        case .freeBacklog: message = "Connecting to Pendant to free archived pages…"
        case .cleanup(let thenSync):
            if thenSync, let retry = activeManualRetryLabel {
                message = "Reconnecting to stop the interrupted download and continue (\(retry))…"
            } else {
                message = "Reconnecting to stop the interrupted download…"
            }
        case .reconcile: message = "Checking the previous storage-free request…"
        case .freshStatus: message = "Opening a fresh connection to check the original recorder’s status…"
        }
        outOfRange = nil
        linked = false
        arm(timing.find) { [weak self] in
            guard let self else { return }
            self.giveUp(rediscover ? self.radio.searchState.timeout
                : "Couldn’t find the Pendant. Keep it close to the iPhone and make sure the Limitless app is closed.")
        }
        if attempt == .automatic || next == .reconcile || grant != nil {
            let remaining: TimeInterval?
            if let grant { remaining = grant.remaining }
            else {
                background?.begin { [weak self] in self?.backgroundTaskExpired() }
                remaining = background?.remainingBackgroundTime
            }
            if let remaining { sceneBackgroundTimeChanged(remaining: remaining) }
            guard phase == .finding else { return }
        } else if attempt == .manual {
            background?.begin { [weak self] in self?.backgroundTaskExpired() }
        }
        // Bluetooth that is already off or unauthorized is the owner's problem, not the recorder's range.
        if let problem = radio.unavailable { fail(problem); return }
        if rediscover {
            // A cancelled pending connect may still report a late failure for the same peripheral.
            // Retire its central before binding the search to a new generation.
            radio.retire()
            message = "Searching nearby for your original Pendant…"
            recordBluetoothDiagnostic(detail: message)
        }
        find(rediscover ? .nearbyOriginal(wanted) : .saved(wanted))
    }

    /// An attempt that cannot start because the stopped record cannot be retired: no search. The background time and
    /// the refresh are given back as a failure (an automatic attempt backs off), and Retry stays shown.
    private func abandonAttemptBeforeDiscovery() {
        cancelTimer()
        backgroundDeadline?.cancel()
        backgroundDeadline = nil
        background?.end()
        if let automation, attempt == .automatic, !waitForUnlock, automation.state.enabled { automation.failed(now: now()) }
        attempt = nil
        completeRefresh(false)
        message = journalProblem ?? Self.retirementProblem
        configureAutomation()
        refreshSummary()
    }

    private func startChoosing() {
        candidates = [:]
        phase = .choosing
        message = recoveryNeeded
            ? "Identify the original recorder used for the interrupted download. Select it only if you recognize it."
            : "Choose your Pendant. It appears here when this iPhone is already paired with it. \(KeeperAppName.display) syncs it right away."
        arm(timing.choose) { [weak self] in self?.end("No Pendant was chosen.") }
        find(.choose)
    }

    private func bindNewGeneration() {
        cancelHistoryCheck()
        cancelClockCheck()
        let generation = UUID()
        connection = generation
        radioClosed = false
        radio.event = { [weak self] event in
            guard let self, self.connection == generation else { return }
            self.receive(event)
        }
    }

    private func find(_ lookup: KeeperLookup) {
        bindNewGeneration()
        radio.find(lookup, fresh: purpose != .sync || skipClock)
    }

    private func connect() {
        guard let target else { return }
        radioClosed = false
        preflightRequest = nil
        stopStatusRequest = nil
        statusRejection = ""
        unexaminedRepliesRecorded = 0
        stopRejection = ""
        downloadsOnRecovery = nil
        phase = .connecting
        message = "Connecting…"
        linked = false
        arm(timing.connect) { [weak self] in self?.giveUp("The Pendant didn’t finish connecting.") }
        radio.connect(target)
    }

    /// A find or connect timeout. Only an attempt that never reached the physical link is out of range.
    private func giveUp(_ reason: String, alreadyLogged: Bool = false) {
        if let problem = radio.unavailable { fail(problem); return }
        // A manager that never became ready says nothing about the recorder's range.
        // Fail the refresh so it backs off instead of recording a completed range check.
        if !linked, radio.searchState == .waitingForBluetooth {
            let problem = radio.searchState.timeout
            if recoveryNeeded { recordBluetoothDiagnostic(detail: problem) }
            automaticCleanupUsed = true
            fail(problem)
            return
        }
        if recoveryNeeded && !alreadyLogged {
            recordBluetoothDiagnostic(detail: linked ? "Bluetooth connected, but setup did not finish." : reason)
        }
        if !linked {
            outOfRange = .timedOut
            if let record = journal.active, record.batchMayBeActive, record.peripheral == target { missedDownload = record.id }
        }
        fail(reason)
    }

    private func receive(_ event: KeeperRadioEvent, heldEvidence: EnvelopeEvidence? = nil, receivedAt: Date? = nil) {
        guard phase != .idle else { return }
        // Information only. The event that ends the connection follows and is handled as always.
        if case let .pairing(problem) = event { notePairing(problem, on: target); return }
        // A timed-out reply may still arrive before START's write response.
        // Exempt exactly one matching response alone, never mixed traffic.
        if case .payload(let bytes) = event, let request = clockRequest,
           (try? TrialStorageSnapshot.fieldNumbers(in: bytes)) == [6],
           (try? StorageFreeingStatus.matchesResponse(bytes, requestID: request)) == true {
            clockRequest = nil
            if clockWritten { finishClockCheck() }
            return
        }
        if afterClock != nil, case .payload = event {
            if let target, usesBacklogAutoFree, summary.recoveredPendingFiles > 0 {
                rememberClockHint(.init(recorder: target, updateNext: false))
            }
            unresolvedTraffic("Unexpected traffic while setting the Pendant clock")
        }
        let releasing = holdRelease != nil && !replayingHeldTraffic
        if releasing, case .disconnected = event {
            holdReleaseFailed("the link closed before the batch was confirmed off", onlyWhileGated: true)
        }
        // After the message is handled, so its archive work is queued ahead of the release.
        defer { if releasing { queueHoldRelease() } }
        if case let .notified(size) = event {
            if startResponsePending, phase == .receiving, countEarlyNotification(size) {
                // The overflow consumed this notification: neither its message nor its error is delivered, so it
                // cannot interrupt the STOP the overflow just sent.
                radio.consumeCurrentNotification()
            }
            return
        }
        if startResponsePending, phase == .receiving {
            switch event {
            case let .invalidPayload(bytes, detail):
                // Reported now, as live traffic is; only its evidence and the attempt's failure wait for the START
                // response, so nothing is persisted before then.
                sawUnresolvedFragment = true
                storageAnomaly(detail)
                holdEarly(event, size: bytes.count)
                return
            case let .payload(bytes):
                holdEarly(event, size: bytes.count)
                // Examined now, as `main` examines every delivery on arrival; only persisting waits.
                if startResponsePending, let heldIndex = earlyTraffic.indices.last {
                    examineEarly(bytes, heldAt: heldIndex)
                }
                return
            default: break
            }
        }
        if case let .invalidPayload(bytes, detail) = event {
            // Evidence only under `mayPersistBatchTraffic`, which is false during recovery from downloads left on;
            // recovery keeps only a structural diagnostic, never the fragment's bytes. The storage-freeing anomaly
            // report below is unchanged.
            let recovering = downloadsOnRecovery != nil
            if recovering { noteRecoveryFragment(bytes, detail: detail) }
            // A fragment the reassembler refused, or a group it dropped itself on a conflicting piece, was never
            // examined: the fragment rule applies.
            sawUnresolvedFragment = true
            // A held error was reported when it arrived; its replay keeps only the evidence and the failure.
            if !replayingHeldTraffic { storageAnomaly(detail) }
            reserved?.invalidate(StorageFreeingError.unexpectedDelivery(detail))
            if mayPersistBatchTraffic { preserveUnexpected(bytes, index: 0, detail: detail) }
            if endingBatch == nil { fail(detail) }
            return
        }
        if case let .payload(data) = event {
            if batch != nil, mayPersistBatchTraffic, !usesBacklogAutoFree {
                let rejected = batch?.rejection
                batch?.receive(data)
                if rejected == nil, let reason = batch?.rejection {
                    // A held message's rejection was reported when it arrived (`examineEarly`).
                    if !(replayingHeldTraffic && anomalyReported) { storageAnomaly(reason) }
                    if heldEvidence == nil, freeing == nil, makeFreeing != nil {
                        preserveUnexpected(data, index: 0, detail: reason)
                    }
                }
                if let heldEvidence {
                    // The evidence decision belongs to arrival. A coordinator installed while START was pending
                    // can apply the lock, but it has never seen the original envelope.
                    preserveUnexpected(data, index: heldEvidence.index, detail: heldEvidence.detail)
                } else if !anomalyReported, let window = progress?.window,
                   let outside = FlashPage.storageBufferPrefix(in: data).buffers.lazy.compactMap({ try? FlashPage.trialIndex(of: $0) })
                       .first(where: { isOutside($0, window) }) {
                    let reason = "Page \(outside) outside \(window.oldest)–\(window.newest), session \(window.session), on \(target?.uuidString ?? "?")."
                    storageAnomaly(reason)
                    if freeing == nil, makeFreeing != nil { preserveUnexpected(data, index: outside, detail: reason) }
                }
            } else if batch != nil, phase == .stopping, !mayPersistBatchTraffic, !sawUnresolvedFragment,
                      !(StorageFreeingStatus.isControlEnvelope(data) && stopStatusRequest.map({
                          (try? TrialStorageSnapshot.confirmsBatchStopped(data, requestID: $0)) == true }) == true) {
                // An unconfirmed batch already locked at STOP; this only backs that up. The correlated, control-only OFF
                // reply the STOP asked for is exempt, so a START that was never submitted does not lock.
                unresolvedTraffic("Traffic after STOP of a batch whose START was never confirmed")
            } else if batch != nil, phase == .stopping, usesBacklogAutoFree, mayPersistBatchTraffic,
                      !sawUnresolvedFragment, !StorageFreeingStatus.isBatchEnvelope(data) {
                // A separate STOP acknowledgement is normal. Pages still go through capture below.
                // Unknown or malformed traffic must never authorize a storage write.
                unresolvedTraffic("Unexpected traffic while confirming STOP")
            } else if phase == .freeing, let reserved, quiescentDelivery(data, on: reserved) { return }
        }
        if endingBatch != nil {
            if case .disconnected = event { radioClosed = true; reserved?.invalidate(CancellationError()) }
            switch event {
            case .failed, .unreachable: reserved?.invalidate(CancellationError())
            default: break
            }
            return
        }
        if phase == .disconnecting {
            guard case .disconnected = event else { return }
            radioClosed = true
            runAfterDisconnect()
            return
        }
        do {
            switch event {
            case .invalidPayload, .notified, .pairing: break // Handled before the phase-specific routing.
            case let .found(id, name):
                if phase == .choosing { candidates[id] = name }
                else if phase == .finding, id == target { connect() }
            case .linked:
                if phase == .connecting {
                    linked = true
                    if recoveryNeeded {
                        message = "Bluetooth connected. Waiting for the Pendant to respond…"
                        recordBluetoothDiagnostic(detail: message)
                    }
                }
            case .ready:
                guard phase == .connecting else { return }
                linked = true
                radio.beginGeneration(connection)
                switch purpose {
                case .reconcile:
                    guard let freeing, let scope = freeing.pendingScope, scope.device == target?.uuidString else {
                        throw StorageFreeingError.wrongConnection
                    }
                    let link = reserve(scope)
                    runFreeing(link) {
                        do {
                            try await freeing.reconcile(on: link, confirm: {
                                self.pairingAnswered(on: link)
                                try self.requireResolvedFragments(at: "the pending write's settlement")
                            }, observe: { after in
                                self.pairingAnswered(on: link)
                                return try await self.observeFollowingBatch(after, on: link)
                            })
                        } catch {
                            // Settled against the request although the connection itself is sound: the recorder's
                            // status was accepted and showed the pages weren't freed as asked.
                            if link.failure == nil, freeing.pendingScope == nil { self.pairingAnswered(on: link) }
                            throw error
                        }
                    }
                case .sync:
                    try requestPreflightStatus()
                case .freeBacklog:
                    guard let target, let library else { throw StorageFreeingError.unavailable }
                    let initialScope = try PageScope(device: target.uuidString, session: 0, epoch: KeeperArchive.epoch)
                    let link = reserve(initialScope, allowBacklogStatus: true, timeout: max(timing.status, 25))
                    runBacklogFreeing(link, target: target, library: library)
                case .cleanup:
                    phase = .stoppingInterrupted
                    message = "Stopping the interrupted download…"
                    arm(timing.stop) { [weak self] in
                        guard let self else { return }
                        self.fail("The Pendant didn’t confirm that the interrupted download stopped." + self.stopRejection)
                    }
                    try send(.stopBatch)
                case .freshStatus:
                    phase = .stoppingInterrupted
                    message = "Checking whether downloads are off on this fresh connection…"
                    arm(timing.stop) { [weak self] in
                        guard let self else { return }
                        self.fail("The Pendant didn’t confirm that downloads are off." + self.stopRejection)
                    }
                    stopStatusRequest = try send(.status)
                }
            case let .payload(data):
                switch phase {
                case .freeing: try reserved?.receive(data)
                case .checkingStatus: try preflight(data)
                case .receiving: capture(data, receivedAt: receivedAt ?? now())
                case .stopping:
                    capture(data, receivedAt: receivedAt ?? now())
                    try confirmStop(data)
                case .stoppingInterrupted: try confirmStop(data)
                default: break
                }
            case let .statusWritten(id): reserved?.didWriteStatus(id)
            case .clockWritten:
                clockWritten = true
                if clockRequest == nil { finishClockCheck() }
            case .clockWriteFailed:
                clockRequest = nil
                finishClockCheck("Pendant clock write failed.")
            case .storageFreeWritten: reserved?.didWriteStorageFree()
            case .wrote(.startBatch): confirmStart()
            case let .wrote(command):
                if (phase == .stopping || phase == .stoppingInterrupted), purpose != .freshStatus, command == .stopBatch, stopStatusRequest == nil {
                    stopStatusRequest = try send(.status)
                } else if phase == .checkingStatus, command == .stopBatch, downloadsOnRecovery == .stopSent {
                    // The one STOP for downloads left on was written. Only a correlated reply to this new request
                    // with downloads OFF lets the preflight continue.
                    let request = try send(.status)
                    preflightRequest = request
                    downloadsOnRecovery = .awaitingOff(request)
                }
            case let .disconnected(reason, detail):
                radioClosed = true
                if reason != nil {
                    automaticCleanupUsed = true
                    manualReconnectRetries = 0
                    retryAfterStall = false
                }
                if purpose == .sync, phase == .receiving || (phase == .stopping && stopReason == nil) {
                    lostTransfer = true
                    if trialRecorder == nil, reserved == nil { returningBatch = resumableBatch }
                }
                let dropText = disconnectMessage(reason: reason, detail: detail)
                recordBluetoothDiagnostic(detail: reason ?? detail ?? "Link disconnected (no error reported)")
                let retryBacklog = reason == nil && canAutoRetryBacklog
                let retryForeground = canAutoRetryForegroundDrop(reason: reason) || (reason == nil && retryAfterStall)
                end(dropText, retryAfterDisconnect: retryForeground, retryBacklogAfterDisconnect: retryBacklog)
            case let .failed(reason):
                recordBluetoothDiagnostic(detail: reason)
                fail(reason)
            case let .unreachable(reason):
                recordBluetoothDiagnostic(detail: reason)
                if purpose == .freeBacklog && backlogSessionFreed > 0 && canAutoRetryBacklog && radio.unavailable == nil {
                    end(reason, retryBacklogAfterDisconnect: true)
                } else {
                    // The system gave up on the connect request before the physical link, like a connect timeout.
                    giveUp(reason, alreadyLogged: true)
                }
            }
        } catch {
            fail("Sync stopped: \(error)")
        }
    }

    @discardableResult
    private func send(_ command: KeeperCommand) throws -> UInt32 {
        try radio.write(command)
    }

    private func rememberClockHint(_ hint: AutoSyncScheduler.ClockHint?) {
        localClockHint = hint
        automation?.noteClockHint(hint)
    }

    /// A full recorder needs a quiet verification before it can record again.
    /// For a non-full one, protect the first interrupted-file check, then give
    /// the clock a turn even if the files never pass. Once verified, restore
    /// ordinary clock updates regardless of growth or a later interrupted sync.
    /// The file count is only a scheduling hint, never proof for Auto-free.
    private func postponeClock(_ state: StorageState, recorder: UUID) -> Bool {
        guard usesBacklogAutoFree, SyncWindow(state).count > 64 else { return false }
        if state.freePages == 0 { return true }
        let pending = summary.recoveredPendingFiles
        guard pending > 0 else { return false }
        if let hint = localClockHint ?? automation?.state.pendingClock, hint.recorder == recorder {
            if hint.updateNext {
                rememberClockHint(nil)
                return false
            }
        } else if let receipt = confirmedAutoFree ?? automation?.state.lastAutoFree,
                  receipt.recorder == recorder, receipt.verifiedFiles == pending {
            return false
        }
        rememberClockHint(.init(recorder: recorder, updateNext: true))
        return true
    }

    // Only a download that passed archive readiness gets a clock write.
    // The transport callback and the Pendant's reply can arrive in either order.
    private func updateClockOnce(then resume: @escaping () -> Void) {
        guard purpose == .sync, phase == .checkingStatus, reserved == nil else { return }
        clockAttempt = connection
        let phone = now()
        guard let value = UInt64(exactly: (phone.timeIntervalSince1970 * 1_000).rounded(.down)),
              RecordingTime.trusted(value, receivedAt: phone) != nil else {
            recordBluetoothDiagnostic(detail: "Skipped Pendant clock update: invalid phone time.")
            resume()
            return
        }
        // Judged by the time that would be sent, not by another look at the clock, which may have changed meanwhile.
        if leavesPendantClock?(phone) == true {
            recordBluetoothDiagnostic(detail: "Skipped Pendant clock update for this sync.")
            resume()
            return
        }
        let generation = connection
        clockWritten = false
        afterClock = resume
        arm(min(2, timing.status)) { [weak self] in
            guard let self, self.connection == generation, self.afterClock != nil else { return }
            if self.clockWritten {
                self.finishClockCheck("No Pendant clock reply.")
            } else {
                // CoreBluetooth reports writes in FIFO order, without IDs. A
                // missing callback cannot safely be skipped on this link: a
                // late one might confirm START. Retry once on a fresh link.
                self.cancelClockCheck()
                self.recordBluetoothDiagnostic(detail: "No Pendant clock write response. Reconnecting.")
                self.clockRetryPending = true
                let retry: () -> Void = { [weak self] in self?.retryWithoutClock() }
                self.disconnect(then: retry, onTimeout: retry)
            }
        }
        do {
            try radio.writeClock(milliseconds: value) { clockRequest = $0 }
        } catch {
            clockRequest = nil
            finishClockCheck("Pendant clock write failed.")
        }
    }

    // Stop and expiry invalidate both disconnect callbacks. Finish tearing down
    // the old link even when there is no longer permission to start a new one.
    private func retryWithoutClock() {
        let pending = clockRetryPending
        clockRetryPending = false
        guard pending, attempt != nil, canStartArchive else {
            let stopped = !pending && attempt == .manual
            attempt = nil
            end(stopped ? "Cancelled." : "Waiting for the next sync.")
            return
        }
        if attempt == .automatic {
            guard let grant = backgroundGrant() else {
                attempt = nil
                end("Waiting for the next sync.")
                return
            }
            begin(.sync, grant: grant, skipClock: true)
        } else {
            begin(.sync, skipClock: true)
        }
    }

    private func finishClockCheck(_ diagnostic: String? = nil) {
        guard let resume = afterClock else { return }
        afterClock = nil
        cancelTimer()
        if let diagnostic { recordBluetoothDiagnostic(detail: diagnostic) }
        resume()
    }

    private func cancelClockCheck() {
        if afterClock != nil { cancelTimer() }
        afterClock = nil
        clockRequest = nil
        clockWritten = false
    }

    private func requestPreflightStatus() throws {
        checkedSnapshot = nil
        statusRejection = ""
        phase = .checkingStatus
        message = "Checking the Pendant’s storage and that downloads are off…"
        arm(timing.status) { [weak self] in
            guard let self else { return }
            self.fail("The Pendant didn’t confirm that downloads are off." + self.statusRejection)
        }
        preflightRequest = try send(.status)
    }

    private func preflight(_ data: Data) throws {
        // While the archive check is queued, there is no status request to answer.
        guard checkedSnapshot == nil else { return }
        let fields = (try? TrialStorageSnapshot.fieldNumbers(in: data)) ?? []
        guard fields.contains(5) else {
            // Diagnostics only: the gate ignores a reply without a status message, exactly as before.
            noteUnexaminedReply(data, phase: .preflight, request: preflightRequest)
            return
        }
        observeStorage(data, request: preflightRequest)
        guard let request = preflightRequest,
              (try? TrialStorageSnapshot.confirmsBatchStopped(data, requestID: request)) == true else {
            // Diagnostics only. The gate above is unchanged and decides alone.
            let diagnosis = preflightRequest.map { TrialStorageSnapshot.batchStoppedDiagnosis(data, requestID: $0) }
            statusRejection = " A matching reply with downloads off is required before a sync can start."
                + Self.rejectionSuffix(diagnosis)
            recordStatusRejection(data, phase: .preflight, request: preflightRequest, diagnosis: diagnosis)
            if let request = preflightRequest, let diagnosis {
                refusedPreflight(data, request: request, diagnosis: diagnosis)
            }
            return
        }
        let snapshot: TrialStorageSnapshot
        do { snapshot = try TrialStorageSnapshot(payload: data) }
        catch {
            statusRejection = " The storage status could not be read (\(error))."
            recordStatusRejection(data, phase: .preflight, request: request, diagnosis: nil,
                                  note: "The storage status could not be read (\(error)).")
            return
        }
        let receivedAt = now()
        preflightRequest = nil
        cancelTimer()
        guard let target else { throw JournalError.wrongRecorder }
        // A contradictory or unreadable range is rejected further down, so it is not an answer. Checked here because
        // some accepted statuses finish before that.
        if snapshot.isEmpty ? snapshot.freePages == snapshot.totalPages : (try? StorageState(snapshot: snapshot)) != nil {
            pairingAnswered()
        }
        // Display only. Don't infer that audio was received from the mode.
        observedRecording = TrialStorageSnapshot.recordingMode(data, requestID: request).map {
            RecordingObservation(pendantID: target, mode: $0, observed: receivedAt)
        }
        if case .awaitingOff(let stopped) = downloadsOnRecovery, stopped == request {
            // The STOP for downloads left on is confirmed by the same unchanged OFF check. Record it before the
            // ordinary preflight continues; a batch still needs its own journal entry first. Recovery exclusion stays
            // on until `startBatch` writes START, so traffic during the archive-readiness wait is never persisted.
            downloadsOnRecovery = .offConfirmed
            do {
                try store.recordDownloadsOnRecovery(.downloadsOnStopConfirmed, peripheral: target, requestID: request,
                                                    detail: "Downloads confirmed off after Keeper's stop.")
            } catch {
                end("The Pendant confirmed downloads are off, but the sync journal could not record it (\(error)). Nothing was downloaded.")
                return
            }
        }
        checkedSnapshot = snapshot
        if attempt == .automatic, syncToVerifyCopies, !storageTrialStarted,
           outstanding.isEmpty, reserved == nil, !downloadsOnStopUsed, !sawUnresolvedFragment,
           radio.unfinishedMessages.isEmpty, !ioFaulted, !diskFull, !snapshot.isEmpty,
           let state = try? StorageState(snapshot: snapshot),
           automation?.deferUnchangedReplay(SyncWindow(state), recorder: target, prior: journal.history.last,
                                             review: interruptedCopies, now: receivedAt) == true {
            skippedRecent = true
            end("No new pages. Auto-free is paused. Open Check saved copies for details.")
            return
        }
        // An unchanged status cannot prove an interrupted write. The status-only
        // path below has no current batch copies, so it would always be refused.
        // For a full Pendant the ten-minute shortcut could turn a prior
        // capture (even a held one) into an immediate storage attempt.
        // A check that skips this full batch must never start a storage write.
        let checkingFullStorage = usesBacklogAutoFree && snapshot.freePages == 0 && snapshot.totalPages > 64
        let needsBatch = syncToVerifyCopies && snapshot.totalPages - snapshot.freePages > 64 &&
            (pendingCheckSync == nil || pendingCheckSync != journal.history.last?.id)
        // While the archive needs attention or an unlock check is pending,
        // keep the short exact-session deduplication but only for status.
        let statusOnly = checkingFullStorage && (summary.hasNonPendingEvidence || autoFreeWaitingForUnlock)
        if attempt == .automatic, (!checkingFullStorage || statusOnly), !needsBatch,
           automation?.recentlyVerified(snapshot, recorder: target, now: now()) == true {
            if !checkingFullStorage, clockAttempt != connection, usesBacklogAutoFree, !summary.hasEvidence, archiveReady,
               protectedDataAvailable, !maintainingStorage, !exporting, !storagePending,
               !snapshot.isEmpty, let state = try? StorageState(snapshot: snapshot),
               let liveScope = try? PageScope(device: target.uuidString, session: state.session, epoch: KeeperArchive.epoch),
               let status = try? StorageFreeingStatus(backlogPayload: data, scope: liveScope, connection: connection, requestID: request),
               let stored = status.storedRange, UInt64(stored.upperBound) - UInt64(stored.lowerBound) >= 64,
               let prior = journal.history.last, prior.window == SyncWindow(state), prior.isClean,
               prior.peripheral == target, prior.received == prior.window?.count,
               !downloadsOnStopUsed, !sawUnresolvedFragment, !suppressStorageWork, !reconciliationBlocked,
               let library {
                skippedRecent = true
                purpose = .freeBacklog
                resetBacklogSessionState(automatic: true, prefix: "Already archived.")
                activeAutoFree = AutoFreeRetry(sync: prior.id, recorder: target, stop: SyncWindow(state), oldest: state.oldest)
                let link = reserve(liveScope, allowBacklogStatus: true, timeout: max(timing.status, 25))
                runBacklogFreeing(link, target: target, library: library)
                return
            }
            skippedRecent = true
            end("Checked the Pendant. Its recently synced page range is unchanged.")
            return
        }
        // The parser guarantees free <= total. Reversed or wrapped bounds are empty only with no occupied slot.
        let occupied = snapshot.totalPages - snapshot.freePages
        if snapshot.isEmpty && occupied > 0 {
            end(Self.contradictoryStatus(oldest: Int64(snapshot.oldest), newest: snapshot.newest, occupied: occupied)
                + " Nothing was downloaded. Saved pages are kept; tap Sync now to try again.")
            return
        }
        let state = snapshot.isEmpty ? nil : try StorageState(snapshot: snapshot)
        guard let state, SyncWindow(state).count > 0 else {
            verified = true
            end("The Pendant has no stored pages to sync.")
            return
        }
        guard canStartArchive, let library else { end("The archive is unavailable."); return }
        // A previous session's unresolved windows stay in the journal. They
        // neither invalidate the latest complete capture nor supply proof for
        // its successor. Never reserve this connection or reuse its old copies.
        let waitingSync = waitingAutoFree.flatMap { retry in
            retry.completedBatch == true && retry.recorder == target &&
                retry.limit(for: journal.history.last) != nil ? retry.sync : nil
        }
        if attempt == .automatic, checkingFullStorage, !storageTrialStarted, !storagePending,
           !autoFreeWaitingForUnlock || waitingSync != nil, reserved == nil, !downloadsOnStopUsed,
           !sawUnresolvedFragment, !anomalyReported, !reconciliationBlocked, radio.unfinishedMessages.isEmpty,
           !ioFaulted, !diskFull, !summary.hasNonPendingEvidence,
           let prior = journal.history.last,
           let pause = automation?.fullReplayPause(SyncWindow(state), recorder: target,
                                                   history: journal.history, now: receivedAt,
                                                   waitingForUnlock: waitingSync),
           automation?.state.interruptedMismatch != prior.id || !protectedDataAvailable ||
               interruptedCopies?.unresolvedAfterComparison == true {
            skippedRecent = true
            recordBluetoothDiagnostic(detail: "Full Pendant range unchanged. Status only, no download or storage write.")
            let next: String
            switch pause {
            case .waitingForUnlock:
                next = "Unlock this iPhone with your Pendant nearby so Auto-free can check the saved copies."
            case .unchangedFormat:
                next = "Auto-free paused at the oldest page. Keeper will check for new pages without repeating the same download."
            case .until(let retry):
                if automation?.state.interruptedMismatch == prior.id {
                    next = "Open Check saved copies for details."
                } else if let block = automation?.state.oldestPageStop, block.matches(prior),
                          block.issue?.repeatedDownloadCannotResolve == true {
                    next = "Auto-free paused at the oldest page. See Pendant storage in Archive. Next automatic retry after \(retry.formatted(date: .abbreviated, time: .shortened))."
                } else {
                    next = "Keeper can retry automatically after \(retry.formatted(date: .abbreviated, time: .shortened)). Sync manually while unlocked to try sooner."
                }
            }
            end("The Pendant is full. All \(prior.received.formatted()) pages were already saved. No space was freed during this check. \(next)")
            return
        }
        // A fresh, correlated downloads-off status is required even when we don't need a batch.
        // Keep this separate from the ten-minute rule above, which can also initiate storage work.
        if attempt == .automatic, !checkingFullStorage, let saved = coveredDownload, saved.recorder == target,
           saved.window == SyncWindow(state), (0..<3600).contains(receivedAt.timeIntervalSince(saved.finished)),
           saved.archiveGeneration == KeeperArchive.privacyGeneration, archiveReady, protectedDataAvailable,
           !storagePending, !storageTrialStarted, !storageTrialPassed, reserved == nil,
           !downloadsOnStopUsed, !sawUnresolvedFragment, radio.unfinishedMessages.isEmpty,
           automation?.state.failures == 0, !ioFaulted, !summary.hasEvidence {
            skippedRecent = true
            end("Up to date. No new pages to download.")
            return
        }
        message = "Preparing the iPhone archive…"
        let generation = connection
        let allowOpenFiles = attempt == .automatic || (attempt == .manual && activeManualRetryLabel != nil)
        arm(timing.archiveReadiness) { [weak self] in
            guard let self, self.phase == .checkingStatus, self.connection == generation else { return }
            self.fail("The iPhone archive is taking too long to get ready. Saved pages are kept. Tap Sync now to try again.")
        }
        work.submit({
            if allowOpenFiles && library.canCapture { return }
            try library.checkReady()
        }) { [weak self] result in
            self?.prepareDownload(result, state: state, target: target, receivedAt: receivedAt, generation: generation)
        }
    }

    private func prepareDownload(_ readiness: Result<Void, Error>, state: StorageState, target: UUID,
                                 receivedAt: Date, generation: UUID) {
        guard phase == .checkingStatus, connection == generation else { return }
        do {
            try readiness.get()
            guard canStartArchive else { throw KeeperArchiveError.notIndexed }
            // Neither the archive wait nor the clock wait can extend the OFF status window.
            let age = now().timeIntervalSince(receivedAt)
            guard age >= 0, age < timing.status else {
                try requestPreflightStatus()
                return
            }
            if !skipClock, clockAttempt != connection {
                if postponeClock(state, recorder: target) {
                    recordBluetoothDiagnostic(detail: "Checking archived pages without a clock update")
                } else {
                    self.updateClockOnce { [weak self] in
                        self?.prepareDownload(readiness, state: state, target: target, receivedAt: receivedAt, generation: generation)
                    }
                    return
                }
            }
            try startBatch(state: state, target: target)
        } catch {
            if !protectedDataAvailable { waitForUnlock = true }
            fail("Could not start the sync (\(error)).")
        }
    }

    /// Presentation only: storage usage from any status reply correlated with Keeper's request, refused or not.
    private func observeStorage(_ data: Data, request: UInt32?) {
        guard let automation, let request, (try? StorageFreeingStatus.matchesResponse(data, requestID: request)) == true,
              let snapshot = try? TrialStorageSnapshot(payload: data) else { return }
        automation.observe(snapshot, at: now(), recorder: target)
    }

    /// A preflight reply that the unchanged OFF check refused. A correlated, otherwise valid reply reporting a
    /// known downloads-on mode, with no Keeper batch journaled, gets at most one recovery STOP per sync attempt
    /// (separate from the normal STOP of a journaled batch). A correlated refusal of the status sent after that
    /// STOP ends the attempt. Anything else waits for the status timeout.
    private func refusedPreflight(_ data: Data, request: UInt32, diagnosis: BatchStopDiagnosis) {
        if case .awaitingOff(let stopped) = downloadsOnRecovery {
            guard stopped == request, (try? StorageFreeingStatus.matchesResponse(data, requestID: request)) == true else { return }
            fail(Self.downloadsLeftOn + " Keeper sent one stop, but the Pendant didn’t confirm that downloads are off"
                 + Self.rejectionSuffix(diagnosis) + " Nothing was downloaded. Keeper will try again later.")
            return
        }
        guard downloadsOnRecovery == nil, !downloadsOnStopUsed, purpose == .sync, phase == .checkingStatus,
              journal.active == nil, !recoveryNeeded, batch == nil, reserved == nil, let target,
              let mode = TrialStorageSnapshot.correlatedDownloadsOnMode(data, requestID: request),
              // The occupied-slot count must fit the bounds (open or inclusive reading), as everywhere else.
              (try? TrialStorageSnapshot(payload: data))?.agreesWithOccupiedSlots == true else { return }
        downloadsOnStopUsed = true
        // Durable before the command, like every other batch-mode write.
        do {
            try store.recordDownloadsOnRecovery(.foundDownloadsOn, peripheral: target, requestID: request,
                                                detail: "Mode \(mode), no Keeper batch journaled. Sending one stop.")
        } catch {
            fail(Self.downloadsLeftOn + " The sync journal could not record the stop (\(error)), so none was sent.")
            return
        }
        downloadsOnRecovery = .stopSent
        // A late reply to the first request can no longer satisfy the preflight.
        preflightRequest = nil
        message = Self.downloadsLeftOn + " Sending one stop and confirming downloads are off…"
        arm(timing.stop) { [weak self] in
            self?.fail(Self.downloadsLeftOn + " Keeper sent one stop, but the Pendant didn’t confirm that downloads are off. "
                       + "Nothing was downloaded. Keeper will try again later.")
        }
        do { try send(.stopBatch) }
        catch { fail(Self.downloadsLeftOn + " The stop command could not be sent (\(error)). Nothing was downloaded.") }
    }

    static let downloadsLeftOn = "The Pendant was left downloading outside a Pendant Keeper sync."

    private func startBatch(state: StorageState, target: UUID) throws {
        coveredDownload = nil
        savedAudioReplayBatch = nil
        let window = SyncWindow(state)
        let record = SyncRecord(id: UUID(), peripheral: target, window: window, started: now(), batchMayBeActive: true, origin: attempt)
        // The journal entry is durable before the batch request is written.
        let scope = try PageScope(device: target.uuidString, session: window.session, epoch: KeeperArchive.epoch)
        // So is the sync's provenance mark, written first: its window is never mistaken for an earlier build's.
        guard let library else { throw KeeperArchiveError.notIndexed }
        try library.writeProvenanceMark(of: record.id, device: target)
        try store.begin(record)
        // A new batch, such as a storage-freeing follow-up, is unconfirmed until its own START is acknowledged.
        confirmedBatch = nil
        // Every batch, including a storage-freeing follow-up: no fragment received before START can complete a later
        // message. No radio event can arrive between here and the START write below, so this is immediately before
        // it, and it also covers every exit before START. Fragments that begin after START are reassembled normally.
        let dropped = radio.discardPartialMessages()
        // Recovery exclusion ends here, after archive readiness and the durable journal entry. An invalid fragment
        // from now on is the batch's.
        if downloadsOnRecovery == .offConfirmed { downloadsOnRecovery = nil }
        batchProblem = nil
        batch = StorageFreeingBatch(scope: scope, connection: connection, startingAt: state)
        abandonUnconfirmedStart("left from an earlier batch")
        unresolvedFragments(dropped, "dropped unexamined at this batch's START")
        recoveryNeeded = true
        receivedIndices = []
        deliveredIndices = []
        stopReason = nil
        stoppedForUnverified = false
        setProgress(Progress(window: window, started: now()), forceDisplay: true)
        phase = .receiving
        message = "Downloading \(window.count.formatted()) pages…"
        arm(timing.firstPage) { [weak self] in
            self?.stopBatch(reason: "The Pendant didn’t start sending pages. Tap Sync now to try again.")
        }
        if attempt != .automatic && reserved?.observing != true {
            background?.begin { [weak self] in self?.backgroundTaskExpired() }
        }
        if let remaining = background?.remainingBackgroundTime { sceneBackgroundTimeChanged(remaining: remaining) }
        guard phase == .receiving else {
            // Stopped (background time ran out) before the START write: nothing was submitted, so release the hold,
            // unless an anomaly is already known.
            releaseUnsubmittedHold(record.id)
            return
        }
        // Nothing is persisted until the Pendant acknowledges this write (`confirmStart`); what arrives before then is
        // held in `earlyTraffic`.
        do { try send(.startBatch) } catch {
            // The write threw, so no START was submitted and nothing can arrive for this batch: release its hold. A
            // process death before this keeps the hold, which locks.
            releaseUnsubmittedHold(record.id)
            throw error
        }
        startResponsePending = true
    }

    /// The rule every delivered page gets: below the batch window, or above it during a follow-up observation.
    private func isOutside(_ index: UInt32, _ window: SyncWindow) -> Bool {
        index < window.oldest || (reserved?.observing == true && index > window.newest)
    }

    /// The fragment rule (docs/keeper-downloads-on-recovery.md, "Unresolved fragments"). A message the reassembler held
    /// that did not complete through the normal path was never examined, and it may hold any page, even a whole
    /// conflicting one or a redelivery of freed pages. Nothing in it is parsed: it is a storage anomaly, which locks
    /// storage freeing until a new trial. The report is never skipped because this attempt is already disqualified or
    /// an anomaly was already reported; locking again is harmless.
    private func unresolvedFragments(_ messages: [FragmentReassembler.Unfinished], _ event: String) {
        guard !messages.isEmpty else { return }
        let bytes = messages.reduce(0) { $0 + $1.bytes }
        unresolvedTraffic("\(messages.count) unfinished message(s) (\(bytes) bytes) \(event)")
    }

    /// The same rule for anything else that reached Keeper and was never examined: early traffic an unconfirmed batch
    /// abandons (held messages and held fragment errors, among them a group the reassembler dropped itself on a
    /// conflicting piece), and the notification an overflow consumes.
    private func unresolvedTraffic(_ detail: String) {
        sawUnresolvedFragment = true
        storageAnomaly("\(detail) on \(target?.uuidString ?? "?").")
    }

    /// The structural rule: a START that was submitted but never confirmed is a storage anomaly, whatever the buffers
    /// held. The Pendant may have sent, and Keeper may have completed and discarded, any page before the batch was
    /// abandoned, even with nothing held or open now. Every exit of an unconfirmed batch comes here: STOP (cancel, a
    /// timeout, background expiry, a START write error) and the end of the attempt (a disconnect). OFF still completes
    /// normally. The overflow reports its own drop first and leaves nothing pending.
    private func abandonUnconfirmedStart(_ event: String) {
        guard startResponsePending else { return }
        let held = (count: earlyTraffic.count, bytes: earlyTrafficBytes)
        discardEarlyTraffic()
        unresolvedTraffic("START never confirmed; \(held.count) held message(s) or fragment error(s) (\(held.bytes) bytes) \(event)")
    }

    /// Every storage-freeing commit point calls this in the same synchronous step as its commit: accepting the stopped
    /// observation at stop status, the trial pass and the record of a confirmed write (Core's `confirm`), and the
    /// storage-free write before Core saves its intent (Core's `eligible`).
    private func fragmentsResolved(at decision: String) -> Bool {
        unresolvedFragments(radio.unfinishedMessages, "still open at \(decision)")
        return !sawUnresolvedFragment
    }

    /// True when this notification overflowed the limits.
    private func countEarlyNotification(_ size: Int) -> Bool {
        earlyNotifications.count += 1
        earlyNotifications.bytes += size
        guard earlyNotifications.count > Self.earlyTrafficLimit.notifications
                || earlyNotifications.bytes > Self.earlyTrafficLimit.bytes else { return false }
        overflowEarlyTraffic()
        return true
    }

    private func holdEarly(_ event: KeeperRadioEvent, size: Int) {
        earlyTraffic.append(HeldTraffic(event: event, receivedAt: now()))
        earlyTrafficBytes += size
        if earlyTraffic.count > Self.earlyTrafficLimit.notifications || earlyTrafficBytes > Self.earlyTrafficLimit.bytes {
            overflowEarlyTraffic()
        }
    }

    /// Never dropped silently: the partial messages, the held ones and the crossing notification are dropped unexamined,
    /// which is a storage anomaly; the batch stops unconfirmed, keeps nothing, and is not used for storage freeing.
    /// Nothing is lost: the pages stay on the Pendant.
    private func overflowEarlyTraffic() {
        let open = radio.discardPartialMessages()
        let held = earlyTraffic.count
        discardEarlyTraffic()
        unresolvedTraffic("\(open.count) unfinished message(s), \(held) held message(s) or fragment error(s) and the "
                          + "crossing notification dropped at the early-traffic limit")
        batchProblem = Self.earlyTrafficOverflow
        suppressStorageWork = true
        stopBatch(reason: Self.earlyTrafficOverflow)
    }

    private func discardEarlyTraffic() {
        startResponsePending = false
        earlyTraffic = []
        earlyTrafficBytes = 0
        earlyNotifications = (0, 0)
        earlyProbe = nil
    }

    /// A message held before its START is confirmed is not persisted until then, but it is examined on arrival, exactly
    /// where `main` examines every delivery: the batch's rejection rule (on a copy of the batch, so the replay still
    /// receives it), the batch window, and the archive (read only, on the archive queue, as a capture would be).
    /// A detected anomaly revokes the permit on disk immediately. While an archive comparison is still queued,
    /// the journal hold keeps the batch unverified.
    private func examineEarly(_ data: Data, heldAt heldIndex: Int) {
        let recorder = target?.uuidString ?? "?"
        if !usesBacklogAutoFree {
            if earlyProbe == nil { earlyProbe = batch }
            if earlyProbe != nil {
                let rejected = earlyProbe?.rejection
                earlyProbe?.receive(data)
                if rejected == nil, let reason = earlyProbe?.rejection {
                    reportHeldAnomaly(reason, evidenceIndex: 0, heldAt: heldIndex)
                }
            }
        }
        let buffers = FlashPage.storageBufferPrefix(in: data).buffers
        if !anomalyReported, let window = progress?.window,
           let outside = buffers.lazy.compactMap({ try? FlashPage.trialIndex(of: $0) }).first(where: { isOutside($0, window) }) {
            let detail = "Page \(outside) outside \(window.oldest)–\(window.newest), session \(window.session), on \(recorder)."
            reportHeldAnomaly(detail, evidenceIndex: outside, heldAt: heldIndex)
        }
        guard let library, let record = journal.active, let device = record.peripheral else { return }
        work.submit({ buffers.lazy.compactMap { library.examine($0, device: device) }.first }) { [weak self] result in
            guard let self, self.journal.active?.id == record.id, !self.anomalyReported, case let .success(found?) = result else { return }
            switch found {
            case let .conflict(index): self.storageAnomaly("Conflicting archived bytes for page \(index) on \(recorder).")
            case let .unverified(index): self.storageAnomaly("Unverified page \(index.map(String.init) ?? "?") on \(recorder).")
            default: break
            }
        }
    }

    private func reportHeldAnomaly(_ detail: String, evidenceIndex: UInt32, heldAt heldIndex: Int) {
        if freeing == nil, makeFreeing != nil {
            earlyTraffic[heldIndex].evidence = EnvelopeEvidence(index: evidenceIndex, detail: detail)
        }
        storageAnomaly(detail)
    }

    /// The GATT write response for START succeeded. A write error arrives as `.failed` instead and leaves the batch
    /// unconfirmed.
    private func confirmStart() {
        // A response after STOP, a write error or a disconnect confirms nothing: that batch was only cleanup.
        guard startResponsePending, phase == .receiving, batch != nil, let record = journal.active,
              record.batchMayBeActive, record.startConfirmed != true else { return }
        do {
            // With nothing held and no message unfinished, the hold is released in the same write.
            let unfinished = Set(radio.unfinishedMessages.map(\.index))
            let anomalous = anomalyReported || sawUnresolvedFragment
            let clean = earlyTraffic.isEmpty && unfinished.isEmpty && !anomalous
            try store.confirmStart(record.id, verified: clean)
            confirmedBatch = record.id
            if !clean {
                holdRelease = HoldRelease(id: record.id, generation: connection, awaiting: unfinished,
                                          failure: anomalous ? batchProblem ?? "an anomaly before confirmation" : nil)
            }
        } catch {
            fail("The sync record could not be saved (\(error)). Nothing from this batch is kept.")
            return
        }
        // Durable first, then everything held, in arrival order, through the live path: observation, conflict
        // detection, batch receive and capture. Each item is delivered only while this confirmed batch is still
        // receiving, or stopping, on this connection, exactly as live trailing traffic would be. Once a disconnect
        // begins or the batch ends, the rest is dropped.
        let id = record.id, generation = connection
        let held = earlyTraffic
        discardEarlyTraffic()
        var replayedAll = true
        for (replayed, traffic) in held.enumerated() {
            guard connection == generation, confirmedBatch == id, journal.active?.id == id,
                  phase == .receiving || phase == .stopping else {
                unresolvedTraffic("\(held.count - replayed) held message(s) or fragment error(s) dropped unreplayed")
                replayedAll = false
                break
            }
            replayingHeldTraffic = true
            receive(traffic.event, heldEvidence: traffic.evidence, receivedAt: traffic.receivedAt)
            replayingHeldTraffic = false
        }
        // The hold stays until the replayed messages' archive results are durable: archive work runs in order, so this
        // runs after all of them.
        if !replayedAll { holdReleaseFailed("held messages were dropped unreplayed") }
        queueHoldRelease()
    }

    /// A START that was never submitted: its hold is released, unless an anomaly is already known in this attempt.
    private func releaseUnsubmittedHold(_ id: UUID) {
        guard !anomalyReported, !sawUnresolvedFragment else { return }
        try? store.releaseHold(id)
    }

    /// The release is queued once: when no message unfinished at confirmation is still unfinished (each completed or
    /// was reported dropped), on the connection that confirmed START, behind every archive operation submitted so
    /// far (archive work runs in order).
    private func queueHoldRelease() {
        guard var release = holdRelease, !release.queued, release.failure == nil,
              !anomalyReported, !sawUnresolvedFragment, phase == .receiving || phase == .stopping else { return }
        guard connection == release.generation,
              !radio.unfinishedMessages.contains(where: { release.awaiting.contains($0.index) }) else { return }
        release.queued = true
        holdRelease = release
        let id = release.id
        work.submit({}) { [weak self] _ in self?.verifyHeld(id) }
    }

    /// Marks the pending release failed for good: the hold then stays and is settled as a lock. A lost link or an
    /// ended attempt counts only while the batch's gate is set; an archive failure or an anomaly always counts.
    private func holdReleaseFailed(_ reason: String, onlyWhileGated: Bool = false) {
        guard var release = holdRelease, release.failure == nil else { return }
        if onlyWhileGated {
            guard let record = journal.active, record.id == release.id, record.batchMayBeActive else { return }
        }
        release.failure = reason
        holdRelease = release
    }

    /// Releases the hold only if every held, replayed or completed early message reached the archive and its result is
    /// durable, on the same connection, with no failure or anomaly since.
    private func verifyHeld(_ id: UUID) {
        guard let release = holdRelease, release.id == id else { return }
        holdRelease = nil
        // The connection that confirmed START, unless that batch was already confirmed off: its link may then close.
        guard release.failure == nil, let record = journal.active, record.id == id,
              connection == release.generation || !record.batchMayBeActive,
              record.held, !anomalyReported, !sawUnresolvedFragment else { return }
        try? store.releaseHold(id)
    }

    private func capture(_ data: Data, receivedAt: Date) {
        let parsed = FlashPage.storageBufferPrefix(in: data)
        guard !parsed.buffers.isEmpty || !parsed.complete else { return }
        guard mayPersistBatchTraffic, let library, let record = journal.active, progress != nil else {
            holdReleaseFailed("a page could not be passed to the archive")
            return
        }
        let inspectOldest = progress?.oldestPageReport == nil
        work.submit({
            var results: [IngestResult] = []
            var report: OldestPageReport?
            do {
                if !parsed.complete { try library.preserve(data, index: 0, conflict: false) }
                for buffer in parsed.buffers {
                    let result = try library.ingest(buffer, during: record, receivedAt: receivedAt)
                    results.append(result)
                    if inspectOldest, report == nil, let index = result.index, index == record.window?.oldest {
                        report = OldestPageReport(buffer)
                    }
                }
                return (results, nil as String?, nil as UInt32?, report)
            } catch let error as KeeperArchiveError {
                if case let .unreadablePrimary(index, _) = error { return (results, error.localizedDescription, index, report) }
                return (results, error.localizedDescription, nil, report)
            } catch { return (results, error.localizedDescription, nil, report) }
        }) { [weak self] response in
            guard let self, self.journal.active?.id == record.id else { return }
            switch response {
            case let .success((results, error, invalidated, report)):
                if let report, self.progress?.oldestPageReport == nil { self.progress?.oldestPageReport = report }
                self.didCapture(results, malformed: !parsed.complete, failure: error, invalidated: invalidated)
            case let .failure(error): self.didCapture([], malformed: !parsed.complete, failure: error.localizedDescription)
            }
        }
    }

    private func didCapture(_ results: [IngestResult], malformed: Bool, failure: String?, invalidated: UInt32? = nil) {
        guard var current = progress else { return }
        let time = now()
        let previousCount = current.received
        // An identifiable page kept only as evidence still shows the Pendant is sending.
        var delivering = false
        var newAudioSeconds: TimeInterval = 0
        if malformed { current.malformedNotifications += 1 }
        for result in results {
            if result.changesArchive { archiveChanged = true }
            switch result {
            case let .stored(_, seconds):
                current.newPages += 1
                newAudioSeconds += seconds
            case .replay, .restored: current.replayed += 1
            case let .conflict(index):
                current.conflicts += 1
                if !anomalyReported { storageAnomaly("Conflicting archived bytes for page \(index) on \(target?.uuidString ?? "?").") }
            case let .unverified(index):
                current.unverified += 1
                if !anomalyReported { storageAnomaly("Unverified page \(index.map(String.init) ?? "?") on \(target?.uuidString ?? "?").") }
            }
            if let index = result.index {
                if current.window.contains(index) {
                    if deliveredIndices.insert(index).inserted {
                        delivering = true
                        if current.window.requires(index) { current.delivered += 1 }
                    }
                    if case .unverified = result { continue }
                    if receivedIndices.insert(index).inserted {
                        // A sealed open page is archived and covered, but this window never required it.
                        if current.window.requires(index) {
                            current.received += 1
                            switch result {
                            case .stored: current.newInWindow += 1
                            case .replay, .restored: current.savedInWindow += 1
                            case .conflict, .unverified: break
                            }
                            if current.firstPage == nil { current.firstPage = time }
                            current.lastPage = time
                        }
                    }
                } else {
                    current.outsideWindow += 1
                    // Out-of-order extras may cost a later replay. Never bridge a hole or count a repeat.
                    switch result {
                    case .stored, .replay, .restored:
                        if UInt64(index) == UInt64(current.window.newest) + 1 + UInt64(current.extraPrefix) {
                            current.extraPrefix += 1
                        }
                    case .unverified, .conflict: break
                    }
                    current.oldestExtra = min(current.oldestExtra ?? index, index)
                    current.newestExtra = max(current.newestExtra ?? index, index)
                }
            }
        }
        // Even a saved duplicate can be outside this batch. A later bad
        // notification must close the exception for the rest of the run.
        // Publish only a transition, never an observation per page.
        let cleanReplay = !archiveChanged && failure == nil && invalidated == nil &&
            current.received >= 32 && current.received < current.window.count && current.newPages == 0 &&
            current.conflicts == 0 && current.unverified == 0 && current.outsideWindow == 0 &&
            current.malformedNotifications == 0 && !current.invalidatedPage
        // Evidence belongs only to the batch whose pages were just checked.
        // A trailing capture after STOP cannot grant permission to its successor.
        let replay = cleanReplay && phase == .receiving ? journal.active?.id : nil
        if savedAudioReplayBatch != replay { savedAudioReplayBatch = replay }
        if newAudioSeconds > 0 {
            if !requestedCharging { onNewAudioArchived?() }
            automation?.addedAudio(seconds: newAudioSeconds, now: time, firstInBatch: !requestedCharging)
            requestedCharging = true
        }
        if let invalidated {
            current.invalidatedPage = true
            if receivedIndices.remove(invalidated) != nil, current.window.requires(invalidated) {
                current.received -= 1
            }
        }
        setProgress(current)
        if let failure {
            holdReleaseFailed("the archive could not save a page")
            if !protectedDataAvailable { waitForUnlock = true }
            let reason = "The archive couldn’t save pages (\(failure)). Previously saved pages remain in the archive."
            if phase == .receiving {
                stopBatch(reason: reason)
            } else {
                stopReason = reason
                stoppedForUnverified = false
            }
            return
        }
        guard phase == .receiving else { return }
        if current.received == current.window.count {
            setProgress(current, forceDisplay: true)
            stopBatch(reason: nil)
        } else if current.delivered == current.window.count {
            setProgress(current, forceDisplay: true)
            stopBatch(reason: Self.unverifiedDelivery(current.window.count - current.received))
            stoppedForUnverified = phase == .stopping
        } else if current.received > previousCount || delivering {
            armStallTimer()
            // A refresh's job is to establish a working Bluetooth stream. Wait for
            // separate archive callbacks advancing distinct required pages so one
            // buffered response or duplicate cannot release the refresh. The live
            // BLE stream keeps its stall timer, journal and normal STOP handshake.
            // This completes only the scheduler request, never the sync itself.
            if refreshCompletion != nil, previousCount > 0, current.received > previousCount,
               attempt == .automatic, purpose == .sync, linked, canContinueLockedCapture,
               let confirmedBatch, confirmedBatch == journal.active?.id, journal.active?.startConfirmed == true,
               !startResponsePending, holdRelease == nil, !replayingHeldTraffic,
               !sawUnresolvedFragment, !anomalyReported, batchProblem == nil,
               current.conflicts == 0, current.unverified == 0, current.malformedNotifications == 0,
               !current.invalidatedPage, reserved == nil, trialRecorder == nil, !storagePending,
               activeFreeingJobs == 0, !maintainingStorage {
                recordBluetoothDiagnostic(detail: "Refresh established an active Bluetooth download")
                completeRefresh(true)
            }
        }
    }

    /// Diagnostics only: records a status reply to the outstanding stop or fresh-status request that the
    /// unchanged check in `confirmStop` will refuse. It never clears or holds the gate.
    private func noteStopRejection(_ data: Data) {
        let fields = (try? TrialStorageSnapshot.fieldNumbers(in: data)) ?? []
        if !fields.contains(5), !fields.contains(2) {
            let stage: StatusRejectionEvent.Phase = phase == .stopping ? .stopConfirmation : purpose == .freshStatus ? .freshStatus : .cleanupStop
            noteUnexaminedReply(data, phase: stage, request: stopStatusRequest)
            return
        }
        guard let request = stopStatusRequest, fields.contains(5),
              (try? TrialStorageSnapshot.confirmsBatchStopped(data, requestID: request)) != true else { return }
        let diagnosis = TrialStorageSnapshot.batchStoppedDiagnosis(data, requestID: request)
        stopRejection = Self.rejectionSuffix(diagnosis)
        let stage: StatusRejectionEvent.Phase = phase == .stopping ? .stopConfirmation : purpose == .freshStatus ? .freshStatus : .cleanupStop
        recordStatusRejection(data, phase: stage, request: request, diagnosis: diagnosis)
    }

    private func stopBatch(reason: String?) {
        guard phase == .receiving else { return }
        savedAudioReplayBatch = nil
        // Unconfirmed: nothing open in the reassembler can belong to a usable batch, and 64 open groups would make
        // the reassembler refuse the OFF status itself.
        if startResponsePending { unresolvedFragments(radio.discardPartialMessages(), "dropped at STOP of an unconfirmed batch") }
        abandonUnconfirmedStart("dropped at STOP of an unconfirmed batch")
        stopReason = reason
        stopStatusRequest = nil
        stopRejection = ""
        phase = .stopping
        message = "Stopping the download and confirming the Pendant is idle…"
        if reserved?.observing != true {
            background?.begin { [weak self] in self?.background?.end() }
        }
        arm(timing.stop) { [weak self] in
            guard let self else { return }
            self.fail("The Pendant didn’t confirm that the download stopped." + self.stopRejection)
        }
        do { try send(.stopBatch) }
        catch { fail("Could not send the stop command (\(error)).") }
    }

    private func confirmStop(_ data: Data) throws {
        observeStorage(data, request: stopStatusRequest)
        noteStopRejection(data)
        // Reported for every batch, confirmed or not; it persists no radio bytes. Only a confirmed follow-up
        // observation fails here, so an unconfirmed STOP still finishes to OFF.
        if let request = stopStatusRequest, batch != nil,
           (try? StorageFreeingStatus.matchesResponse(data, requestID: request)) == true,
           (try? TrialStorageSnapshot.confirmsBatchStopped(data, requestID: request)) != true {
            storageAnomaly("Invalid matching stop status for request \(request).")
            if reserved?.observing == true, mayPersistBatchTraffic { throw StorageFreeingError.unexpectedStatus }
        }
        guard let request = stopStatusRequest, let target,
              (try? TrialStorageSnapshot.confirmsBatchStopped(data, requestID: request)) == true,
              let record = journal.active, record.batchMayBeActive else { return }
        // Only a batch this attempt confirmed may wait for its own release; cleanup never does.
        try settleHold(record, "its batch was confirmed off", releaseQueued: phase == .stopping)
        try store.clearGate(peripheral: target, requestID: request, fresh: purpose == .freshStatus)
        pairingAnswered()
        stopStatusRequest = nil
        recoveryNeeded = false
        if phase == .stopping {
            // The OFF gate can be cleared immediately. Finish only after every earlier
            // notification has delivered its durable result, including trailing evidence.
            let drain = { [weak self] in
                guard let self else { return }
                self.endingBatch = record.id
                let library = self.library
                self.work.submit({ library?.finishSyncWitnesses(for: record.id) }) { [weak self] _ in
                    self?.finishSync(for: record.id)
                }
            }
            // A batch whose START was never confirmed is only cleanup: no observation, no reservation, no `.freeing`.
            let confirmed = mayPersistBatchTraffic
            // Before any other condition, so an earlier disqualification never skips it.
            let resolved = fragmentsResolved(at: "the stop status")
            // Record the matching OFF bounds even when locked or storage freeing is unavailable.
            // This is evidence for sync reporting only, never a storage-freeing witness.
            if confirmed, resolved, let stop = try? StorageState(payload: data) {
                progress?.stopWindow = SyncWindow(stop)
            }
            if !usesBacklogAutoFree, let witness = batch, confirmed, resolved, freeingAvailable, !reconciliationBlocked,
               protectedDataAvailable, !suppressStorageWork {
                do {
                    let stop = try StorageFreeingStatus(payload: data, scope: witness.scope, connection: connection, requestID: request)
                    try batch?.finish(stop)
                    if reserved == nil { _ = reserve(witness.scope) }
                    stoppedWitness = batch
                } catch StorageFreeingError.recordingGrew where reserved?.observing != true {
                    storageFreeingNotice = "The Pendant recorded new pages. Storage freeing will wait for the next sync."
                } catch {
                    if witness.rejection == nil { storageAnomaly("Invalid batch observation on \(target): \(error)") }
                }
            } else if reserved == nil, usesBacklogAutoFree, confirmed, resolved,
                      !maintainingStorage, !exporting, !storagePending, !reconciliationBlocked,
                      let stopState = try? StorageState(payload: data),
                      let stopScope = try? PageScope(device: target.uuidString, session: stopState.session, epoch: KeeperArchive.epoch),
                      let stopStatus = try? StorageFreeingStatus(backlogPayload: data, scope: stopScope, connection: connection, requestID: request),
                      let stored = stopStatus.storedRange,
                      UInt64(stored.upperBound) - UInt64(stored.lowerBound) >= 64 {
                progress?.backlogStopValidated = true
                if !lockedDuringSync, !suppressStorageWork, archiveReady, protectedDataAvailable {
                    _ = reserve(stopScope, allowBacklogStatus: true, timeout: max(timing.status, 25))
                    pendingAutoBacklogFree = true
                }
            }
            batch = nil
            // `.freeing` needs every one of these; anything else is the plain cleanup path.
            if confirmed, resolved, let reserved, reserved.failure == nil, !suppressStorageWork,
               ((!reconciliationBlocked && stoppedWitness != nil) || pendingAutoBacklogFree) {
                phase = .freeing
                cancelTimer()
                drain()
            } else { disconnect(then: drain, onTimeout: drain) }
            return
        }
        // An interrupted batch is now confirmed off. Retire it; its saved pages stay in the archive.
        // A held record was already locked by `settleHold` before the gate cleared.
        let interruption = lastInterruptionDetail
        lastInterruptionDetail = nil
        let interruptedNote = interruption.map { "\($0) Stopped on a later connection." } ?? "Stopped on a later connection."
        try commit(outcome(for: journal.active ?? record, result: .interrupted, note: interruptedNote))
        lastOutcome = journal.history.last
        outstanding = journal.outstanding ?? []
        if attempt != nil, purpose == .cleanup(thenSync: false),
           returningBatch == record.id, !usedImmediateResume {
            // Only after correlated OFF, durable retirement and disconnect.
            // Never enter the owner-initiated storage path or reuse a stale status.
            usedImmediateResume = true
            disconnect(then: { [weak self] in
                guard let self else { return }
                guard self.returningBatch == record.id, !self.recoveryExpired,
                      self.automation?.state.enabled == true, self.automation?.state.qualified == true,
                      self.pendant?.id == record.peripheral, self.journal.active == nil,
                      self.readyForReturn, self.canStartArchive, let grant = self.backgroundGrant() else {
                    // OFF and retirement succeeded. A missing grant, lock or
                    // cancellation here is a deferral, not a failed recorder check.
                    self.attempt = nil
                    self.end("Interrupted download stopped. Waiting for the next sync.")
                    return
                }
                // Keep the initiating attempt's origin for a manual copy.
                self.returningBatch = nil
                self.retryingReturn = true
                self.automaticCleanupUsed = false
                self.recordBluetoothDiagnostic(detail: "Interrupted download confirmed off. Checking for a new batch.")
                self.begin(.sync, grant: grant)
            })
        } else if purpose == .cleanup(thenSync: true) {
            disconnect(then: { [weak self] in
                guard let self else { return }
                if self.storagePending {
                    // Still the owner's Sync now, so a backoff does not hold it, also when it must wait for a lock.
                    self.reconciliationRequested = true
                    self.ownerRequestedReconciliation = true
                }
                if self.storagePending, !self.reconciliationBlocked {
                    self.end("Interrupted download stopped. Checking the pending storage request.")
                } else {
                    self.purpose = .sync
                    self.automaticCleanupUsed = false
                    self.setProgress(nil, forceDisplay: true)
                    self.bindNewGeneration()
                    self.connect()
                }
            })
        } else {
            let stopSummary = interruption.map { "\($0) The interrupted download is stopped. You can sync now." }
                ?? "The interrupted download is stopped. You can sync now."
            disconnect(then: { [weak self] in
                self?.end(stopSummary)
            })
        }
    }

    private func finishSync(for id: UUID) {
        guard endingBatch == id, let record = journal.active, record.id == id, let current = progress else { return }
        let covered = receivedIndices.sorted()
        let missingRanges = current.window.stored.map { $0.removing(covered) } ?? []
        let missing = missingRanges.reduce(0) { $0 + $1.count }
        // Every required index was delivered. Count only those still lacking a verified copy now.
        if stoppedForUnverified { stopReason = missing == 0 ? nil : Self.unverifiedDelivery(missing) }
        let window = current.window
        let contradiction = window.agreesWithOccupiedSlots ? nil
            : Self.contradictoryStatus(oldest: Int64(window.oldest), newest: Int64(window.newest),
                                       occupied: window.totalPages &- window.freePages) + " Pages it sent are saved."
        let complete = stopReason == nil && missing == 0 && contradiction == nil
        let note = [stopReason, contradiction].compactMap { $0 }.joined(separator: " ")
        var result = outcome(for: record, result: complete ? .complete : .incomplete, note: note)
        result.oldestPageReport = current.oldestPageReport
        result.received = current.received
        result.newPages = current.newPages
        result.replayed = current.replayed
        result.conflicts = current.conflicts
        result.unverified = current.unverified + current.malformedNotifications
        result.outsideWindow = current.outsideWindow
        result.confirmedRecordingGrowth = current.confirmedRecordingGrowth
        result.missing = missing
        result.missingRanges = missingRanges
        var validatedBatch: Bool {
            current.backlogStopValidated && !current.invalidatedPage &&
            !record.held && record.holdLocked != true && !downloadsOnStopUsed &&
            !anomalyReported && !sawUnresolvedFragment && batchProblem == nil
        }
        if result.isClean, window.freePages == 0, window.count > 64, validatedBatch,
           let stop = current.stopWindow, stop.freePages == 0, stop.totalPages == window.totalPages,
           stop.oldest == window.oldest, stop.newest == window.newest, stop.session >= window.session {
            result.fullWindowStopSession = stop.session
        }
        do { try commit(result, covered: covered) }
        catch { end("The sync stopped cleanly but its record could not be saved (\(error))."); return }
        automation?.downloadCommitted(result)
        verified = result.isClean
        completedWithGrowth = current.confirmedRecordingGrowth && result.hasVerifiedCoverage && !verified
        if let recorder = record.peripheral, let stop = current.stopWindow,
           result.hasVerifiedCoverage, !sawUnresolvedFragment, !downloadsOnStopUsed,
           current.coversStop(stop, receivedNewest: receivedIndices.contains(window.newest)) {
            coveredDownload = CoveredDownload(recorder: recorder, window: stop, finished: result.finished,
                                              archiveGeneration: KeeperArchive.privacyGeneration)
        }
        if verified { maintenanceDue = true }
        lastOutcome = result
        outstanding = journal.outstanding ?? []
        var text = complete
            ? "Synced. \(current.newPages.formatted()) new pages saved; \(current.replayed.formatted()) were already archived."
            : stopReason == nil && missing == 0 ? note
            : (note.isEmpty ? "The sync ended early." : note) + " \(missing.formatted()) of \(current.window.count.formatted()) pages still to download."
        if current.conflicts > 0 {
            text += " \(current.conflicts) page(s) differed from the archived copy and were kept separately for review."
        }
        var retry: AutoFreeRetry?
        if verified || completedWithGrowth, usesBacklogAutoFree, validatedBatch,
           let stop = current.stopWindow, let device = record.peripheral, device == target {
            let candidate = AutoFreeRetry(sync: id, recorder: device, stop: stop, oldest: window.oldest,
                                          completedBatch: true)
            if candidate.limit(for: result) != nil {
                retry = candidate
                if lockedDuringSync {
                    deferAutoFree(candidate)
                    if waitingAutoFree != nil { text += " Auto-free will recheck after unlock." }
                }
            }
        }
        if pendingAutoBacklogFree {
            pendingAutoBacklogFree = false
            endingBatch = nil
            stoppedWitness = nil
            if let retry, !lockedDuringSync, !suppressStorageWork, let link = reserved, link.failure == nil,
               let target, let library, archiveReady, protectedDataAvailable, !maintainingStorage, !exporting {
                purpose = .freeBacklog
                resetBacklogSessionState(automatic: true, prefix: complete ? "Synced \(current.newPages.formatted()) new pages." : nil)
                activeAutoFree = retry
                runBacklogFreeing(link, target: target, library: library)
                return
            }
            end(text, retryAfterDisconnect: retryAfterStall && missing > 0)
            return
        }
        if let link = reserved {
            endingBatch = nil
            let witness = stoppedWitness
            stoppedWitness = nil
            guard verified, let witness, link.failure == nil, let freeing else {
                end(text)
                return
            }
            if link.observing {
                // Core's `confirm` checks for unresolved fragments when the trial would pass.
                phase = .freeing
                link.finishObservation(witness)
                return
            }
            let supervised = trialRecorder != nil && trialRecorder == target && foreground
            runFreeing(link) {
                let performed = try await freeing.afterSync(witness, supervised: supervised, on: link, validate: {
                    try self.checkReservation(link, supervised: supervised)
                    // Also run with the fresh pre-write status, before Core saves its intent.
                    try self.requireResolvedFragments(at: "the storage-free write")
                }, confirm: {
                    self.pairingAnswered(on: link)
                    try self.requireResolvedFragments(at: supervised ? "the trial pass" : "the confirmed storage-free write")
                }, submitted: {
                    // Only a fresh accepted status permits the write.
                    self.pairingAnswered(on: link)
                    self.refreshFreeingState()
                }, observe: { after in
                    self.pairingAnswered(on: link)
                    return try await self.observeFollowingBatch(after, on: link)
                })
                if !performed && supervised {
                    self.storageFreeingNotice = "No eligible pages yet. Keep at least 64 pages and allow 24 hours after verification."
                }
            }
        } else { end(text, retryAfterDisconnect: retryAfterStall && missing > 0) }
    }

    private func commit(_ outcome: SyncOutcome, covered: [UInt32] = []) throws {
        if let record = journal.active, record.id == outcome.id { try settleHold(record, "it was retired") }
        try store.complete(outcome, covered: covered)
        if let library, protectedDataAvailable, recordingDates.complete { onArchiveNeedsScheduling?(library) }
    }

    private func outcome(for record: SyncRecord, result: SyncOutcome.Result, note: String) -> SyncOutcome {
        var outcome = SyncOutcome(id: record.id, peripheral: record.peripheral, window: record.window, started: record.started,
                                  finished: now(), result: result, origin: record.origin, note: note)
        if let window = record.window {
            outcome.needsCoverageReconciliation = result == .interrupted
            outcome.missing = window.count
            outcome.missingRanges = window.stored.map { [$0] } ?? []
        }
        return outcome
    }

    private func disconnect(then next: @escaping () -> Void, onTimeout: (() -> Void)? = nil, cleanup: Bool = false) {
        if radioClosed { next(); return }
        phase = .disconnecting
        afterDisconnect = next
        cleanupScheduled = cleanup
        arm(timing.disconnect) { [weak self] in
            guard let self, self.phase == .disconnecting, self.afterDisconnect != nil else { return }
            self.connection = UUID()
            self.radio.event = nil
            self.radio.retire()
            self.radioClosed = true
            self.afterDisconnect = nil
            self.cleanupScheduled = false
            self.automaticCleanupUsed = true
            if let onTimeout { onTimeout() }
            else {
                let message = self.journal.active?.batchMayBeActive == true
                    ? "Disconnect timed out." : "Disconnect timed out. Tap Sync now to try again."
                self.end(message)
            }
        }
        radio.disconnect()
    }

    private func runAfterDisconnect() {
        guard phase == .disconnecting, let next = afterDisconnect else { return }
        afterDisconnect = nil
        cleanupScheduled = false
        cancelTimer()
        next()
    }

    /// A timeout, radio failure or unexpected disconnect.
    private func fail(_ reason: String) {
        guard phase != .idle else { return }
        if phase == .receiving {
            stopBatch(reason: reason)
            return
        }
        end(reason, retryAfterDisconnect: retryAfterStall)
    }

    private func end(_ text: String, retryAfterDisconnect: Bool = false, retryBacklogAfterDisconnect: Bool = false) {
        cancelClockCheck()
        retryAfterStall = false
        if let current = progress { setProgress(current, forceDisplay: true) }
        // Before anything else, even a repeated end: an open or link-dropped message is reported, never lost.
        if downloadsOnRecovery != nil || !radio.unfinishedMessages.isEmpty {
            unresolvedFragments(radio.discardPartialMessages(), "dropped when the attempt ended")
        }
        abandonUnconfirmedStart("dropped when the attempt ended")
        holdReleaseFailed("the attempt ended before the batch was confirmed off", onlyWhileGated: true)
        // A cleanup reconnect is already scheduled for when this link closes. A second end (a replayed or trailing
        // error, a failure while disconnecting) neither replaces nor cancels it, nor its disconnect timeout.
        if cleanupScheduled, phase == .disconnecting { return }
        cancelTimer()
        let allowBacklogRetry = retryBacklogAfterDisconnect && canAutoRetryBacklog
        let allowRetry = !allowBacklogRetry && retryAfterDisconnect && !sawUnresolvedFragment && !storageFreeingInUse &&
            attempt == .manual && canContinueLockedCapture && manualReconnectRetries > 0
        if let recovery = downloadsOnRecovery {
            downloadsOnRecovery = nil
            // Best effort: no gate depends on this record, and the next attempt checks the mode again. A STOP already
            // confirmed OFF (`offConfirmed`) is not recorded again as unconfirmed.
            if recovery != .offConfirmed, let target {
                try? store.recordDownloadsOnRecovery(.downloadsOnStopUnconfirmed, peripheral: target, requestID: nil, detail: text)
            }
        }
        if let batchProblem { reserved?.invalidate(StorageFreeingError.unexpectedDelivery(batchProblem)) }
        else { reserved?.invalidate(CancellationError()) }
        reserved = nil
        freeingJob?.cancel()
        freeingJob = nil
        if !allowBacklogRetry {
            activeAutoFree = nil
            backlogWriteUnconfirmed = false
            backlogFreeingProgress = nil
            backlogAutomatic = false
            autoBacklogFreePrefix = nil
        }
        pendingAutoBacklogFree = false
        batch = nil
        savedAudioReplayBatch = nil
        confirmedBatch = nil
        discardEarlyTraffic()
        stoppedWitness = nil
        trialRecorder = nil
        endingBatch = nil
        let gate = journal.active?.batchMayBeActive == true
        recoveryNeeded = gate
        candidates = [:]
        preflightRequest = nil
        stopStatusRequest = nil
        // A saved peripheral can exist even when it no longer answers. Spend the one cleanup
        // retry on live discovery if we lost it before link-up. A status check stays status-only.
        let rediscover = phase == .connecting && !linked && (outOfRange == .timedOut || radioClosed)
            && target != nil && target == journal.active?.peripheral
        if gate && !automaticCleanupUsed && (purpose != .freshStatus || rediscover) {
            automaticCleanupUsed = true
            lastInterruptionDetail = rediscover ? nil : text
            let thenSync = allowRetry && journal.active?.held != true
            if thenSync {
                manualReconnectRetries -= 1
                let retryNumber = timing.foregroundReconnectRetries - manualReconnectRetries
                activeManualRetryLabel = "retry \(retryNumber) of \(timing.foregroundReconnectRetries)"
                message = text + " Reconnecting to stop and continue (\(activeManualRetryLabel ?? ""))…"
            } else {
                activeManualRetryLabel = nil
                message = purpose == .freshStatus ? "Reconnecting to check the Pendant…"
                    : text + " Reconnecting to make sure the Pendant stopped sending…"
            }
            let retry: Purpose = purpose == .freshStatus ? .freshStatus : .cleanup(thenSync: thenSync)
            disconnect(then: { [weak self] in self?.begin(retry, rediscover: rediscover) }, cleanup: true)
            return
        }
        if !gate && allowBacklogRetry && radioClosed {
            backlogTotalRetries += 1
            if !backlogProgressThisConnection {
                backlogZeroProgressRetries += 1
            }
            backlogMaxChunk = max(64, backlogMaxChunk / 2)
            recordBluetoothDiagnostic(detail: "Backlog free auto-reconnecting (retry \(backlogTotalRetries), zeroProgress=\(backlogZeroProgressRetries), freed=\(backlogSessionFreed), nextMaxChunk=\(backlogMaxChunk))")
            connection = UUID()
            radio.event = nil
            phase = .finding
            message = backlogSessionFreed > 0
                ? "Reconnecting to Pendant to continue freeing (\(backlogSessionFreed.formatted()) freed so far)…"
                : "Reconnecting to Pendant to continue freeing…"
            arm(timing.reconnectDelay) { [weak self] in
                guard let self, self.phase == .finding, !self.backlogUserCancelled else { return }
                self.begin(.freeBacklog)
            }
            return
        }
        if !gate && allowRetry && radioClosed {
            manualReconnectRetries -= 1
            let retryNumber = timing.foregroundReconnectRetries - manualReconnectRetries
            activeManualRetryLabel = "retry \(retryNumber) of \(timing.foregroundReconnectRetries)"
            connection = UUID()
            radio.event = nil
            phase = .finding
            message = text + " Reconnecting (\(activeManualRetryLabel ?? ""))…"
            arm(timing.reconnectDelay) { [weak self] in
                guard let self, self.phase == .finding else { return }
                self.begin(.sync)
            }
            return
        }
        if !radioClosed {
            disconnect(
                then: { [weak self] in
                    self?.end(text, retryAfterDisconnect: allowRetry, retryBacklogAfterDisconnect: allowBacklogRetry)
                },
                onTimeout: allowBacklogRetry ? { [weak self] in
                    self?.end(text, retryBacklogAfterDisconnect: true)
                } : nil
            )
            return
        }
        lastInterruptionDetail = nil
        activeManualRetryLabel = nil
        manualReconnectRetries = 0
        // A resumed copy may lose its link again before making progress.
        // Keep spacing across the entire recovery chain until the gate is gone.
        if !gate {
            returningBatch = nil
            retryingReturn = false
        }
        let retryReturn = waitingForReturn
        recoveryCheck = retryReturn ? now().addingTimeInterval(AutoSyncScheduler.appSwitchSpacing) : nil
        usedImmediateResume = false
        recoveryExpired = false
        if retryReturn {
            message = text + " Keeper will retry automatically with your original Pendant nearby."
        } else {
            message = gate
                ? text + " The Pendant may still be sending. Tap “Stop interrupted sync” with the Pendant nearby."
                : text
        }
        recoveryFailure = gate ? message : nil
        afterDisconnect = nil
        backgroundDeadline?.cancel()
        backgroundDeadline = nil
        // Only sync attempts hold background time. A queued diagnostics write may be lost on suspension; the
        // file is replaced atomically, so it keeps its earlier contents.
        background?.end()
        // A complete automatic download with explained growth counts as a sync, but its
        // original snapshot must not let a later wake skip checking the new recordings.
        let success = !gate && (verified || skippedRecent || (attempt == .automatic && completedWithGrowth))
        // A verified check satisfies any wake deferred while it ran or before it.
        if success {
            pendingWakes = []
            lostTransfer = false
        }
        // A completed check that found no recorder is not a failed refresh. An expired one did not complete.
        var checkedOutOfRange = false
        if let automation, let attempt {
            if success, let snapshot = checkedSnapshot, let target {
                automation.succeeded(automatic: attempt == .automatic, snapshot: snapshot,
                                     recorder: target, now: now(), skipped: skippedRecent,
                                     recordingGrew: completedWithGrowth, addedAudio: requestedCharging)
            } else if attempt == .automatic && !waitForUnlock && automation.state.enabled {
                let lostLink = purpose == .sync && lostTransfer && radio.unavailable != KeeperRadioPower.permissionOff
                if retryReturn && (lostLink || outOfRange != nil || radio.unavailable == KeeperRadioPower.off) {
                    // A missing link must not spend the only return wake on a failure delay.
                    // Do not count a search as a completed sync or clear any existing fault.
                    recordBluetoothDiagnostic(detail: "Waiting for the original Pendant after an interrupted transfer")
                } else if !gate, let outOfRange {
                    automation.unreachable(now: now())
                    message = Self.notInRange
                    checkedOutOfRange = outOfRange == .timedOut
                } else { automation.failed(now: now()) }
            }
        }
        attempt = nil
        downloadsOnStopUsed = false
        checkedSnapshot = nil
        verified = false
        skippedRecent = false
        completedWithGrowth = false
        outOfRange = nil
        linked = false
        requestedCharging = false
        completeRefresh(success || checkedOutOfRange || (purpose == .reconcile && !storagePending && !gate))
        connection = UUID()
        radio.event = nil
        phase = .idle
        guard activeFreeingJobs == 0 else { return }
        configureAutomation()
        startDueMaintenance()
        refreshSummary()
    }

    // MARK: Progress, Diagnostics & Timers

    private func setProgress(_ next: Progress?, forceDisplay: Bool = false) {
        progress = next
        guard let next else {
            displayedProgress = nil
            lastProgressPublish = nil
            return
        }
        let time = now()
        let due = lastProgressPublish.map { time.timeIntervalSince($0) >= 0.25 } ?? true
        if forceDisplay || displayedProgress == nil || next.received <= 1 || next.received == next.window.count || due {
            displayedProgress = next
            lastProgressPublish = time
        }
    }

    private func disconnectMessage(reason: String?, detail: String?) -> String {
        if let reason { return reason }
        var text = "The Pendant disconnected"
        if let detail, !detail.isEmpty { text += " (\(detail))" }
        if let progress, phase == .receiving || phase == .stopping {
            text += " at \(progress.received.formatted()) of \(progress.window.count.formatted()) pages"
        }
        return text + "."
    }

    private var stallTimeout: Double {
        protectedDataAvailable ? timing.stall : timing.backgroundStall
    }

    private func armStallTimer() {
        let timeout = stallTimeout
        arm(timeout) { [weak self] in
            guard let self else { return }
            self.recordBluetoothDiagnostic(detail: "No pages received for \(Int(timeout))s (stall timeout)")
            self.retryAfterStall = self.canAutoRetryForegroundDrop(reason: nil)
            self.stopBatch(reason: "The Pendant stopped sending pages. Tap Sync now to continue; saved pages are kept.")
        }
    }

    private func notifyKeepScreenAwakeIfNeeded() {
        let active = shouldKeepScreenAwake
        guard active != lastKeepScreenAwake else { return }
        lastKeepScreenAwake = active
        onKeepScreenAwakeChanged?(active)
    }

    private func canAutoRetryForegroundDrop(reason: String?) -> Bool {
        guard reason == nil,
              attempt == .manual,
              purpose == .sync,
              canContinueLockedCapture,
              manualReconnectRetries > 0,
              !storageFreeingInUse,
              !sawUnresolvedFragment,
              downloadsOnRecovery == nil,
              !startResponsePending,
              holdRelease == nil,
              radio.unfinishedMessages.isEmpty,
              journal.active?.held != true,
              phase == .connecting || phase == .checkingStatus || phase == .receiving else { return false }
        return true
    }

    private func recordBluetoothDiagnostic(detail: String) {
        diagnosticsStore.recordBluetoothEvent(
            phase: String(describing: phase),
            received: progress?.received,
            total: progress?.window.count,
            detail: detail
        )
        diagnostics = diagnosticsStore.diagnostics
    }

    private func arm(_ seconds: Double, _ action: @escaping @MainActor () -> Void) {
        timer?.cancel()
        timer = scheduler.after(seconds, action)
    }

    private func cancelTimer() {
        timer?.cancel()
        timer = nil
    }
}
