import Foundation
import PendantModels

// Phase 4b-2 (docs/keeper-ai-design.md §19): the owner's opt-in alert that a charging run has written a recap or
// answered a scheduled prompt. Everything decided here is pure and tested on Linux: whether to deliver, which entries
// one alert covers, which entries are never to be announced, the alert's identifier, its fixed wording (counts only,
// `RecapWording.notification(for:)`) and the route its tap opens. The app's adapter (`KeeperRecapAlerts`) only asks
// iOS. Nothing here carries a title, a prompt, an answer, a quote or a recording ID: only opaque entry IDs.

/// Keep the read, post and ledger update together across suspensions. Each wake waits its turn
/// and delivers in its own task, so expiration of an earlier wake cannot cancel a later one.
@MainActor
public final class RecapAlertDelivery {
    private var delivering = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init() {}

    public func run(_ deliver: @MainActor () async -> Void) async {
        guard !Task.isCancelled else { return }
        if delivering {
            await withCheckedContinuation { waiters.append($0) }
        } else {
            delivering = true
        }
        // Transfer the turn directly, even if this wake expired while it waited.
        defer {
            if waiters.isEmpty { delivering = false }
            else { waiters.removeFirst().resume() }
        }
        guard !Task.isCancelled else { return }
        await deliver()
    }
}

/// The owner's choice, kept outside the store (no text in it). Off until the owner turns it on.
public struct RecapAlertSettings: Codable, Sendable, Equatable {
    public var enabled: Bool
    /// When the owner last turned alerts on: only entries a charging run wrote since then are ever announced, so
    /// turning them on never back-fills entries written while they were off.
    public var since: Date?

    public init(enabled: Bool = false, since: Date? = nil) {
        self.enabled = enabled
        self.since = since
    }

    public static let off = RecapAlertSettings()

    /// Turned on at `date`, which is the new `since`.
    public static func on(at date: Date) -> RecapAlertSettings { RecapAlertSettings(enabled: true, since: date) }
}

/// Whether iOS lets Keeper alert, as the system settings say now.
public enum RecapAlertPermission: Sendable, Equatable {
    /// Never asked: Keeper asks only when the owner turns recap alerts on.
    case notAsked
    /// Turned off in Settings, or declined.
    case denied
    case allowed
}

/// An entry waiting to be announced (`RecapEntry.notifyPending`, set only for a charging wake's newest new run of a
/// schedule), with only what the plan needs: its opaque ID, its kind and when it was written.
public struct RecapAlertCandidate: Sendable, Equatable {
    public var entryID: String
    public var kind: RecapKind
    public var created: Date

    public init(entryID: String, kind: RecapKind, created: Date) {
        self.entryID = entryID
        self.kind = kind
        self.created = created
    }
}

extension RecapBook {
    /// Every entry still waiting to be announced, with when it was written. IDs, kinds and dates only.
    public func alertCandidates() async throws -> [RecapAlertCandidate] {
        try await store.recapEntries().filter(\.notifyPending).map {
            RecapAlertCandidate(entryID: $0.id, kind: $0.kind, created: $0.created)
        }
    }
}

/// Where a tap on a recap alert goes.
public enum RecapAlertRoute: Sendable, Equatable, Hashable {
    /// The one entry the alert announced.
    case entry(String)
    /// The history, for an alert that announced several entries.
    case history

    static let routeKey = "keeper.recaps.route"
    static let entryKey = "keeper.recaps.entry"

    /// What the alert carries for its tap: a route name and, for one entry, its opaque ID. Nothing else.
    public var userInfo: [String: String] {
        switch self {
        case .entry(let id): [Self.routeKey: "entry", Self.entryKey: id]
        case .history: [Self.routeKey: "history"]
        }
    }

    /// The route an alert's `userInfo` names, or nil for any other alert (sync alerts, the 9 pm summary, the
    /// reminder to reopen Keeper), which keep opening Keeper as they always did. An entry ID that isn't one Keeper
    /// could have made opens the history instead.
    public init?(userInfo: [AnyHashable: Any]) {
        guard let route = userInfo[Self.routeKey] as? String else { return nil }
        switch route {
        case "entry":
            if let id = userInfo[Self.entryKey] as? String, Self.isEntryID(id) { self = .entry(id) } else { self = .history }
        case "history":
            self = .history
        default:
            return nil
        }
    }

    /// An opaque entry ID as the book makes them (a UUID): letters, digits and hyphens, at most 64 characters.
    static func isEntryID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 64 && id.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45
        }
    }
}

