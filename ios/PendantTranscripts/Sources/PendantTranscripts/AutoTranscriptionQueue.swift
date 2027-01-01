import Foundation

public struct RecordingRevision: Codable, Equatable, Sendable {
    public let start: Date
    public let duration: TimeInterval
    public let revision: String
    /// Only the archive initializer knows the recording ID and the actual last page of the WAV.
    /// Old records and plain revision strings carry no such evidence.
    let archiveEnd: String?

    public init(start: Date, duration: TimeInterval, revision: String) {
        self.start = start
        self.duration = duration
        self.revision = revision
        archiveEnd = nil
    }

    fileprivate init(id: String, start: Date, duration: TimeInterval, firstPage: UInt32, lastPage: UInt32, pageCount: Int) {
        self.start = start
        self.duration = duration
        revision = "\(firstPage):\(lastPage):\(pageCount)"
        archiveEnd = "\(id):\(lastPage)"
    }

    /// Adding evidence for export must not cause the queue to replace existing words or reset retries.
    var recognitionInput: Self {
        Self(start: start, duration: duration, revision: revision)
    }
}

public struct TranscriptionRecording: Sendable {
    public let id: String
    public let source: RecordingRevision
    let inICloudDrive: Bool
    let wallClockAt: (@Sendable (TimeInterval) -> Date)?

    public init(id: String, start: Date, duration: TimeInterval, revision: String, inICloudDrive: Bool = false,
                wallClockAt: (@Sendable (TimeInterval) -> Date)? = nil) {
        self.id = id
        self.inICloudDrive = inICloudDrive
        self.source = RecordingRevision(start: start, duration: duration, revision: revision)
        self.wallClockAt = wallClockAt
    }

    /// Supply the bounds of the same immutable recording that will be exported for recognition.
    public init(id: String, start: Date, duration: TimeInterval, firstPage: UInt32, lastPage: UInt32,
                pageCount: Int, inICloudDrive: Bool = false, wallClockAt: (@Sendable (TimeInterval) -> Date)? = nil) {
        self.id = id
        source = RecordingRevision(id: id, start: start, duration: duration, firstPage: firstPage,
                                   lastPage: lastPage, pageCount: pageCount)
        self.inICloudDrive = inICloudDrive
        self.wallClockAt = wallClockAt
    }
}

/// A display-only subset of the listed clips, such as the last download.
/// Membership never changes recognition, priority, retries or storage policy.
public struct TranscriptionGroup: Sendable {
    let id: UUID
    let recordingIDs: Set<String>

    public init(id: UUID, recordingIDs: Set<String>) {
        self.id = id
        self.recordingIDs = recordingIDs
    }
}

/// Count matching source revisions during the normal queue pass. No transcript
/// text, recording identifiers or file paths are needed in this summary.
public struct TranscriptionCounts: Codable, Equatable, Sendable {
    public internal(set) var saved = 0
    public internal(set) var queued = 0
    public internal(set) var inCloud = 0
    public internal(set) var tooShort = 0
    public internal(set) var retryLimit = 0
    public var total: Int { saved + queued + inCloud + tooShort + retryLimit }
}

public struct TranscriptionCoverage: Codable, Equatable, Sendable {
    public internal(set) var library = TranscriptionCounts()
    public let groupID: UUID?
    public internal(set) var group = TranscriptionCounts()

    fileprivate mutating func count(_ field: WritableKeyPath<TranscriptionCounts, Int>,
                                    inGroup: Bool, by delta: Int = 1) {
        library[keyPath: field] += delta
        if inGroup { group[keyPath: field] += delta }
    }
}

public struct AutoTranscriptionStatus: Codable, Equatable, Sendable {
    struct Cursor: Codable, Equatable, Sendable {
        let start: Date
        let id: String
    }
    struct Attempts: Codable, Equatable, Sendable {
        let revision: RecordingRevision
        let count: Int
    }
    // Optional so existing status files decode without a migration.
    var cursor: Cursor?
    var attempts: [String: Attempts]?
    // Separate from the charging cursor and its retry budget. Only an interrupted
    // recent export or recognition leaves this marker behind.
    var recentInFlight: String?
    var recentInterruptions: [String: Attempts]?
    // A short charging window must not starve interrupted daily notes on
    // successive wakes, even if new clips keep arriving.
    var repairBeforePriority: Bool?

