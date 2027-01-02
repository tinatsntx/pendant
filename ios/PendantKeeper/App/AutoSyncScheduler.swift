import Foundation
import Observation
import PendantCore

/// Only the iOS adapter knows about system task requests, preferences and local notifications.
@MainActor
protocol KeeperAutomationServices: AnyObject {
    var isInBackground: Bool { get }
    func load() -> AutoSyncScheduler.State
    func save(_ state: AutoSyncScheduler.State)
    func requestNotifications()
    func notify(_ alert: AutoSyncScheduler.Alert)
    func setRefreshEnabled(_ enabled: Bool)
    func scheduleProcessing()
    func dailySummary(minutes: Int?, day: Date)
    func setReopenReminder(after delay: TimeInterval?)
}

@MainActor
@Observable
final class AutoSyncScheduler {
    static let reopenReminderHours = 6
    static let appSwitchSpacing: TimeInterval = 120
    /// A second opportunity for an overdue sync during an idle period.
    /// This is a lower bound on eligibility, never a promised wake time.
    static let catchUpSpacing: TimeInterval = 30 * 60
    enum Trigger: CaseIterable { case launch, foreground, reconnect, refresh, interval, unlock, appSwitch }
    enum Decision: Equatable { case start, wait, busy, recovery, diskFull }
    enum Alert: String, Codable { case storage75, storage90, recovery, diskFull, failures }

    struct State: Codable {
        var enabled = false
        var qualified = false
        var requestedPermission = false
        var dailyEnabled = false
        var reopenReminderEnabled: Bool?
        var lastAutomatic: Date?
        var backgroundDownload: BackgroundDownload?
        var automaticAudioDownload: BackgroundDownload?
        var lastCatchUpWake: Date?
        var backgroundEvents: [BackgroundEvent]?
        var lastCheck: Date?
        var lastVerified: Date?
        var verifiedRecorder: UUID?
        var verifiedSnapshot: TrialStorageSnapshot?
        /// An unsuccessful comparison after a real completed batch. This can only
        /// suppress a duplicate download. It never supplies evidence for freeing.
        var interruptedMismatch: UUID?
        /// Report a refused first page separately from interrupted writes.
        /// This can delay an unchanged full download, never authorize a write.
        var oldestPageStop: OldestPageStop?
        /// For display and restoring ordinary clock maintenance only.
        /// Never evidence for clearing pages or skipping downloads.
        var lastAutoFree: AutoFreeConfirmation?
        /// Display only. A later chunk can time out or the app can close
        /// before a full run completes. Never used to plan or resume a write.
        var lastAutoFreeProgress: AutoFreeProgress?
        var pendingClock: ClockHint?
        var storageFraction: Double?
        /// Scope the visible full-recorder warning to the Pendant that supplied this reading.
        var storageRecorder: UUID?
        /// When `storageFraction` was last read from a correlated status reply. Nil for a value migrated from an
        /// older build's sync history.
        var storageObserved: Date?
        var failures = 0
        var retryAt: Date?
        /// The last automatic attempt that could not reach the recorder, cleared once it is reached.
        var lastUnreachable: Date?
        var alerts: Set<Alert> = []
        var audioDay: Date?
        var audioSeconds: Double = 0
    }

    struct AutoFreeConfirmation: Codable, Equatable {
        let sync: UUID
        let recorder: UUID
        let confirmedAt: Date
        let freed: Int
        let remaining: Int
        let verifiedFiles: Int
    }

    struct AutoFreeProgress: Codable, Equatable {
        let recorder: UUID
        let sync: UUID
        let confirmedAt: Date
        let freed: Int
        let remaining: Int
    }

    struct OldestPageStop: Codable, Equatable {
        let recorder: UUID
        let sync: UUID
        let page: UInt32
        let checked: Date
        let reason: String
        /// A newer build may recognize a previously unsupported record.
        var formatBuild: String?

        static var currentBuild: String {
            let info = KeeperBuildInfo.current
            return "\(info.versionLabel) \(info.buildLabel) \(info.commitLabel)"
        }

        var issue: OldestPageIssue? { OldestPageIssue(rawValue: reason) }

        func matches(_ outcome: SyncOutcome) -> Bool {
            outcome.id == sync && outcome.peripheral == recorder && outcome.window?.oldest == page &&
                outcome.hasVerifiedCoverage && outcome.received == outcome.window?.count
        }
    }

    func noteOldestPageStop(_ stop: OldestPageStop) {
        state.oldestPageStop = stop
    }