/// What to do with the entries waiting to be announced after a charging run.
public struct RecapAlertPlan: Sendable, Equatable {
    /// The entries one alert announces, oldest first; empty for no alert.
    public var announce: [RecapAlertCandidate]
    /// Entries that will never be announced: written while alerts were off, before they were last turned on, too long
    /// ago, already announced, or while iOS doesn't allow alerts. Cleared without an alert.
    public var retire: Set<String>

    /// An entry written longer ago than this is never announced: a later charging run that finds it still waiting
    /// (an alert iOS refused to add) would only say something old.
    public static let maximumAge: TimeInterval = 12 * 60 * 60

    /// The plan for `pending` now. `delivered` holds the entries an earlier alert already announced whose clearing in
    /// the store hasn't been confirmed yet, so a retry never announces them twice.
    public static func make(pending: [RecapAlertCandidate], settings: RecapAlertSettings, permission: RecapAlertPermission,
                            delivered: Set<String>, now: Date) -> RecapAlertPlan {
        let all = Set(pending.map(\.entryID))
        guard settings.enabled, permission == .allowed, let since = settings.since else {
            return RecapAlertPlan(announce: [], retire: all)
        }
        var announce: [RecapAlertCandidate] = []
        var seen: Set<String> = []
        for candidate in pending.sorted(by: { ($0.created, $0.entryID) < ($1.created, $1.entryID) }) {
            guard !delivered.contains(candidate.entryID), candidate.created >= since,
                  now.timeIntervalSince(candidate.created) <= maximumAge, seen.insert(candidate.entryID).inserted else { continue }
            announce.append(candidate)
        }
        return RecapAlertPlan(announce: announce, retire: all.subtracting(announce.map(\.entryID)))
    }

    /// The alert's text: counts only, never a title, a prompt or transcript text. Nil for no alert.
    public var body: String? {
        RecapWording.notification(for: announce.map {
            RecapReady(entryID: $0.entryID, scheduleID: "", occurrence: "", kind: $0.kind, added: true, notify: true)
        })
    }

    /// Where its tap goes: the entry when it announces one, else the history.
    public var route: RecapAlertRoute? {
        guard !announce.isEmpty else { return nil }
        return announce.count == 1 ? .entry(announce[0].entryID) : .history
    }

    /// The alert's identifier: the same for the same entries, so an alert added again after a crash replaces the
    /// first instead of standing beside it. Opaque: a digest of the entry IDs, never a title or recording ID.
    public var identifier: String? {
        guard !announce.isEmpty else { return nil }
        return RecapAlertPlan.identifierPrefix + Self.digest(announce.map(\.entryID).sorted().joined(separator: "\n"))
    }

    /// Every recap alert's identifier starts with this; no other alert's does.
    public static let identifierPrefix = "keeper.recaps.ready."
    /// The thread recap alerts are grouped in.
    public static let threadIdentifier = "keeper.recaps"

    /// FNV-1a, 64 bits, as hex: stable across launches and platforms.
    static func digest(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        let hex = String(hash, radix: 16)
        return String(repeating: "0", count: max(0, 16 - hex.count)) + hex
    }
}

/// The entries an alert announced whose clearing in the store (`markAnnounced`) hasn't been confirmed, kept outside
/// the store: an alert is added first and remembered here at once, then the store is cleared, so a run that stops
/// between the two, or a store that can't be written (a locked iPhone), never announces them a second time. Opaque
/// entry IDs only, bounded.
public struct RecapAlertLedger: Codable, Sendable, Equatable {
    public private(set) var delivered: [String]

    public static let limit = 200

    public init(delivered: [String] = []) { self.delivered = delivered }

    /// An alert announced these.
    public mutating func record(_ ids: [String]) {
        for id in ids where !delivered.contains(id) { delivered.append(id) }
        if delivered.count > Self.limit { delivered.removeFirst(delivered.count - Self.limit) }
    }

    /// The store no longer holds these as waiting: they need no remembering.
    public mutating func forget(_ ids: Set<String>) {
        delivered.removeAll { ids.contains($0) }
    }

    public var ids: Set<String> { Set(delivered) }
}

/// What turning recap alerts on does, given iOS's permission as it stands.
public enum RecapAlertSwitch: Sendable, Equatable {
    /// On, from now.
    case on
    /// Ask iOS first (the owner's own tap): on if allowed, else it stays off and says why.
    case ask
    /// It stays off: notifications are off for Keeper in Settings.
    case denied

    public static func turningOn(with permission: RecapAlertPermission) -> RecapAlertSwitch {
        switch permission {
        case .allowed: .on
        case .notAsked: .ask
        case .denied: .denied
        }
    }

    /// The switch as it shows: on only while the owner chose it and iOS allows it.
    public static func isOn(_ settings: RecapAlertSettings, permission: RecapAlertPermission?) -> Bool {
        settings.enabled && permission == .allowed
    }
}