    func shortPassCount(for recording: TranscriptionRecording) -> Int {
        guard let prior = recentInterruptions?[recording.id],
              prior.revision == recording.source.recognitionInput else { return 0 }
        return prior.count
    }
    public internal(set) var queuedCount = 0
    /// Nil until a queue pass made by a build which counts saved revisions.
    public internal(set) var coverage: TranscriptionCoverage?
    public internal(set) var recentQueuedCount: Int?
    public internal(set) var lastTranscribedAt: Date?
    /// May be days older than the time an automatic backlog save finished.
    public internal(set) var lastTranscribedRecordingStart: Date?
    public internal(set) var lastRun: Date?
    public internal(set) var engineUnavailableReason: String?
    public internal(set) var lastFailure: String?
}

public enum TranscriptionWorkError: Error { case deadlineReached, alreadyRunning }

/// Why no installed engine can transcribe a recording right now.
public struct RecordingEngineIssue: Sendable, Equatable {
    public let reason: String
    /// True when an installed engine reports itself unavailable for now, so a later charging run may
    /// succeed without the owner doing anything. False when the owner must act (install a model, add a
    /// dictation language, or allow speech recognition).
    public let retryLater: Bool

    public init(reason: String, retryLater: Bool) {
        self.reason = reason
        self.retryLater = retryLater
    }
}