    func noteAutoFree(_ confirmation: AutoFreeConfirmation) {
        var next = state
        next.oldestPageStop = nil
        next.lastAutoFree = confirmation
        next.lastAutoFreeProgress = nil
        state = next
    }

    /// For the optional clock exchange only. A noisy exchange protects the
    /// next verification. Postponing it once leaves the next clock update due.
    struct ClockHint: Codable, Equatable {
        let recorder: UUID
        let updateNext: Bool
    }

    func noteClockHint(_ hint: ClockHint?) {
        if state.pendingClock != hint { state.pendingClock = hint }
    }

    struct BackgroundDownload: Codable {
        let recorder: UUID
        let finished: Date
    }

    struct BackgroundEvent: Codable {
        let date: Date
        let detail: String
    }

    /// Keep this deadline stable across cold launches. A delivery also spaces
    /// the next request if no check was possible (e.g. a closed, locked archive).
    func nextCatchUp(at now: Date) -> Date {
        let anchor = [state.lastCheck, state.lastCatchUpWake].compactMap { $0 }.max()
        let due = anchor.map { min($0, now).addingTimeInterval(Self.catchUpSpacing) } ?? now
        return max(due, state.retryAt ?? now, now)
    }

    func noteBackground(_ detail: String, at date: Date) {
        var events = state.backgroundEvents ?? []
        // Repeated scheduling failures must not crowd out actual deliveries.
        if detail.contains("submission failed") { events.removeAll { $0.detail == detail } }
        events.append(BackgroundEvent(date: date, detail: detail))
        state.backgroundEvents = Array(events.suffix(24))
    }

    func catchUpDelivered(at date: Date) {
        state.lastCatchUpWake = date
    }

    @ObservationIgnored private var storedState: State
    /// The screens observe settings and status. The daily duration is only
    /// consumed by the notification service and arrives on every audio page.
    /// Persist both in the same record without redrawing the settings per page.
    private(set) var state: State {
        get {
            access(keyPath: \.state)
            return storedState
        }
        set {
            withMutation(keyPath: \.state) { storedState = newValue }
            services.save(storedState)
        }
    }
    let services: any KeeperAutomationServices
    let interval: TimeInterval
    private var reminderForeground = false

    init(services: any KeeperAutomationServices, interval: TimeInterval = 20 * 60) {
        self.services = services
        self.interval = interval
        self.storedState = services.load()
    }

    func migrate(_ history: [SyncOutcome]) {
        // Before automation existed, every completed transfer was owner initiated. `isClean` re-reads each saved
        // outcome under the current rules, so a complete outcome for a contradictory status does not qualify.
        guard !state.qualified, let last = history.last(where: \.isClean) else { return }
        var next = state
        next.qualified = true
        next.enabled = true
        next.lastCheck = last.finished
        if let window = last.window, next.storageObserved == nil {
            next.storageFraction = Self.used(free: window.freePages, total: window.totalPages)
            next.storageRecorder = last.peripheral
        }
        state = next
    }

    func setEnabled(_ value: Bool) {
        guard state.qualified else { return }
        if !value { state.automaticAudioDownload = nil }
        state.enabled = value
        services.setRefreshEnabled(value)
    }

    func setReopenReminderEnabled(_ enabled: Bool) {
        guard (state.reopenReminderEnabled == true) != enabled else { return }
        state.reopenReminderEnabled = enabled
        if enabled {
            services.requestNotifications()
            updateReopenReminder()
        } else {
            services.setReopenReminder(after: nil)
        }
    }

    func setReminderForeground(_ foreground: Bool) {
        guard foreground != reminderForeground else { return }
        reminderForeground = foreground
        updateReopenReminder()
    }

    /// One opportunity as the owner leaves the app. Don't replay a fresh sync
    /// on a quick switch or make a failed connection retry sooner.
    func endForegroundVisit(at now: Date) -> Bool {
        guard reminderForeground else { return false }
        setReminderForeground(false)
        guard state.enabled, state.qualified else { return false }
        // Retry a previously rejected request. The iOS adapter leaves an
        // already scheduled refresh in place, preserving its earliest date.
        services.setRefreshEnabled(true)
        if let last = state.lastCheck, now.timeIntervalSince(last) < Self.appSwitchSpacing { return false }
        if state.lastUnreachable != nil, let due = nextExpected, due > now { return false }
        return true
    }

    func lastBackgroundSync(for recorder: UUID?) -> Date? {
        guard let download = state.backgroundDownload, download.recorder == recorder else { return nil }
        return download.finished
    }

