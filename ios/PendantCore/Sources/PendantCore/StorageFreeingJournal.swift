import Foundation

/// The latest complete, correlated window from one recorder, beyond its oldest index.
/// A page below that oldest index can belong only to `floorSession` or an earlier session:
/// sessions advance with the storage index. A later-session page at a lower index means the
/// recorder's index space was reset, so this window does not release it.
struct PendantWindowBounds: Codable, Equatable, Sendable {
    /// Newest index of that window.
    let newest: UInt32
    /// The recorder's status session when the window was recorded.
    let session: UInt32
    /// Session carried by the page at the window's oldest index.
    let floorSession: UInt32
}

/// The Pendant delivered or reported pages at or below a confirmed Keeper deletion of `scope`.
/// That boundary no longer proves the Pendant released those pages, so raw-page offload stays
/// held until a later complete, verified window (or a verified empty status) from the same
/// recorder shows that no page of `scope` up to `through` remains.
struct RedeliveryHold: Codable, Equatable, Sendable {
    let scope: PageScope
    /// The confirmed boundary the delivery contradicted.
    let through: UInt32
    /// Lowest index seen at or below `through`.
    let lowest: UInt32
}

/// Read-only projection of StorageFreeingCoordinator's digest-wrapped journal. The deletion
/// coordinator owns all transitions. One snapshot spans a maintenance pass on the host's
/// exclusive lane. It carries no write capability.
public struct StorageFreeingJournalSnapshot: Sendable {
    struct Intent: Decodable, Sendable {
        let id: UUID
        let scope: PageScope
        let oldest: UInt32
        let newest: UInt32
    }
    private struct State: Decodable {
        let ownerEnabled: Bool
        let pending: Intent?
        let confirmedThrough: [PageScope: UInt32]?
        let pendantOldest: [PendantRecorder: UInt32]?
        let pendantBounds: [PendantRecorder: PendantWindowBounds]?
        let reconciled: [UUID]?
        let redelivered: [RedeliveryHold]?
    }
    private struct Outcome: Decodable { let intent: Intent; let confirmed: Bool }
    private struct Record: Decodable { let bytes: Data; let digest: String }

    let stateURL: URL
    let snapshot: Data?
    /// A pending intent, or an unconfirmed outcome not yet settled by a later complete window.
    private(set) var held: [Intent] = []
    /// Every unconfirmed outcome, including settled ones.
    private(set) var unconfirmed: [Intent] = []
    private var pendingID: UUID?
    private var confirmedThrough: [PageScope: UInt32] = [:]
    private var pendantOldest: [PendantRecorder: UInt32] = [:]
    private var pendantBounds: [PendantRecorder: PendantWindowBounds] = [:]
    private var redelivered: [RedeliveryHold] = []
    /// Recorders whose latest sync, unseen by the coordinator, contradicts a recorded boundary.
    private var suspended: Set<PendantRecorder> = []

    public init(root: URL) throws {
        let directory = root.appending(path: "storage-freeing")
        stateURL = directory.appending(path: "state.json")
        snapshot = try Self.read(stateURL)
        var settled: Set<UUID> = []
        if let snapshot {
            let state = try Self.decode(State.self, snapshot)
            if let intent = state.pending {
                held.append(intent)
                pendingID = intent.id
            }
            confirmedThrough = state.confirmedThrough ?? [:]
            pendantOldest = state.pendantOldest ?? [:]
            pendantBounds = state.pendantBounds ?? [:]
            redelivered = state.redelivered ?? []
            settled = Set(state.reconciled ?? [])
        }
        try LocalFiles.checkPath(directory)
        guard try LocalFiles.exists(directory) else { return }
        let children = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        if snapshot == nil, children.contains(where: { ![".lock", "ages"].contains($0) }) {
            throw CoreError.corruptLedger
        }
        for child in children where child.hasSuffix(".json") && child != "state.json" {
            if child.hasPrefix("review-") { continue } // Human-readable diagnostic only.
            guard snapshot != nil, let id = UUID(uuidString: String(child.dropLast(".json".count))),
                  let bytes = try Self.read(directory.appending(path: child)) else { throw CoreError.corruptLedger }
            let outcome = try Self.decode(Outcome.self, bytes)
            guard outcome.intent.id == id else { throw CoreError.corruptLedger }
            guard !outcome.confirmed else { continue }
            unconfirmed.append(outcome.intent)
            if !settled.contains(id) { held.append(outcome.intent) }
        }
        guard held.allSatisfy({ $0.oldest <= $0.newest }) else { throw CoreError.corruptLedger }
    }

