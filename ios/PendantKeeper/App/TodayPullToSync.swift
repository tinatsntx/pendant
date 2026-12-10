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

    static let busyNote = "A sync is already running."
    static let unavailableNote = "Sync isn’t available right now. Open the Sync tab for details."
    static let choosePendantNote = "Choose your Pendant on the Sync tab."
    static let finishedNote = "Sync finished."

    /// What Today shows under its list: the running sync's status, or the last pull's outcome while idle. Never the
    /// Sync tab's chooser text: choosing or identifying a Pendant happens on the Sync tab.
    static func status(idle: Bool, choosing: Bool, engineStatus: String, note: String?) -> String? {
        if choosing { return choosePendantNote }
        return idle ? note : outcome(engineStatus)
    }

    /// A short line for Today from the engine's message: a pull that ended (failed, deferred, finished) keeps saying
    /// why, and a chooser prompt points to the Sync tab instead.
    static func outcome(_ message: String) -> String {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return finishedNote }
        if text.hasPrefix("Choose your Pendant") || text.hasPrefix("Identify the original recorder") {
            return choosePendantNote
        }
        return text
    }
}
