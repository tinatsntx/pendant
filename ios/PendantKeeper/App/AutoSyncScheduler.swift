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
    enum Alert: String, Codable { case storage75, storage90, recovery, diskFull, failures, pairing, pairingLessOften }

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
        var storageFraction: Double?
        /// When `storageFraction` was last read from a correlated status reply. Nil for a value migrated from an
        /// older build's sync history.
        var storageObserved: Date?
        var failures = 0
        var retryAt: Date?
        /// The last automatic attempt that could not reach the recorder, cleared once it is reached.
        var lastUnreachable: Date?
        /// Unresolved pairing problems, by recorder.
        var pairing: KeeperPairingTroubles?
        var alerts: Set<Alert> = []
        var audioDay: Date?
        var audioSeconds: Double = 0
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

    private(set) var state: State {
        didSet { services.save(state) }
    }
    let services: any KeeperAutomationServices
    let interval: TimeInterval
    private var reminderForeground = false

    init(services: any KeeperAutomationServices, interval: TimeInterval = 20 * 60) {
        self.services = services
        self.interval = interval
        self.state = services.load()
    }

    func migrate(_ history: [SyncOutcome]) {
        // Before automation existed, every completed transfer was owner initiated. `isClean` re-reads each saved
        // outcome under the current rules, so a complete outcome for a contradictory status does not qualify.
        guard !state.qualified, let last = history.last(where: \.isClean) else { return }
        var next = state
        next.qualified = true
        next.enabled = true
        next.lastCheck = last.finished
        if let window = last.window {
            next.storageFraction = Self.used(free: window.freePages, total: window.totalPages)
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

    /// `pairing` is the unresolved problem of the recorder this attempt would connect to.
    func decision(_ trigger: Trigger, now: Date, busy: Bool, ready: Bool,
                  recovery: Bool, diskFull: Bool, pairing: KeeperPairingTrouble? = nil) -> Decision {
        guard state.enabled else { return .wait }
        if busy { return .busy }
        if pairing?.holds(at: now) == true { return .wait }
        if recovery { return .recovery }
        if diskFull { return .diskFull }
        guard ready else { return .wait }
        // Its own, longer spacing has passed. It replaces the ones below, which a clock set back could stretch.
        if pairing?.limited == true { return .start }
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
    func observe(_ snapshot: TrialStorageSnapshot, at date: Date) {
        observeStorage(freePages: snapshot.freePages, totalPages: snapshot.totalPages, at: date)
    }

    func observeStorage(freePages: UInt64, totalPages: UInt64, at date: Date) {
        guard let used = Self.used(free: freePages, total: totalPages) else { return }
        var next = state
        next.storageFraction = used
        next.storageObserved = date
        state = next
        checkStorageAlerts()
    }

    /// The Sync tab's "Pendant storage used" value, always naming when it was read.
    static func storageUsedLabel(fraction: Double?, observed: Date?) -> String {
        guard let fraction else { return "Awaiting status" }
        let percent = "\(Int((min(1, max(0, fraction)) * 100).rounded()))%"
        guard let observed else { return percent + " as of the last completed sync" }
        return percent + " as of " + observed.formatted(date: .abbreviated, time: .shortened)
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

    /// `alerting` is false for an attempt that Keeper already makes less often. The owner was told why.
    func failed(now: Date, alerting: Bool = true) {
        var next = state
        next.failures = min(32, next.failures + 1)
        let delay = min(7200, 300 * pow(2, Double(next.failures - 1)))
        next.retryAt = now.addingTimeInterval(delay)
        next.lastUnreachable = nil
        state = next
        if alerting { alert(.failures, active: next.failures > 3) }
    }

    func setPairing(_ troubles: KeeperPairingTroubles) {
        let next = troubles.isEmpty ? nil : troubles
        if next != state.pairing { state.pairing = next }
    }

    /// Automatic sync stopped or slowed down. The engine calls this once per problem
    /// (`KeeperPairingTrouble.alerted`), so it is not kept in `alerts`.
    func alertPairing(stopped: Bool) {
        if state.requestedPermission { services.notify(stopped ? .pairing : .pairingLessOften) }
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
        let priorMinutes = day == state.audioDay ? Int(state.audioSeconds / 60) : nil
        var next = state
        next.audioSeconds = (day == next.audioDay ? next.audioSeconds : 0) + seconds
        next.audioDay = day
        state = next
        if firstInBatch { services.scheduleProcessing() }
        if state.dailyEnabled && priorMinutes != Int(next.audioSeconds / 60) { updateSummary(now) }
    }

    private func updateSummary(_ now: Date) {
        let day = Calendar.current.startOfDay(for: now)
        let minutes = state.dailyEnabled && day == state.audioDay ? Int(state.audioSeconds / 60) : nil
        services.dailySummary(minutes: minutes, day: day)
    }
}
