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
}
