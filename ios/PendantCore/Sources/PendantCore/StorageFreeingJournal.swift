import Foundation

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
        let reconciled: [UUID]?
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

    /// False while any deletion is pending or an unconfirmed outcome is unsettled.
    public func permitsRemoval() throws -> Bool {
        guard held.isEmpty else { return false }
        // A new intent or reconciliation after enumeration invalidates the pass, including at final unlink.
        return try Self.read(stateURL) == snapshot
    }

    /// The page is known to be gone from its Pendant: a confirmed Keeper deletion covers its exact
    /// scope and index, or it lies below the oldest index of that recorder's latest complete window.
    /// A page still in the Pendant's window would be replayed and restored by the next sync.
    public func releasedFromPendant(_ entry: LedgerEntry) -> Bool {
        if let prior = confirmedThrough[entry.scope], entry.index <= prior { return true }
        if let oldest = pendantOldest[PendantRecorder(entry.scope)], entry.index < oldest { return true }
        return false
    }

    /// Owner-facing reason that raw-page offload is paused, if it is.
    public var holdNotice: String? {
        guard let first = held.first else { return nil }
        let pages = "pages \(first.oldest)–\(first.newest)"
        if first.id == pendingID {
            return "iCloud offload is paused while a Pendant storage-free request (\(pages)) is checked."
        }
        return "iCloud offload is paused: a Pendant storage-free request (\(pages)) was not confirmed. "
            + "It is reconciled on the next complete sync with that Pendant."
    }
}