    /// Called at the download commit, before optional storage work and disconnect.
    /// Either can outlast a scene change. Status-only checks never reach this point.
    func downloadCommitted(_ outcome: SyncOutcome) {
        if state.oldestPageStop != nil { state.oldestPageStop = nil }
        guard services.isInBackground, let recorder = outcome.peripheral, outcome.received > 0,
              outcome.hasVerifiedCoverage, outcome.isClean || outcome.confirmedRecordingGrowth == true else { return }
        state.backgroundDownload = BackgroundDownload(recorder: recorder, finished: outcome.finished)
    }

    private func updateReopenReminder() {
        guard state.reopenReminderEnabled == true else { return }
        let delay = reminderForeground ? nil : TimeInterval(Self.reopenReminderHours * 3600)
        services.setReopenReminder(after: delay)
    }

    func setDailyEnabled(_ value: Bool, now: Date) {
        state.dailyEnabled = value
        updateSummary(now)
    }

    /// Opening the app or receiving a second wake just after an automatic download
    /// used to start another replay before the first WAV could be prepared.
    /// Leave the normal interval timer and explicit sync/reconnect paths intact.
    func leaveTimeForSpeech(_ wakes: Set<Trigger>, recorder: UUID?, now: Date) -> Bool {
        guard !wakes.isEmpty, wakes.isSubset(of: [.launch, .foreground, .unlock, .refresh]),
              let saved = state.automaticAudioDownload, saved.recorder == recorder,
              lastSuccessfulCheck == saved.finished else { return false }
        return (0..<min(interval, Self.appSwitchSpacing)).contains(now.timeIntervalSince(saved.finished))
    }

    func decision(_ trigger: Trigger, now: Date, busy: Bool, ready: Bool,
                  recovery: Bool, diskFull: Bool) -> Decision {
        guard state.enabled else { return .wait }
        if busy { return .busy }
        if recovery { return .recovery }
        if diskFull { return .diskFull }
        guard ready else { return .wait }
        if let retry = state.retryAt, retry > now { return .wait }
        if trigger == .interval, let nextExpected, nextExpected > now { return .wait }
        return .start
    }

    /// Today reports successful contact even on a verified no-change check
    /// or a complete sync while recording continued. Display only. Deciding whether
    /// to skip a transfer still requires a verified snapshot.
    var lastSuccessfulCheck: Date? {
        guard state.lastUnreachable == nil, state.failures == 0 else { return nil }
        return state.lastCheck ?? state.lastVerified
    }

    var nextExpected: Date? {
        guard state.enabled else { return nil }
        if let retry = state.retryAt { return retry }
        let used = state.storageFraction ?? 0
        let delay = used >= 0.90 ? min(interval, 300) : used >= 0.75 ? min(interval, 600) : interval
        return state.lastCheck?.addingTimeInterval(delay)
    }

    private static func used(free: UInt64, total: UInt64) -> Double? {
        guard total > 0, free <= total else { return nil }
        return Double(total - free) / Double(total)
    }

    /// Every status reply correlated with Keeper's request reports storage, including one whose downloads-off
    /// check refused it. Presentation and cadence only: no gate reads this.
    func observe(_ snapshot: TrialStorageSnapshot, at date: Date, recorder: UUID? = nil) {
        observeStorage(freePages: snapshot.freePages, totalPages: snapshot.totalPages, at: date, recorder: recorder)
    }

    func observeStorage(freePages: UInt64, totalPages: UInt64, at date: Date, recorder: UUID? = nil,
                        autoFreeProgress: AutoFreeProgress? = nil) {
        guard let used = Self.used(free: freePages, total: totalPages) else { return }
        var next = state
        next.storageFraction = used
        next.storageRecorder = recorder
        next.storageObserved = date
        if let autoFreeProgress {
            next.oldestPageStop = nil
            next.lastAutoFreeProgress = autoFreeProgress
        }
        state = next
        checkStorageAlerts()
    }

    /// A remembered reading from another recorder, or a legacy value without
    /// a device ID, must not be shown under the currently selected Pendant.
    func storageUsedLabel(for recorder: UUID) -> String {
        guard state.storageRecorder == recorder else { return "Awaiting status" }
        return Self.storageUsedLabel(fraction: state.storageFraction, observed: state.storageObserved)
    }

    /// The Sync tab's "Pendant storage used" value, always naming when it was read.
    static func storageUsedLabel(fraction: Double?, observed: Date?) -> String {
        guard let fraction else { return "Awaiting status" }
        let percent = storagePercent(fraction)
        guard let observed else { return percent + " as of the last completed sync" }
        return percent + " as of " + observed.formatted(date: .abbreviated, time: .shortened)
    }

