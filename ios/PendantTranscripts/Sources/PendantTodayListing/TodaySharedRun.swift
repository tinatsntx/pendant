/// One piece of work run for any number of callers at once: a caller that arrives while it runs waits for that
/// run instead of starting another. Today's day pages share Keeper's privacy-index refresh through it, so the
/// pager's neighbouring pages never start scans of their own side by side (review round 1 of PR #56).
///
/// The run belongs to its callers (review round 2, S1): when every caller waiting for it has been cancelled (Today
/// left the foreground), the run is cancelled too, so the archive scan stops, and it is let go, so the next call
/// starts a fresh run instead of joining the abandoned one. A run is never cancelled while one caller still waits.
public actor TodaySharedRun {
    private let work: @Sendable () async -> Void
    private var running: Task<Void, Never>?
    /// Counts the runs started, so a caller's late news about an older run is ignored.
    private var generation = 0
    /// Callers that joined the current run, and those of them since cancelled.
    private var waiting = 0
    private var gaveUp = 0

    public init(_ work: @escaping @Sendable () async -> Void) { self.work = work }

    /// Runs the work, or waits for the run under way. A cancelled caller still waits until the run ends; when it
    /// was the last caller, the run is cancelled, so work that checks for cancellation ends soon.
    public func run() async {
        if running == nil {
            generation += 1
            waiting = 0
            gaveUp = 0
            running = Task { await work() }
        }
        guard let task = running else { return }
        let joined = generation
        waiting += 1
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task { await self.giveUp(joined) }
        }
        // The run ended: let it go, unless a newer run has replaced it.
        if joined == generation { running = nil }
    }

    /// A caller of run `joined` was cancelled: once every caller of the current run has been, cancel the run and
    /// let it go.
    private func giveUp(_ joined: Int) {
        guard joined == generation, let task = running else { return }
        gaveUp += 1
        guard gaveUp >= waiting else { return }
        task.cancel()
        running = nil
    }
}
