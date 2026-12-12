import Foundation
import Observation
import PendantAssistant
import PendantModels
@preconcurrency import UserNotifications

/// The owner's opt-in alert that a charging run wrote a recap or answered a scheduled prompt (phase 4b-2,
/// docs/keeper-ai-design.md §19), and the routing of its tap. Off until the owner turns it on in Recaps › Schedules;
/// iOS's permission is asked only then, by that tap. It is separate from the sync alerts and the 9 pm summary, which
/// keep their own permission request, identifiers and wording.
///
/// What an alert says and which entries it covers is `RecapAlertPlan`'s decision (PendantAssistant, tested on Linux):
/// a fixed title (Keeper's name), counts only (`RecapWording.notification(for:)`), and for its tap a route name and at
/// most one opaque entry ID. Never a title, a prompt, an answer, a quote or a recording ID, in its text or its data.
/// Alerts come only from a charging wake (`announceAfterWake`, called from `KeeperAutomation.writeRecaps`), never from
/// a catch-up when Keeper opens, a read or a refresh.
@MainActor
@Observable
final class KeeperRecapAlerts {
    static let shared = KeeperRecapAlerts()

    /// The owner's choice: on or off, and since when (no text).
    nonisolated private static let settingsKey = "keeper.recaps.alerts.v1"
    /// Entries an alert announced whose clearing in the store isn't confirmed yet (opaque entry IDs only).
    nonisolated private static let ledgerKey = "keeper.recaps.alerts.delivered.v1"

    private(set) var settings: RecapAlertSettings
    /// iOS's permission as last read; nil before the first read.
    private(set) var permission: RecapAlertPermission?
    /// A tap on the switch is being handled: the switch is disabled meanwhile.
    private(set) var working = false
    /// Why the last tap couldn't turn alerts on, or nil.
    private(set) var note: String?
    private var permissionRead = 0
    private static var announcing = false
    private static var wakePending = false

    private init() { settings = Self.loadSettings() }

    /// The switch as it shows: on only while the owner chose it and iOS allows it now.
    var isOn: Bool { RecapAlertSwitch.isOn(settings, permission: permission) }

    /// Whether the owner chose alerts but iOS doesn't allow them now (turned off in Settings since).
    var revoked: Bool { settings.enabled && permission == .denied }

    // MARK: The switch

    /// Reads iOS's permission again (Recaps › Schedules appearing, Keeper coming to the foreground).
    func refreshPermission() async {
        guard !working, !Task.isCancelled else { return }
        permissionRead += 1
        let token = permissionRead
        let current = await Self.readPermission()
        guard token == permissionRead, !Task.isCancelled else { return }
        permission = current
        if current == .allowed { note = nil }
    }

