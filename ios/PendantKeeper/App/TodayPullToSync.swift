import Foundation

/// Pulling Today down starts the same sync as the Sync tab's "Sync now" (`SyncEngine.syncNow`), under the same
/// guards as that button: it is offered only while the engine is idle and enabled only while it can sync. So a pull
/// never starts a second transfer, and never one the button would refuse.
enum TodayPullToSync: Equatable {
    case start
    /// A sync, check or storage job is already running.
    case busy
    /// Idle but unable to sync (archive not ready, a journal problem, storage work): the button is disabled too.
    case unavailable

    static func decide(idle: Bool, canSync: Bool) -> TodayPullToSync {
        guard idle else { return .busy }
        return canSync ? .start : .unavailable
    }

    static let unavailableNote = "Sync isn’t available right now. Open Pendant › Sync for details."
    static let choosePendantNote = "Choose your Pendant in Pendant › Sync."
    static let finishedNote = "Sync finished."
    static let exportNote = "Sync will start when the export finishes."
    static let storageCheckNote = "Keeper will check the Pendant’s storage first, as soon as it can."

    /// A short line for Today from the engine's own message: a pull that ended (failed, deferred, finished) keeps
    /// saying why, and a chooser prompt points to Pendant › Sync instead.
    static func outcome(_ message: String) -> String {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return finishedNote }
        if text.hasPrefix("Choose your Pendant") || text.hasPrefix("Identify the original recorder") {
            return choosePendantNote
        }
        return text
    }
}

/// What Today says about its last pull. Pure, so the transitions are tested on Linux.
///
/// It follows what `syncNow` reports it did (`SyncEngine.SyncNowResult`), never engine state read afterwards. A pull
/// that starts, joins or queues a sync waits for it, and its outcome (the engine's own message when the attempt ends,
/// not the idle hint that follows it) replaces any note. A pull whose attempt ended at once keeps that message. A
/// pull that can't start says why only while that is still true. Another sync's start clears an outcome nobody is
/// waiting for.
struct TodayPullTracker: Equatable {
    enum Note: Equatable {
        /// How the pull's sync ended, or why it is queued.
        case outcome(String)
        /// Why it couldn't start; shown only while the engine still can't sync.
        case unavailable(String)
        /// Kept until the export finishes; shown only while the engine still keeps it.
        case waitingForExport
    }

    private(set) var note: Note?
    /// The pull's sync is running, or queued behind an export or a storage check.
    private(set) var awaitingOutcome = false

    /// A pull while a sync runs joins it: its outcome is reported when it ends.
    mutating func joinedRunningSync() {
        awaitingOutcome = true
        note = nil
    }

    mutating func couldNotStart(_ reason: String) {
        awaitingOutcome = false
        note = .unavailable(reason)
    }

    /// Right after `syncNow`, with what it reports it did.
    /// `journalProblem` is the engine's after the call: `syncNow` reports one before anything else, so a
    /// `.notStarted` while it is set is that problem, which blocks syncing only until Retry (#48).
    mutating func afterSyncNow(_ result: SyncEngine.SyncNowResult, journalProblem: String?) {
        switch result {
        case .running:
            joinedRunningSync()
        case .keptForExport:
            awaitingOutcome = true
            note = .waitingForExport
        case .storageCheckQueued:
            // A storage check the owner asked for, which can't start yet; it runs (and reports) when it can.
            awaitingOutcome = true
            note = .outcome(TodayPullToSync.storageCheckNote)
        case .notStarted:
            if let journalProblem {
                // Shown while it blocks syncing; it goes once Retry fixes it (`canSync` true again).
                couldNotStart(journalProblem)
                return
            }
            guard case .notStarted(let message) = result else { return }
            // Refused, or begun and ended inside `syncNow` (Bluetooth off or not allowed), so no phase change will
            // report it. Kept like any outcome: `canSync` doesn't look at Bluetooth, so it must not hide with it.
            awaitingOutcome = false
            note = .outcome(TodayPullToSync.outcome(message))
        }
    }

    /// The engine's phase changed. `message` is the engine's own message (`SyncEngine.message`), captured when
    /// the attempt ends.
    mutating func phaseChanged(wasIdle: Bool, isIdle: Bool, message: String) {
        if wasIdle, !isIdle {
            // A sync began. One this pull waits for shows its live status; any other clears a stale note.
            note = nil
        } else if !wasIdle, isIdle, awaitingOutcome {
            awaitingOutcome = false
            note = .outcome(TodayPullToSync.outcome(message))
        }
    }

    /// The engine stopped keeping the pull for the export (`SyncEngine.syncWaitsForExport` turned false). A sync it
    /// started reports through `phaseChanged`. Otherwise, with the engine idle, it was held by a journal problem
    /// (kept for Retry; shown only while it blocks syncing), dropped (`SyncEngine.keptTapDropped`: the owner left
    /// Keeper, so nothing will start), or begun and ended at once (`message` says how).
    mutating func exportWaitEnded(idle: Bool, journalProblem: String?, dropped: Bool, message: String) {
        guard note == .waitingForExport, idle else { return }
        if let journalProblem {
            couldNotStart(journalProblem)
        } else if dropped {
            awaitingOutcome = false
            note = nil
        } else {
            awaitingOutcome = false
            note = .outcome(TodayPullToSync.outcome(message))
        }
    }

    /// What Today shows under its list: the running sync's status, else the pull's note. Never the Sync tab's
    /// chooser text, and never the export note once the engine no longer keeps the pull.
    func status(idle: Bool, choosing: Bool, canSync: Bool, exportWaiting: Bool, engineStatus: String) -> String? {
        if choosing { return TodayPullToSync.choosePendantNote }
        if !idle { return TodayPullToSync.outcome(engineStatus) }
        switch note {
        case .outcome(let text): return text
        case .unavailable(let text): return canSync ? nil : text
        case .waitingForExport: return exportWaiting ? TodayPullToSync.exportNote : nil
        case nil: return nil
        }
    }
}
