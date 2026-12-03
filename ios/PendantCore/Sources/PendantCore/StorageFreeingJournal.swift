import Foundation

/// The Pendant delivered a page, or reported a status, at or below a confirmed Keeper deletion of
/// `scope`. That boundary no longer proves the Pendant freed those pages, so raw-page offload of the
/// whole recorder stays held. It clears only on evidence that the pages are gone: a later verified
/// status from the same recorder whose oldest index is above `through`, or a verified empty status.
/// Forgetting the recorder settles it too.
struct RedeliveryHold: Codable, Equatable, Sendable {
    let scope: PageScope
    /// The confirmed boundary the delivery or status contradicted.
    let through: UInt32
    /// Lowest index seen at or below `through`.
    let lowest: UInt32
}

/// Read-only projection of StorageFreeingCoordinator's digest-wrapped journal. The deletion
/// coordinator owns all transitions. One snapshot spans a maintenance pass on the host's
/// exclusive lane. It carries no write capability.
///
/// A raw page may leave the phone (rule R1) only when this journal shows Keeper itself confirmed
/// the Pendant freed it: a confirmed outcome covers the page's exact scope and index. The host's
/// other rule (R2, a recorder the owner forgot) lives in the archive's offload index.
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
        let reconciled: [UUID]?
        let redelivered: [RedeliveryHold]?
    }
    private struct Outcome: Decodable { let intent: Intent; let confirmed: Bool }
    private struct Record: Decodable { let bytes: Data; let digest: String }

    let stateURL: URL
    let snapshot: Data?
    /// The single storage-free request whose write may be in flight.
    private(set) var pending: Intent?
    /// Unconfirmed outcomes not yet settled by a later verified status from the same recorder.
    private(set) var unsettled: [Intent] = []
    /// Every unconfirmed outcome, including settled ones.
    private(set) var unconfirmed: [Intent] = []
    private var confirmedThrough: [PageScope: UInt32] = [:]
    private var redelivered: [RedeliveryHold] = []

    public init(root: URL) throws {
        let directory = root.appending(path: "storage-freeing")
        stateURL = directory.appending(path: "state.json")
        snapshot = try Self.read(stateURL)
        var settled: Set<UUID> = []
        if let snapshot {
            let state = try Self.decode(State.self, snapshot)
            pending = state.pending
            confirmedThrough = state.confirmedThrough ?? [:]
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
            if !settled.contains(id) { unsettled.append(outcome.intent) }
        }
        guard (unsettled + [pending].compactMap { $0 }).allSatisfy({ $0.oldest <= $0.newest }) else {
            throw CoreError.corruptLedger
        }
        unsettled.sort { $0.id.uuidString < $1.id.uuidString }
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

    /// False while a storage-free request is pending, or once the journal changed after this snapshot.
    ///
    /// The pending request is the one hold that applies to every recorder. Its write may already be on
    /// the air, and its reconciliation must find the archive exactly as the write was verified against.
    /// Keeper already pauses every sync and maintenance pass until that request is reconciled, so this
    /// adds no new way for one recorder to block another.
    public func permitsRemoval() throws -> Bool {
        guard pending == nil else { return false }
        // A new intent or hold after enumeration invalidates the pass, including at final unlink.
        return try Self.read(stateURL) == snapshot
    }

    /// The device of the pending storage-free request, if any.
    public var pendingDevice: String? { pending?.scope.device }

    /// Rule R1: Keeper confirmed the Pendant freed this page. A confirmed outcome covers its exact
    /// live scope (recorder, session and epoch) at or above its index. A host that stores a page under
    /// another epoch passes the live scope its recorder reported. Holds are checked separately.
    public func confirmedFreed(scope: PageScope, index: UInt32) -> Bool {
        confirmedThrough[scope].map { index <= $0 } == true
    }

    /// Why no raw page of this recorder may leave the phone now, if a journal hold applies to it:
    /// an unconfirmed storage-free outcome not yet settled, or a redelivery hold. Each blocks only
    /// its own recorder.
    public func holdReason(device: String, epoch: String) -> String? {
        let recorder = PendantRecorder(device: device, epoch: epoch)
        let name = "Pendant \(device.prefix(8))"
        if let first = unsettled.first(where: { PendantRecorder($0.scope) == recorder }) {
            return "\(name): a storage-free request for pages \(first.oldest)–\(first.newest) was not confirmed. "
                + "Its recordings stay on this iPhone until Keeper next checks that Pendant's storage, or until you forget it."
        }
        if let first = redelivered.first(where: { PendantRecorder($0.scope) == recorder }) {
            return "\(name) sent pages \(first.lowest)–\(first.through) again after Keeper confirmed freeing them. "
                + "Its recordings stay on this iPhone until a sync shows those pages are gone, or until you forget it."
        }
        return nil
    }

    /// Owner-facing reason that every raw-page offload is paused, if it is.
    public var pendingNotice: String? {
        guard let pending else { return nil }
        return "iCloud offload is paused while a Pendant storage-free request (pages \(pending.oldest)–\(pending.newest)) is checked."
    }
}