/// Cancel active export, recognition or summary work when the budget expires. The task
/// group joins its children, including any synchronous atomic commit already in progress.
public func withTranscriptionDeadline<T: Sendable>(
    _ deadline: Date, operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try Task.checkCancellation()
    let remaining = deadline.timeIntervalSinceNow
    guard remaining > 0 else { throw TranscriptionWorkError.deadlineReached }
    return try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask(operation: operation)
        group.addTask {
            try await Task.sleep(for: .seconds(remaining))
            throw TranscriptionWorkError.deadlineReached
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}

public actor AutoTranscriptionQueue {
    public static let recentWindow: TimeInterval = 48 * 3600
    public static let minimumDurationKey = "keeper.transcription.minimumDurationSeconds"
    private static let attemptLimit = 3
    /// While the only servable work waits on an installed recognizer that is temporarily unavailable,
    /// the next charging run starts no sooner than this, so an unattended queue retries without a
    /// wake loop (#36).
    public static let temporaryRetryDelay: TimeInterval = 30 * 60
    private let store: TranscriptStore
    private let transcriber: any Transcriber
    private let minimumDuration: @Sendable () -> TimeInterval
    private let engineIssues: @Sendable ([String]) async throws -> [String: RecordingEngineIssue]
    private var running = false
    /// Pending recordings an installed engine can serve, now or after a temporary outage, from this
    /// process's latest refresh or run. Until known, `needsCharging` counts the whole queue. A queue
    /// held only by recordings whose engine needs the owner (such as an uninstalled language) asks
    /// for no charging wake; the host refreshes again when a sync commits, the archive unlocks, or
    /// the owner changes the language or installs a model.
    private(set) var servableCount: Int?
    /// Set when every servable recording waits on a temporarily unavailable recognizer: the earliest
    /// time the next charging run should start.
    private var temporaryRetryAt: Date?
    /// Short grants yield a repeatedly interrupted revision. An unlocked active
    /// app can try it once after the ready queue drains, then only on charge.
    /// The charging cursor and its independent attempt limit are unchanged.
    public private(set) var hasReadySpeech = false
    public private(set) var hasDeferredSpeech = false
    private static let shortPassLimit = 2
    /// Count real progress even if a concurrent sync adds more recordings than we finish.
    public private(set) var completedClips = 0
    /// Clips whose export, recognition or save threw. A clip waiting for an engine is not one of these.
    public private(set) var failedClips = 0
    /// Bumped by every refresh and run. A refresh writes its counts only if no newer refresh or run
    /// started while it waited on engine checks, and never while a run owns the counts.
    private var countEpoch = 0
    /// The newest recordings a refresh was asked about while a run owned the counts. The run's engine
    /// snapshot predates that request (an engine may have been installed since), so the run refreshes
    /// again with them when it ends.
    private var refreshAfterRun: (recordings: [TranscriptionRecording], group: TranscriptionGroup?)?

    public init(store: TranscriptStore, transcriber: any Transcriber,
                minimumDuration: @escaping @Sendable () -> TimeInterval = { 0 },
                unavailableReason: @escaping @Sendable () async throws -> String?) {
        self.init(store: store, transcriber: transcriber, minimumDuration: minimumDuration, blockedRecordings: { ids in
            guard let reason = try await unavailableReason() else { return [:] }
            return Dictionary(ids.map { ($0, reason) }, uniquingKeysWith: { first, _ in first })
        })
    }

    /// Every blocked recording needs the owner to act, as with `engineIssues` whose `retryLater` is false.
    public init(store: TranscriptStore, transcriber: any Transcriber,
                minimumDuration: @escaping @Sendable () -> TimeInterval = { 0 },
                blockedRecordings: @escaping @Sendable ([String]) async throws -> [String: String]) {
        self.init(store: store, transcriber: transcriber, minimumDuration: minimumDuration, engineIssues: { ids in
            try await blockedRecordings(ids).mapValues { RecordingEngineIssue(reason: $0, retryLater: false) }
        })
    }

    /// `engineIssues` receives the pending IDs before any export and returns an issue for each one no
    /// installed engine can transcribe now (for example, its own language's model is missing). Such a
    /// recording is skipped without exporting or using an attempt and stays queued; the run ends early
    /// with `engineUnavailableReason` only when every pending recording has an issue. A recording whose
    /// issue is `retryLater` still asks for charging wakes, spaced by `temporaryRetryDelay` while it
    /// is all the servable work; one that needs the owner asks for none.
    public init(store: TranscriptStore, transcriber: any Transcriber,
                minimumDuration: @escaping @Sendable () -> TimeInterval = { 0 },
                engineIssues: @escaping @Sendable ([String]) async throws -> [String: RecordingEngineIssue]) {
        self.store = store
        self.transcriber = transcriber
        self.minimumDuration = minimumDuration
        self.engineIssues = engineIssues
    }

    /// Each entry describes one distinct recording in the same immutable index snapshot.
    public func pending(in recordings: [TranscriptionRecording]) async throws -> [TranscriptionRecording] {
        try await inventory(recordings, group: nil).work
    }

    private func inventory(_ recordings: [TranscriptionRecording], group: TranscriptionGroup?) async throws
        -> (work: [TranscriptionRecording], coverage: TranscriptionCoverage) {
        let saved = try await store.indexedRevisions()
        let status = try await store.autoTranscriptionStatus()
        let floor = max(0, minimumDuration())
        var coverage = TranscriptionCoverage(groupID: group?.id)
        let eligible = recordings.filter { recording in
            let member = group?.recordingIDs.contains(recording.id) == true
            if saved[recording.id]?.recognitionInput == recording.source.recognitionInput {
                coverage.count(\.saved, inGroup: member)
                return false
            }
            if recording.inICloudDrive {
                coverage.count(\.inCloud, inGroup: member)
                return false
            }
            guard recording.source.duration >= floor else {
                coverage.count(\.tooShort, inGroup: member)
                return false
            }
            let prior = status.attempts?[recording.id]
            let ready = prior?.revision != recording.source.recognitionInput || (prior?.count ?? 0) < Self.attemptLimit
            coverage.count(ready ? \.queued : \.retryLimit, inGroup: member)
            return ready
        }.sorted { ($0.source.start, $0.id) < ($1.source.start, $1.id) }
        guard let cursor = status.cursor,
              let split = eligible.firstIndex(where: { ($0.source.start, $0.id) > (cursor.start, cursor.id) })
        else { return (eligible, coverage) }
        return (Array(eligible[split...] + eligible[..<split]), coverage)
    }

    /// Refresh the displayed backlog after a sync, without starting recognition.
    @discardableResult
    public func refresh(_ recordings: [TranscriptionRecording], group: TranscriptionGroup? = nil) async throws -> Int {
        countEpoch += 1
        let epoch = countEpoch
        if running { refreshAfterRun = (recordings, group) }
        let (work, coverage) = try await inventory(recordings, group: group)
        let servable = try await servable(work)
        try Task.checkCancellation()
        // A newer refresh or run has fresher counts; this one's snapshot is stale.
        guard epoch == countEpoch, !running else { return work.count }
        publish(servable: servable.servable, ready: servable.ready, deferred: servable.deferred)
        let cutoff = Date().addingTimeInterval(-Self.recentWindow)
        let recent = work.filter { $0.source.start.addingTimeInterval($0.source.duration) >= cutoff }
        try await store.updateQueuedCount(work.count, recent: recent.count, coverage: coverage)
        return work.count
    }

    public func needsCharging() async throws -> Bool {
        try await nextChargingRun() != nil
    }

    /// When the next charging run should start: nil for no wake, `.distantPast` for as soon as the system
    /// allows, or a later time while the only work waits on a temporarily unavailable recognizer.
    public func nextChargingRun() async throws -> Date? {
        // After a write really failed because the disk was full, a charging run can't make progress, so
        // it asks for no wake until free space grows (#36). A rebuild that merely doesn't fit doesn't
        // count: saves on the index in place may still fit, so queued work still asks for a wake.
        if await store.isWaitingForSpace() { return nil }
        // Queued work asks for a wake only while an installed engine can serve some of it.
        var start: Date?
        if try await store.autoTranscriptionStatus().queuedCount > 0, servableCount.map({ $0 > 0 }) ?? true {
            guard let later = temporaryRetryAt, later > Date() else { return .distantPast }
            start = later
        }
        // Daily notes need no recognizer, so they never wait.
        return try await store.daysNeedingSummary().isEmpty ? start : .distantPast
    }

    /// True while the queue can't go on until free space grows (`TranscriptStore.isWaitingForSpace`).
    public func isWaitingForSpace() async -> Bool { await store.isWaitingForSpace() }

    /// Recordings an engine can serve now or after a temporary outage, and those it can serve now.
    private func servable(_ work: [TranscriptionRecording]) async throws -> (servable: Int, ready: Int, deferred: Int) {
        guard !work.isEmpty else { return (0, 0, 0) }
        let issues = try await engineIssues(work.map(\.id))
        let status = try await store.autoTranscriptionStatus()
        let ready = work.filter { issues[$0.id] == nil }
        let deferred = ready.filter { status.shortPassCount(for: $0) >= Self.shortPassLimit }.count
        return (ready.count + work.filter { issues[$0.id]?.retryLater == true }.count, ready.count, deferred)
    }

    private func publish(servable: Int, ready: Int, deferred: Int = 0) {
        hasReadySpeech = ready > deferred
        hasDeferredSpeech = deferred > 0
        servableCount = servable
        temporaryRetryAt = servable > 0 && ready == 0 ? Date().addingTimeInterval(Self.temporaryRetryDelay) : nil
    }

    /// Recent passes take the newest speech first, then a bounded slice of the older backlog.
    /// Counts, retry limits and the charging cursor still describe the full archive.
    public func run(_ recordings: [TranscriptionRecording], deadline: Date, recentSince: Date? = nil,
                    olderLimit: Int = 0, chargingPrioritySince: Date? = nil,
                    group: TranscriptionGroup? = nil,
                    recoverOneDeferred: Bool = false,
                    beforeChargingBacklog: @escaping @Sendable () async throws -> Void = {},
                    mayStartClip: @escaping @Sendable () async -> Bool = { true },
                    didSaveClip: @escaping @Sendable (Int) async -> Void = { _ in },
                    afterCommit: @escaping @Sendable (Transcript, URL) async -> Void = { _, _ in },
                    exportWAV: @escaping @Sendable (String) async throws -> URL) async throws {
        guard !running else { throw TranscriptionWorkError.alreadyRunning }
        running = true
        // Refreshes that started before this run are older than its engine checks and never publish.
        countEpoch += 1
        refreshAfterRun = nil
        do {
            try await withTranscriptionDeadline(deadline) {
                try await self.process(recordings, group: group, recentSince: recentSince, olderLimit: olderLimit,
                                       chargingPrioritySince: chargingPrioritySince, recoverOneDeferred: recoverOneDeferred,
                                       beforeChargingBacklog: beforeChargingBacklog,
                                       mayStartClip: mayStartClip, didSaveClip: didSaveClip, afterCommit: afterCommit, exportWAV: exportWAV)
            }
        } catch {
            running = false
            if let latest = refreshAfterRun {
                refreshAfterRun = nil
                // Unknown, so wakes count the whole queue, unless the refresh below can still run.
                servableCount = nil
                hasReadySpeech = false
                hasDeferredSpeech = false
                temporaryRetryAt = nil
                _ = try? await refresh(latest.recordings, group: latest.group)
            }
            throw error
        }
        running = false
        if let latest = refreshAfterRun {
            refreshAfterRun = nil
            // The run's count predates that refresh. Unknown, so wakes count the whole queue, unless the
            // refresh below publishes (it may be cancelled or fail first).
            servableCount = nil
            hasReadySpeech = false
            hasDeferredSpeech = false
            temporaryRetryAt = nil
            try await refresh(latest.recordings, group: latest.group)
        }
    }

    private func process(_ recordings: [TranscriptionRecording], group: TranscriptionGroup?, recentSince: Date?, olderLimit: Int,
                         chargingPrioritySince: Date?, recoverOneDeferred: Bool,
                         beforeChargingBacklog: @Sendable () async throws -> Void,
                         mayStartClip: @Sendable () async -> Bool, didSaveClip: @Sendable (Int) async -> Void,
                         afterCommit: @Sendable (Transcript, URL) async -> Void,
                         exportWAV: @Sendable (String) async throws -> URL) async throws {
        let (work, coverage) = try await inventory(recordings, group: group)
        if let recentSince {
            // Respect a full-disk pause even for the small status file. The
            // next scan after space returns will refresh these counts.
            guard !(await store.isWaitingForSpace()) else { return }
            if work.isEmpty {
                publish(servable: 0, ready: 0)
                try await store.updateQueuedCount(0, recent: 0, coverage: coverage)
                return
            }
            if olderLimit <= 0, !work.contains(where: { $0.source.start.addingTimeInterval($0.source.duration) >= recentSince }) {
                // A replay can consist entirely of older clips. Publish the
                // inventory without claiming a speech run or spending a retry.
                let cutoff = Date().addingTimeInterval(-Self.recentWindow)
                let recent = work.filter { $0.source.start.addingTimeInterval($0.source.duration) >= cutoff }.count
                try Task.checkCancellation()
                try await store.updateQueuedCount(work.count, recent: recent, coverage: coverage)
                return
            }
        }
        var status = try await store.autoTranscriptionStatus()
        if status.recentInterruptions?.isEmpty == false {
            let pendingIDs = Set(work.map(\.id))
            status.recentInterruptions = status.recentInterruptions?.filter { pendingIDs.contains($0.key) }
        }
        status.queuedCount = work.count
        status.coverage = coverage
        let cutoff = Date().addingTimeInterval(-Self.recentWindow)
        var recentCount = work.filter { $0.source.start.addingTimeInterval($0.source.duration) >= cutoff }.count
        status.recentQueuedCount = recentCount
        status.lastRun = Date()
        status.engineUnavailableReason = nil
        if !work.isEmpty { status.lastFailure = nil }
        // Conservative until the engine checks finish: every pending recording may be servable now.
        publish(servable: work.count, ready: work.count)
        try await store.saveStatus(status)
        guard !work.isEmpty else { return }
        let issues = try await engineIssues(work.map(\.id))
        // Resolve the languages before spending the older-work allowance. Keep one blocked
        // example if nothing can run, so Today can still explain the missing setup.
        let selected: [TranscriptionRecording]
        var promoted = Set<String>()
        var deferred = 0
        var recovering = false
        if let recentSince {
            var older = max(0, olderLimit)
            let newest = work.filter {
                guard status.shortPassCount(for: $0) >= Self.shortPassLimit else { return true }
                if issues[$0.id] == nil { deferred += 1 }
                return false
            }.sorted { ($0.source.start, $0.id) > ($1.source.start, $1.id) }
            var eligible = newest.filter {
                if $0.source.start.addingTimeInterval($0.source.duration) >= recentSince { return true }
                guard older > 0, issues[$0.id] == nil else { return false }
                older -= 1
                return true
            }
            // A long clip may outlast every short wake. Let the rest of the
            // selected batch (including its older allowance) make progress first.
            if let interrupted = status.recentInFlight,
               let index = eligible.firstIndex(where: { $0.id == interrupted && status.shortPassCount(for: $0) > 0 }) {
                let clip = eligible.remove(at: index)
                eligible.append(clip)
            }
            if recoverOneDeferred {
                // A long foreground window never displaces ordinary speech. Persist
                // the third start before export, so killing the app cannot loop it.
                let candidates = work.filter {
                    status.shortPassCount(for: $0) == Self.shortPassLimit && issues[$0.id] == nil
                }
                if !newest.contains(where: { issues[$0.id] == nil }),
                   let latest = candidates.max(by: { ($0.source.start, $0.id) < ($1.source.start, $1.id) }) {
                    recovering = true
                    // Other eligible clips can get their turn after real progress.
                    deferred -= candidates.count
                    selected = [latest]
                } else {
                    selected = []
                }
            } else {
                selected = eligible.isEmpty && olderLimit > 0 ? Array(newest.prefix(1)) : eligible
            }
        } else if let chargingPrioritySince {
            // Charging used to spend its entire grant in an old backlog. Give
            // new speech one first try without moving the backlog cursor. If
            // interrupted, the saved attempt returns it to normal rotation.
            let fresh = work.filter {
                $0.source.start.addingTimeInterval($0.source.duration) >= chargingPrioritySince &&
                status.attempts?[$0.id]?.revision != $0.source.recognitionInput && issues[$0.id] == nil
            }.sorted { ($0.source.start, $0.id) > ($1.source.start, $1.id) }.prefix(12)
            promoted = Set(fresh.map(\.id))
            selected = Array(fresh) + work.filter { !promoted.contains($0.id) }
        } else {
            selected = work
        }
        // Recordings with an engine issue never change queuedCount, so the servable rest is always the
        // difference. Tracking it at each status save leaves an accurate count if a deadline or
        // cancellation interrupts the run. A temporary issue still counts as servable for wakes.
        let ownerCount = work.filter { issues[$0.id]?.retryLater == false }.count
        let laterCount = work.filter { issues[$0.id]?.retryLater == true }.count
        func track(interruptingLastTry: Bool = false) {
            let servable = max(0, status.queuedCount - ownerCount)
            publish(servable: servable, ready: max(0, servable - laterCount),
                    deferred: deferred + (interruptingLastTry ? 1 : 0))
        }
        track()
        guard !selected.isEmpty else { return }
        if selected.allSatisfy({ issues[$0.id] != nil }) {
            var reasons: [String] = []
            for reason in selected.compactMap({ issues[$0.id]?.reason }) where !reasons.contains(reason) { reasons.append(reason) }
            status.engineUnavailableReason = reasons.joined(separator: " ")
            try await store.saveStatus(status)
            return
        }

        let repairAt = status.repairBeforePriority == true ? 0 : promoted.count
        if repairAt > 0 { status.repairBeforePriority = true }
        for (offset, recording) in selected.enumerated() {
            if recentSince == nil, offset == repairAt {
                try Task.checkCancellation()
                try await beforeChargingBacklog()
                status.repairBeforePriority = nil
            }
            try Task.checkCancellation()
            // A sync can begin during recognition. Yield between clips, before
            // recording an attempt or moving the cursor for the next one.
            guard await mayStartClip() else { return }
            try Task.checkCancellation()
            if let issue = issues[recording.id] {
                // Not exported and not charged: it stays queued until an engine can serve it.
                status.lastFailure = "\(recording.id): \(issue.reason)"
                try await store.saveStatus(status)
                continue
            }
            let savedBefore = completedClips
            var committed: (Transcript, URL)?
            let prior = status.attempts?[recording.id]
            let priorInterruption = status.recentInterruptions?[recording.id]
            let input = recording.source.recognitionInput
            let count = (prior?.revision == input ? prior?.count ?? 0 : 0) + 1
            if recentSince == nil, !promoted.contains(recording.id) {
                status.cursor = .init(start: recording.source.start, id: recording.id)
            }
            if status.attempts == nil { status.attempts = [:] }
            if recentSince == nil { status.attempts?[recording.id] = .init(revision: input, count: count) }
            let lastAttempt = recentSince == nil && count >= Self.attemptLimit
            let member = group?.recordingIDs.contains(recording.id) == true
            func adjustQueue(_ delta: Int) {
                status.queuedCount += delta
                status.coverage?.count(\.queued, inGroup: member, by: delta)
                if recording.source.start.addingTimeInterval(recording.source.duration) >= cutoff {
                    recentCount += delta
                    status.recentQueuedCount = recentCount
                }
            }
            if lastAttempt {
                adjustQueue(-1)
                status.coverage?.count(\.retryLimit, inGroup: member)
            }
            func countSaved() {
                if lastAttempt { status.coverage?.count(\.retryLimit, inGroup: member, by: -1) }
                else { adjustQueue(-1) }
                status.coverage?.count(\.saved, inGroup: member)
            }
            func restoreLastAttempt() {
                guard lastAttempt else { return }
                status.coverage?.count(\.retryLimit, inGroup: member, by: -1)
                adjustQueue(1)
            }
            track()
            // Persist rotation and charge the attempt before any slow call. Expiration
            // or process death can otherwise restart the same recording indefinitely.
            // An interruption (switching tabs, locking, or another sync) is routine in
            // the foreground. Keep those attempts out of the charging retry budget.
            if recentSince == nil {
                try await store.saveStatus(status)
            } else {
                let attempt = status.shortPassCount(for: recording) + 1
                if status.recentInterruptions == nil { status.recentInterruptions = [:] }
                status.recentInterruptions?[recording.id] = .init(revision: input, count: attempt)
                status.recentInFlight = recording.id
                try await store.saveStatus(status, notify: false)
                track(interruptingLastTry: attempt >= Self.shortPassLimit)
            }
            // Only the in-memory copy is cleared here. If the task dies during
            // export or recognition the durable marker survives for the next pass.
            status.recentInterruptions?[recording.id] = nil
            if status.recentInFlight == recording.id { status.recentInFlight = nil }
            do {
                // A saved file that is damaged (not UTF-8, not JSON, or naming another recording) reads as
                // no transcript, so the new transcript replaces it after the store moves it aside. JSON this
                // build can't decode, or a file that can't be read now, throws and is never replaced.
                let previous = try await store.automaticRead(for: recording.id)
                if previous.transcript?.sourceRevision?.recognitionInput == input {
                    status.attempts?[recording.id] = nil
                    countSaved()
                    track()
                    try await store.saveStatus(status)
                    continue
                }
                // Persisting a marker and reading the prior transcript both
                // suspend. A sync may have acquired the archive in between.
                // Yield without spending an interruption on an unstarted clip.
                if recentSince != nil, !(await mayStartClip()) {
                    status.recentInterruptions?[recording.id] = priorInterruption
                    track()
                    try await store.saveStatus(status)
                    return
                }
                try Task.checkCancellation()
                let url = try await exportWAV(recording.id)
                try Task.checkCancellation()
                let result = try await transcriber.transcribe(audioURL: url, recordingID: recording.id,
                                                              recordingStart: recording.source.start) { _ in }
                try Task.checkCancellation()
                switch result {
                case .transcribed(let transcript):
                    guard transcript.recordingID == recording.id, transcript.recordingStart == recording.source.start else {
                        throw CocoaError(.coderInvalidValue)
                    }
                    let saved = try await store.saveAutomatically(transcript, recording: recording, replacing: previous)
                    status.attempts?[recording.id] = nil
                    if saved {
                        committed = (transcript, url)
                        completedClips &+= 1
                        status.lastTranscribedAt = Date()
                        status.lastTranscribedRecordingStart = recording.source.start
                        countSaved()
                    } else { restoreLastAttempt() }
                case .unavailable(let reason):
                    status.engineUnavailableReason = reason
                    status.attempts?[recording.id] = prior
                    restoreLastAttempt()
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                failedClips &+= 1
                status.lastFailure = "\(recording.id): \(error.localizedDescription)"
            }
            if recovering, committed == nil {
                // An engine or file failure must not reset this revision to
                // another pair of short attempts on every foreground wake.
                status.recentInterruptions?[recording.id] = .init(revision: input, count: Self.shortPassLimit + 1)
                deferred += 1
            }
            // With only priority clips there was no older-work boundary.
            // A completed pass will run its normal post-transcription repair.
            if recentSince == nil, offset == selected.count - 1 { status.repairBeforePriority = nil }
            track()
            try await store.saveStatus(status)
            if completedClips != savedBefore { await didSaveClip(status.queuedCount) }
            // Optional, local enrichment follows both durable writes. It cannot
            // charge an attempt or undo, delay or suppress a transcript save.
            if let committed, !Task.isCancelled { await afterCommit(committed.0, committed.1) }
            if status.engineUnavailableReason != nil { return }
        }
    }
}