    /// A confirmed probe or the protected tail can both be below 0.1%.
    nonisolated static func storagePercent(_ fraction: Double) -> String {
        let value = min(1, max(0, fraction))
        if value > 0 && value < 0.005 { return "<1%" }
        if value < 1 && value >= 0.995 { return ">99%" }
        return "\(Int((value * 100).rounded()))%"
    }

    private func checkStorageAlerts() {
        guard state.requestedPermission, let used = state.storageFraction else { return }
        // Crossing straight into critical should produce one warning.
        if used >= 0.90 {
            if !state.alerts.contains(.storage75) { state.alerts.insert(.storage75) }
            alert(.storage90, active: true)
        } else {
            alert(.storage90, active: false)
            alert(.storage75, active: used >= 0.75)
        }
    }

    func alert(_ alert: Alert, active: Bool) {
        guard state.requestedPermission, active != state.alerts.contains(alert) else { return }
        if active {
            state.alerts.insert(alert)
            services.notify(alert)
        } else {
            state.alerts.remove(alert)
        }
    }

    func noteInterruptedMismatch(after sync: UUID) {
        state.interruptedMismatch = sync
    }

    enum FullReplayPause: Equatable {
        case waitingForUnlock
        case unchangedFormat
        case until(Date)
    }

    /// A full recorder can advance its current session without sealing another
    /// page. Space automatic downloads from the actual completed batch, never
    /// from a status poll. This comparison is deliberately unavailable to the
    /// storage writer, which requires an exact live session match.
    func fullReplayPause(_ live: SyncWindow, recorder: UUID, history: [SyncOutcome], now: Date,
                         waitingForUnlock: UUID? = nil) -> FullReplayPause? {
        func covered(_ current: SyncWindow, by prior: SyncOutcome) -> Bool {
            guard prior.peripheral == recorder, prior.isClean,
                  prior.needsCoverageReconciliation != true, prior.missingRanges?.isEmpty == true,
                  let start = prior.window, let stop = prior.fullWindowStopSession else { return false }
            return start.freePages == 0 && start.count > 64 && prior.received == start.count &&
                current.agreesWithOccupiedSlots && current.freePages == 0 && current.totalPages == start.totalPages &&
                current.oldest == start.oldest && current.newest == start.newest &&
                start.session <= stop && stop <= current.session
        }
        guard let last = history.last, covered(live, by: last),
              now >= last.finished else { return nil }
        // A clean download does not prove that the storage check ran. A crash,
        // lost link, changed session or missing unlock hint must be retryable.
        // A new session on the same full range neither fixes an immutable
        // conflict nor unlocks the phone. Protect the batch still waiting for
        // unlock from being overwritten by another transfer. Only the live
        // writer can validate the exact session before clearing any space.
        if waitingForUnlock == last.id { return .waitingForUnlock }
        let block = state.oldestPageStop.flatMap { stop in
            stop.matches(last) && stop.checked >= last.finished && stop.checked <= now ? stop : nil
        }
        // Don't spend another two hours each day to rediscover a verified
        // format refusal. Always ask for live status. Changed storage, a new
        // build, a manual sync or a missing report must still be retryable.
        if let block, block.formatBuild == OldestPageStop.currentBuild,
           let issue = last.oldestPageReport?.persistentIssue, block.issue == issue {
            return .unchangedFormat
        }
        guard state.failures == 0 else { return nil }
        var hours = 1
        if state.interruptedMismatch == last.id {
            hours = 24
        } else if block?.issue?.repeatedDownloadCannotResolve == true {
            hours = 24
        } else {
            var newer = last
            for older in history.dropLast().reversed().prefix(2) {
                guard let start = newer.window, covered(start, by: older),
                      older.id != state.interruptedMismatch,
                      (0..<86_400).contains(newer.started.timeIntervalSince(older.finished)) else { break }
                hours *= 2
                newer = older
            }
        }
        let retry = last.finished.addingTimeInterval(TimeInterval(hours * 3600))
        return now < retry ? .until(retry) : nil
    }