    /// The owner's tap. Turning on asks iOS only when it never asked (`RecapAlertSwitch`); refused or off in Settings,
    /// the switch stays off and says why. Turning on starts from now: nothing written before is announced.
    func setEnabled(_ on: Bool) async {
        guard !working else { return }
        permissionRead += 1
        working = true
        defer { working = false }
        note = nil
        guard on else {
            settings = .off
            Self.save(settings)
            return
        }
        let current = await Self.readPermission()
        permission = current
        switch RecapAlertSwitch.turningOn(with: current) {
        case .on:
            break
        case .denied:
            note = RecapScreenWording.alertsDenied
            return
        case .ask:
            let granted = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) == true
            permission = await Self.readPermission()
            guard granted, permission == .allowed else {
                note = RecapScreenWording.alertsDenied
                return
            }
        }
        settings = .on(at: Date())
        Self.save(settings)
    }

    nonisolated static func readPermission() async -> RecapAlertPermission {
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        switch status {
        case .authorized, .provisional, .ephemeral: return .allowed
        case .notDetermined: return .notAsked
        case .denied: return .denied
        @unknown default: return .denied
        }
    }

    nonisolated static func loadSettings() -> RecapAlertSettings {
        guard let data = UserDefaults.standard.data(forKey: settingsKey),
              let settings = try? JSONDecoder().decode(RecapAlertSettings.self, from: data) else { return .off }
        return settings
    }

    nonisolated private static func save(_ settings: RecapAlertSettings) {
        if let data = try? JSONEncoder().encode(settings) { UserDefaults.standard.set(data, forKey: settingsKey) }
    }

    nonisolated private static func loadLedger() -> RecapAlertLedger {
        guard let data = UserDefaults.standard.data(forKey: ledgerKey),
              let ledger = try? JSONDecoder().decode(RecapAlertLedger.self, from: data) else { return RecapAlertLedger() }
        return ledger
    }

    nonisolated private static func save(_ ledger: RecapAlertLedger) {
        if let data = try? JSONEncoder().encode(ledger) { UserDefaults.standard.set(data, forKey: ledgerKey) }
    }

    // MARK: After a charging wake

    /// After a charging wake's recap step: announces, in one alert, the entries that wake (or an earlier one whose
    /// alert iOS refused) wrote since the owner turned alerts on, and clears every entry waiting to be announced that
    /// never will be (alerts off, not allowed in Settings, written before they were turned on, too old, or already
    /// announced). The alert is added first and remembered at once (`RecapAlertLedger`), then the store is cleared, so
    /// a wake that stops between the two, or a store that can't be written, never announces an entry twice; an alert
    /// iOS refuses is tried again at the next wake. A store that can't be read (a locked iPhone) does nothing now.
    static func announceAfterWake() async {
        // A second wake can arrive while iOS adds the first alert. Read its candidates only after
        // the first delivery and ledger update finish, including any entries the second wake wrote.
        guard !Task.isCancelled else { return }
        if announcing {
            wakePending = true
            return
        }
        announcing = true
        defer { announcing = false }
        repeat {
            wakePending = false
            await announcePending()
        } while wakePending && !Task.isCancelled
    }

    private static func announcePending() async {
        guard KeeperRecaps.storeExists(), let recaps = await KeeperRecapsService.shared.open() else { return }
        let book = recaps.book
        let pending: [RecapAlertCandidate]
        do { pending = try await book.alertCandidates() } catch { return }
        guard !pending.isEmpty else { return }
        let permission = await readPermission()
        guard !Task.isCancelled else { return }
        var ledger = loadLedger()
        let plan = RecapAlertPlan.make(pending: pending, settings: loadSettings(), permission: permission,
                                       delivered: ledger.ids, now: Date())
        var cleared = plan.retire
        if let identifier = plan.identifier, let body = plan.body, let route = plan.route {
            let content = UNMutableNotificationContent()
            content.title = KeeperAppName.display
            content.body = body
            content.sound = .default
            content.threadIdentifier = RecapAlertPlan.threadIdentifier
            content.userInfo = route.userInfo as [AnyHashable: Any]
            do {
                try await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
                let announced = plan.announce.map(\.entryID)
                ledger.record(announced)
                save(ledger)
                cleared.formUnion(announced)
            } catch {
                AILog.notice(.recaps, "recap alert was not added", .error(AILog.ErrorKind(error)))
            }
        }
        guard !cleared.isEmpty else { return }
        do {
            try await book.markAnnounced(cleared)
            ledger.forget(cleared)
            save(ledger)
        } catch {
            // The next wake clears them; the ledger keeps the announced ones from a second alert meanwhile.
            AILog.notice(.recaps, "recap alerts could not be cleared", .error(AILog.ErrorKind(error)))
        }
    }

    // MARK: Taps

    /// Makes the app delegate the notification center's delegate, at launch, so a tap that launched Keeper reaches it.
    static func routeTaps(to delegate: KeeperAppDelegate) {
        UNUserNotificationCenter.current().delegate = delegate
    }
}

/// A tap on a recap alert opens its entry (or the history, for an alert covering several) on Today, through
/// `KeeperNavigation`; the entry is read afresh under the current Private marks before anything of it shows. A tap on
/// any other alert (sync, storage, the 9 pm summary, the reminder to reopen Keeper) does what it always did: it opens
/// Keeper and nothing more. No alert is shown while Keeper is in the foreground, as before this delegate existed.
extension KeeperAppDelegate: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              let route = RecapAlertRoute(userInfo: response.notification.request.content.userInfo) else { return }
        await MainActor.run { self.navigation.openRecaps(route) }
    }
}
