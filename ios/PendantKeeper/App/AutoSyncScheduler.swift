import Foundation
import Observation
import PendantCore

/// Only the iOS adapter knows about system task requests, preferences and local notifications.
@MainActor
protocol KeeperAutomationServices: AnyObject {
    func load() -> AutoSyncScheduler.State
    func save(_ state: AutoSyncScheduler.State)
    func requestNotifications()
    func notify(_ alert: AutoSyncScheduler.Alert)
    /// Keep a background refresh requested, or cancel it. `notBefore` is a refused standing connect's retry. A
    /// request is resubmitted to begin no earlier than that, so iOS can still run Keeper when the connect may be
    /// reissued. iOS treats it only as a lower bound and may run the refresh much later or not at all.
    func setRefreshEnabled(_ enabled: Bool, notBefore: Date?)
    func scheduleProcessing()
    func dailySummary(minutes: Int?, day: Date)
}

@MainActor
@Observable
final class AutoSyncScheduler {
    enum Trigger: CaseIterable { case launch, foreground, reconnect, refresh, interval, unlock }
    enum Decision: Equatable { case start, wait, busy, recovery, diskFull }
    enum Alert: String, Codable { case storage75, storage90, recovery, diskFull, failures }

    /// A standing connect that the system refused for a real fault, saved so that a relaunch honors its retry.
    struct StandbyRefusal: Codable, Equatable {
        var recorder: UUID
        /// The retry. No standing connect to `recorder` may start before it.
        var until: Date
        /// Refusals after the counted one and before `until`. Any means the system did not wait for the retry.
        var early: Int
    }

    struct State: Codable {
        var enabled = false
        var qualified = false
        var requestedPermission = false
        var dailyEnabled = false
        var lastAutomatic: Date?
        var lastCheck: Date?
        var lastVerified: Date?
        var verifiedRecorder: UUID?
        var verifiedSnapshot: TrialStorageSnapshot?
        var storageFraction: Double?
        var failures = 0
        var retryAt: Date?
        /// The last automatic attempt that could not reach the recorder, cleared once it is reached.
        var lastUnreachable: Date?
        /// Absent in state saved before it existed, which decodes as no refusal.
        var refusal: StandbyRefusal?
        var alerts: Set<Alert> = []
        var audioDay: Date?
        var audioSeconds: Double = 0
    }

    private(set) var state: State {
        didSet { services.save(state) }
    }
    let services: any KeeperAutomationServices
    let interval: TimeInterval

    init(services: any KeeperAutomationServices, interval: TimeInterval = 20 * 60) {
        self.services = services
        self.interval = interval
        self.state = services.load()
    }

    func migrate(_ history: [SyncOutcome]) {
        // Before automation existed, every completed transfer was owner initiated.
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
        state.enabled = value
        services.setRefreshEnabled(value, notBefore: state.refusal?.until)
    }

    func setDailyEnabled(_ value: Bool, now: Date) {
        state.dailyEnabled = value
        updateSummary(now)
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

    func observe(_ snapshot: TrialStorageSnapshot) {
        state.storageFraction = Self.used(free: snapshot.freePages, total: snapshot.totalPages)
        checkStorageAlerts()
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
        return old.oldest == snapshot.oldest && old.newest == snapshot.newest && old.session == snapshot.session
    }

    func succeeded(automatic: Bool, snapshot: TrialStorageSnapshot, recorder: UUID, now: Date, skipped: Bool) {
        var next = state
        next.lastCheck = now
        if !skipped {
            next.lastVerified = now
            next.verifiedSnapshot = snapshot
            next.verifiedRecorder = recorder
            if automatic { next.lastAutomatic = now }
        }
        next.failures = 0
        next.retryAt = nil
        next.lastUnreachable = nil
        next.refusal = nil
        next.alerts.remove(.failures)
        if !automatic && !next.qualified {
            next.qualified = true
            next.enabled = true
        }
        let ask = !automatic && !next.requestedPermission
        if ask { next.requestedPermission = true }
        state = next
        if ask { services.requestNotifications() }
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

    /// The standing connect to `recorder` hit a fault that range does not explain, such as pairing. It counts as a
    /// failure, but only once per backoff window: a refusal while a retry is pending adds no delay and no alert.
    /// The refusal is saved with that retry, and `standbyStart` then keeps the connect from starting before it.
    /// The background refresh is requested for the retry too.
    func standbyFailed(recorder: UUID, now: Date) {
        var next = state
        if let retry = next.retryAt, retry > now {
            let prior = next.refusal.flatMap { $0.recorder == recorder && $0.until == retry ? $0.early : nil }
            next.refusal = StandbyRefusal(recorder: recorder, until: retry, early: prior.map { $0 + 1 } ?? 0)
            next.lastUnreachable = nil
            state = next
        } else {
            failed(now: now)
            guard let retry = state.retryAt else { return }
            state.refusal = StandbyRefusal(recorder: recorder, until: retry, early: 0)
        }
        if state.enabled { services.setRefreshEnabled(true, notBefore: state.refusal?.until) }
    }

    /// When the standing connect to `recorder` may start. Only a saved refusal of that recorder holds it, so an
    /// ordinary attempt's failure leaves standby free to wait for the recorder.
    func standbyStart(for recorder: UUID, now: Date) -> KeeperStandbyStart {
        guard state.enabled, let refusal = state.refusal, refusal.recorder == recorder, refusal.until > now else {
            return .now
        }
        return refusal.early == 0 ? .after(refusal.until.timeIntervalSince(now)) : .held
    }

    func deferredForNewPages(now: Date) {
        var next = state
        next.lastCheck = now
        if let retry = next.retryAt, retry <= now { next.retryAt = nil }
        next.lastUnreachable = nil
        // The recorder answered, so no refusal stands.
        next.refusal = nil
        state = next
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