    /// When a completed batch could not resolve the same interrupted files, repeating
    /// it every five minutes prevents speech from catching up on a full Pendant. A
    /// changed status, a repaired file or a new journal outcome ends the hold. Check
    /// status on every wake, and never extend the deadline with a status-only check.
    func deferUnchangedReplay(_ window: SyncWindow, recorder: UUID, prior: SyncOutcome?,
                              review: InterruptedCopyReview?, now: Date) -> Bool {
        guard let prior, prior.id == state.interruptedMismatch, prior.peripheral == recorder,
              prior.isClean, prior.window == window, window.agreesWithOccupiedSlots, window.count > 64,
              prior.received == window.count, prior.needsCoverageReconciliation != true,
              state.failures == 0, (0..<(24 * 3600)).contains(now.timeIntervalSince(prior.finished)),
              let review, review.recorder == recorder, review.unresolvedAfterComparison else { return false }
        return true
    }

    /// Even on an early wake, check the new correlated status before skipping a batch.
    func recentlyVerified(_ snapshot: TrialStorageSnapshot, recorder: UUID, now: Date) -> Bool {
        guard let verified = state.lastVerified, now >= verified, now.timeIntervalSince(verified) < 600,
              state.verifiedRecorder == recorder, let old = state.verifiedSnapshot else { return false }
        // A snapshot saved by an earlier build is re-read under the current rules. A status whose occupied-slot
        // count contradicts its bounds was never verified, so it is never "unchanged"; the attempt goes on to
        // report the contradiction and back off.
        guard old.agreesWithOccupiedSlots, snapshot.agreesWithOccupiedSlots else { return false }
        // The occupied-slot count is part of the range: the same bounds with one more occupied slot mean the
        // open newest page was sealed and still needs copying. Every saved snapshot carries free and total
        // pages (TrialStorageSnapshot has encoded them since automatic sync began), so nothing decodes without
        // a count; any difference in either one is a change.
        return old.oldest == snapshot.oldest && old.newest == snapshot.newest && old.session == snapshot.session
            && old.freePages == snapshot.freePages && old.totalPages == snapshot.totalPages
    }

    func succeeded(automatic: Bool, snapshot: TrialStorageSnapshot, recorder: UUID, now: Date, skipped: Bool,
                   recordingGrew: Bool = false, addedAudio: Bool = false) {
        var next = state
        next.lastCheck = now
        next.automaticAudioDownload = automatic && !skipped && addedAudio
            ? BackgroundDownload(recorder: recorder, finished: now) : nil
        if automatic && !skipped { next.lastAutomatic = now }
        if !skipped && !recordingGrew {
            next.lastVerified = now
            next.verifiedSnapshot = snapshot
            next.verifiedRecorder = recorder
        }
        next.failures = 0
        next.retryAt = nil
        next.lastUnreachable = nil
        next.alerts.remove(.failures)
        if !automatic && !next.qualified {
            next.qualified = true
            next.enabled = true
        }
        let ask = !automatic && !next.requestedPermission
        if ask { next.requestedPermission = true }
        state = next
        if ask { services.requestNotifications() }
        if !reminderForeground { updateReopenReminder() }
        checkStorageAlerts()
    }

    func failed(now: Date) {
        var next = state
        next.failures = min(32, next.failures + 1)
        let delay = min(7200, 300 * pow(2, Double(next.failures - 1)))
        next.retryAt = now.addingTimeInterval(delay)
        next.lastUnreachable = nil
        state = next
        alert(.failures, active: next.failures > 3)
    }

    /// Out of range is not a failure: no backoff and no alert. The check counts for spacing, so
    /// the in-process timer waits a full interval, and an expired retry cannot re-arm at once.
    func unreachable(now: Date) {
        var next = state
        next.lastCheck = now
        if let retry = next.retryAt, retry <= now { next.retryAt = nil }
        // While this is set, the standing connect completing is the recorder's return.
        next.lastUnreachable = now
        state = next
    }

    func addedAudio(seconds: Double, now: Date, firstInBatch: Bool = true) {
        guard seconds > 0 else { return }
        let day = Calendar.current.startOfDay(for: now)
        let priorMinutes = day == storedState.audioDay ? Int(storedState.audioSeconds / 60) : nil
        storedState.audioSeconds = (day == storedState.audioDay ? storedState.audioSeconds : 0) + seconds
        storedState.audioDay = day
        services.save(storedState)
        if firstInBatch { services.scheduleProcessing() }
        if storedState.dailyEnabled && priorMinutes != Int(storedState.audioSeconds / 60) { updateSummary(now) }
    }

    private func updateSummary(_ now: Date) {
        let day = Calendar.current.startOfDay(for: now)
        let minutes = state.dailyEnabled && day == state.audioDay ? Int(state.audioSeconds / 60) : nil
        services.dailySummary(minutes: minutes, day: day)
    }
}
