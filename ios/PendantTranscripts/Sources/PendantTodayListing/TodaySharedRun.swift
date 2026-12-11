/// One piece of work run for any number of callers at once: a caller that arrives while it runs waits for that
/// run instead of starting another. Today's day pages share Keeper's privacy-index refresh through it, so the
/// pager's neighbouring pages never start scans of their own side by side (review round 1 of PR #56).
public actor TodaySharedRun {
    private let work: @Sendable () async -> Void
    private var running: Task<Void, Never>?

    public init(_ work: @escaping @Sendable () async -> Void) { self.work = work }

    /// Runs the work, or waits for the run under way.
    public func run() async {
        if let running {
            await running.value
            return
        }
        let task = Task { await work() }
        running = task
        await task.value
        running = nil
    }
}