    private static func read(_ url: URL) throws -> Data? {
        try LocalFiles.checkPath(url)
        guard try LocalFiles.exists(url) else { return nil }
        guard try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType == .typeRegular else {
            throw CoreError.unsafePath
        }
        return try Data(contentsOf: url)
    }

    private static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        let record = try JSONDecoder().decode(Record.self, from: data)
        guard SHA256.hex(record.bytes) == record.digest else { throw CoreError.corruptLedger }
        return try JSONDecoder().decode(type, from: record.bytes)
    }

    /// False while any deletion is pending, an unconfirmed outcome is unsettled, or the Pendant
    /// redelivered pages that a confirmed deletion had covered.
    public func permitsRemoval() throws -> Bool {
        guard held.isEmpty, redelivered.isEmpty else { return false }
        // A new intent or reconciliation after enumeration invalidates the pass, including at final unlink.
        return try Self.read(stateURL) == snapshot
    }

    /// Pass the window of a recorder's latest sync when the deletion coordinator did not observe
    /// that sync's status, for example a sync while the iPhone was locked. If the window contradicts
    /// a recorded boundary (an index reset, a regression, or pages still at or below a confirmed
    /// deletion), no page of that recorder counts as released during this pass.
    public mutating func checkUnobservedWindow(device: String, epoch: String, oldest: UInt32, newest: UInt32,
                                               session: UInt32) {
        let recorder = PendantRecorder(device: device, epoch: epoch)
        if Self.contradicts(oldest: oldest, newest: Int64(newest), session: session,
                            floor: pendantOldest[recorder], bounds: pendantBounds[recorder])
            || confirmedThrough.contains(where: { PendantRecorder($0.key) == recorder && oldest <= $0.value }) {
            suspended.insert(recorder)
        }
    }

    /// A recorder's storage indices and session never move backwards. A status below a recorded
    /// window means the index space was reset or regressed.
    static func contradicts(oldest: UInt32, newest: Int64, session: UInt32, floor: UInt32?,
                            bounds: PendantWindowBounds?) -> Bool {
        if let floor, oldest < floor { return true }
        if let bounds, newest < Int64(bounds.newest) || session < bounds.session { return true }
        return false
    }

    /// The page is known to be gone from its Pendant: a confirmed Keeper deletion covers its exact
    /// scope and index, or it lies below the oldest index of that recorder's latest complete window
    /// and belongs to that window's oldest session or an earlier one. A page still in the Pendant's
    /// window would be replayed and restored by the next sync. When in doubt it is not released.
    public func releasedFromPendant(_ entry: LedgerEntry) -> Bool {
        releasedFromPendant(scope: entry.scope, index: entry.index)
    }

    /// Judges the page at `index` that its recorder delivered under the live status scope `scope`.
    /// A host that stores a page under another epoch passes the scope its recorder reports.
    ///
    /// `recorderInactive` means the host found that no sync can deliver this page under `scope`
    /// again. That recorder is not the one in use and has not synced within the offload age, so
    /// nothing can restore the phone copy and restart its age. Such a page is released even if its
    /// Pendant may still hold it. A redelivery hold or a contradicting unobserved window still
    /// keeps it.
    public func releasedFromPendant(scope: PageScope, index: UInt32, recorderInactive: Bool = false) -> Bool {
        let recorder = PendantRecorder(scope)
        guard !suspended.contains(recorder),
              !redelivered.contains(where: { $0.scope == scope && index <= $0.through }) else { return false }
        if let prior = confirmedThrough[scope], index <= prior { return true }
        if let oldest = pendantOldest[recorder], index < oldest {
            // Journals written before the bounds existed carry only the oldest index.
            guard let bounds = pendantBounds[recorder] else { return true }
            if scope.session <= bounds.floorSession { return true }
        }
        return recorderInactive
    }

    /// Owner-facing reason that raw-page offload is paused, if it is.
    public var holdNotice: String? {
        if let first = held.first {
            let pages = "pages \(first.oldest)–\(first.newest)"
            if first.id == pendingID {
                return "iCloud offload is paused while a Pendant storage-free request (\(pages)) is checked."
            }
            return "iCloud offload is paused: a Pendant storage-free request (\(pages)) was not confirmed. "
                + "It is reconciled on the next complete sync with that Pendant."
        }
        if let first = redelivered.first {
            return "iCloud offload is paused: the Pendant sent pages \(first.lowest)–\(first.through) again after "
                + "Keeper confirmed freeing them. Offload resumes after a complete sync shows those pages are gone from the Pendant."
        }
        if !suspended.isEmpty {
            return "iCloud offload is paused for pages the Pendant may still hold: its latest sync reported storage "
                + "that Keeper's records don't explain. Offload resumes after the next sync with the iPhone unlocked."
        }
        return nil
    }
}
