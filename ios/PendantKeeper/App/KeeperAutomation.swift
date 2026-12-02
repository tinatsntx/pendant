@preconcurrency import BackgroundTasks
import Foundation
import UIKit
@preconcurrency import UserNotifications

@MainActor
enum KeeperAutomation {
    /// The recordings pipeline may install cancellable on-device work here.
    static var onChargingProcessing: @MainActor () async throws -> Void = {}
}

@MainActor
private final class TaskCompletion {
    private var task: BGTask?
    var isPending: Bool { task != nil }
    init(_ task: BGTask) { self.task = task }
    func finish(_ success: Bool) {
        guard let task else { return }
        self.task = nil
        task.expirationHandler = nil
        task.setTaskCompleted(success: success)
    }
}

@MainActor
final class IPhoneAutomation: KeeperAutomationServices {
    private let refreshID = "com.tinatsntx.pendantkeeper.sync"
    private let processingID = "com.tinatsntx.pendantkeeper.transcribe"
    private let summaryID = "keeper.daily-summary"
    private let defaultsKey = "keeper.automatic-sync.v1"
    private let notifications = UNUserNotificationCenter.current()
    private var refreshQueued = false
    private var permission: Task<Bool, Never>?

    func load() -> AutoSyncScheduler.State {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let state = try? JSONDecoder().decode(AutoSyncScheduler.State.self, from: data) else { return .init() }
        return state
    }

    func save(_ state: AutoSyncScheduler.State) {
        if let data = try? JSONEncoder().encode(state) { UserDefaults.standard.set(data, forKey: defaultsKey) }
    }

    func register(engine: SyncEngine) {
        let scheduler = BGTaskScheduler.shared
        scheduler.register(forTaskWithIdentifier: refreshID, using: .main) { task in
            MainActor.assumeIsolated {
                guard let task = task as? BGAppRefreshTask else { task.setTaskCompleted(success: false); return }
                let completion = TaskCompletion(task)
                self.refreshQueued = false
                self.setRefreshEnabled(engine.automation?.state.enabled == true)
                task.expirationHandler = {
                    Task { @MainActor in
                        guard completion.isPending else { return }
                        engine.expireRefresh()
                        completion.finish(false)
                    }
                }
                engine.backgroundRefresh { success in completion.finish(success) }
            }
        }
        scheduler.register(forTaskWithIdentifier: processingID, using: .main) { task in
            MainActor.assumeIsolated {
                guard let task = task as? BGProcessingTask else { task.setTaskCompleted(success: false); return }
                let completion = TaskCompletion(task)
                let job = Task { @MainActor in
                    do {
                        try Task.checkCancellation()
                        try await KeeperAutomation.onChargingProcessing()
                        completion.finish(!Task.isCancelled)
                    } catch { completion.finish(false) }
                }
                task.expirationHandler = {
                    job.cancel()
                    Task { @MainActor in completion.finish(false) }
                }
            }
        }
    }

    func setRefreshEnabled(_ enabled: Bool) {
        if !enabled {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: refreshID)
            refreshQueued = false
        } else if !refreshQueued {
            let request = BGAppRefreshTaskRequest(identifier: refreshID)
            request.earliestBeginDate = Date(timeIntervalSinceNow: 30 * 60)
            do {
                try BGTaskScheduler.shared.submit(request)
                refreshQueued = true
            } catch { NSLog("Keeper background refresh unavailable: %@", error.localizedDescription) }
        }
    }

    func scheduleProcessing() {
        let request = BGProcessingTaskRequest(identifier: processingID)
        request.requiresExternalPower = true
        do { try BGTaskScheduler.shared.submit(request) }
        catch { NSLog("Keeper charging processing unavailable: %@", error.localizedDescription) }
    }

    func requestNotifications() {
        permission = Task { (try? await notifications.requestAuthorization(options: [.alert, .sound])) == true }
    }

    func notify(_ alert: AutoSyncScheduler.Alert) {
        let body: String
        switch alert {
        case .storage75: body = "Your Pendant is at least 75% full. Keeper will check it more often."
        case .storage90: body = "Your Pendant is at least 90% full. Open Sync to check archive coverage."
        case .recovery: body = "Open Keeper with the original Pendant nearby to resolve the interrupted sync."
        case .diskFull: body = "Your iPhone archive is full. Free space, then open Sync and tap Retry after freeing space."
        case .failures: body = "Four or more automatic syncs failed. Open Sync to see what needs attention."
        }
        addNotification(id: "keeper." + alert.rawValue, body: body, trigger: nil)
    }

    func dailySummary(minutes: Int?, day: Date) {
        guard let minutes else {
            notifications.removePendingNotificationRequests(withIdentifiers: [summaryID])
            return
        }
        let calendar = Calendar.current
        guard let evening = calendar.date(bySettingHour: 21, minute: 0, second: 0, of: day),
              evening > Date() else { return }
        let date = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: evening)
        addNotification(id: summaryID, body: "Synced \(minutes) minutes of audio today.",
                        trigger: UNCalendarNotificationTrigger(dateMatching: date, repeats: false))
    }

    private func addNotification(id: String, body: String, trigger: UNNotificationTrigger?) {
        Task {
            if let permission, !(await permission.value) { return }
            let content = UNMutableNotificationContent()
            content.title = "Pendant Keeper"
            content.body = body
            content.sound = .default
            let request = UNNotificationRequest(identifier: id, content: content, trigger: trigger)
            do { try await notifications.add(request) }
            catch { NSLog("Keeper local notification unavailable: %@", error.localizedDescription) }
        }
    }
}
