import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public struct PhoneStoragePolicy {
    public let minimumAge: TimeInterval
    public let margin: UInt32

    public init(minimumAge: TimeInterval = 86_400, margin: UInt32 = 64) {
        self.minimumAge = minimumAge.isFinite ? max(21_600, minimumAge) : 86_400
        self.margin = max(1, margin)
    }
}

public enum StorageFreeingError: Error, Equatable {
    case staleStatus, unexpectedStatus, wrongConnection, unavailable, needsTrial, busy
    case interruptedObservation, unexpectedBatch, changedWindow, missingPage(UInt32), unsafePage(UInt32), evidence
    case noLongerEligible, damagedJournal, priorBoundary(UInt32), unexpectedDelivery(String), recordingGrew
}

extension StorageState {
    // Same one-slot-per-index assumption checked by AckPlanner.Intent.hasConsistentCount.
    func isRecordingGrowth(since prior: Self) -> Bool {
        oldest == prior.oldest && session == prior.session && totalPages == prior.totalPages &&
            newest > prior.newest && freePages < prior.freePages &&
            prior.freePages - freePages == UInt64(newest - prior.newest)
    }
}

/// Construct this in the matching RX callback, using the request ID returned by the
/// radio, the physical peripheral identity, and this connection's unique generation.
public struct StorageFreeingStatus: Sendable {
    public let scope: PageScope
    public let connection: UUID
    public let requestID: UInt32
    public let state: StorageState
    let received: ContinuousClock.Instant

    public init(payload: Data, scope: PageScope, connection: UUID, requestID: UInt32) throws {
        received = .now
        guard (try? TrialStorageSnapshot.confirmsBatchStopped(payload, requestID: requestID)) == true,
              let parsed = try? StorageState(payload: payload) else {
            throw StorageFreeingError.unexpectedStatus
        }
        state = parsed
        guard scope.session == state.session,
              AckPlanner.Intent.hasConsistentCount(oldest: state.oldest, newest: state.newest,
                                                   free: state.freePages, total: state.totalPages) else {
            throw StorageFreeingError.unexpectedStatus
        }
        self.scope = scope
        self.connection = connection
        self.requestID = requestID
    }

    /// Identify the response separately from validating its complete OFF status.
    /// pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f proto/server.proto:117-130,148-151.
    public static func matchesResponse(_ payload: Data, requestID: UInt32) throws -> Bool {
        guard requestID != 0, let response = try Wire.message(Wire.fields(payload), 6) else { return false }
        return try Wire.scalar(Wire.fields(response), 1, default: 0) == UInt64(requestID)
    }

    /// Only well-formed status and response messages may arrive between STOP and a write.
    public static func isControlEnvelope(_ payload: Data) -> Bool {
        guard let fields = try? Wire.fields(payload), !fields.isEmpty else { return false }
        return fields.allSatisfy { field in
            guard field.number == 5 || field.number == 6, let bytes = field.bytes,
                  field.type == 2 else { return false }
            return (try? Wire.fields(bytes)) != nil
        }
    }

    func requireFresh(since start: ContinuousClock.Instant) throws {
        let now = ContinuousClock.now
        guard received >= start, received <= now, now < received.advanced(by: AckPlanner.statusLifetime) else {
            throw StorageFreeingError.staleStatus
        }
    }
}

/// One physical recorder and host-assigned sequence epoch. Page indices from every
/// recording session of a recorder share this storage index space.
struct PendantRecorder: Codable, Hashable, Sendable {
    let device: String
    let epoch: String
    init(device: String, epoch: String) {
        self.device = device
        self.epoch = epoch
    }
    init(_ scope: PageScope) {
        self.init(device: scope.device, epoch: scope.epoch)
    }
}

/// Feed every reassembled notification, before Keeper filters by index or session.
/// Retains only hashes. A malformed envelope or conflicting delivery poisons the batch.
///
/// The status names the current session. After a normal session change, the oldest pages in the
/// window still carry an earlier session. Each index is bound to the session in its own delivered
/// bytes; the window must run from older to newer sessions and never exceed the status session.
public struct StorageFreeingBatch: Sendable {
    public let connection: UUID
    public let scope: PageScope
    let started: ContinuousClock.Instant
    private(set) var hashes: [UInt32: String] = [:]
    private(set) var sessions: [UInt32: UInt32] = [:]
    public private(set) var rejection: String?
    var rejected: Bool { rejection != nil }
    private(set) var stopped: StorageFreeingStatus?
    private let initial: StorageState?

    public init(scope: PageScope, connection: UUID, startingAt initial: StorageState? = nil) {
        self.scope = scope
        self.connection = connection
        self.initial = initial
        started = .now
    }

    public mutating func receive(_ payload: Data) {
        // pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f
        // proto/server.proto:117-130. Only storage, status and response envelopes
        // are understood during this batch. A wrong wire type must not hide a delivery.
        guard !rejected else { return }
        guard stopped == nil, let fields = try? Wire.fields(payload), !fields.isEmpty,
              fields.allSatisfy({ [2, 5, 6].contains($0.number) && $0.type == 2 }) else {
            rejection = "Malformed or unexpected batch envelope for \(scope.device), session \(scope.session)."
            return
        }
        for field in fields where field.number == 2 {
            guard let bytes = field.bytes else { rejection = "Storage field missing bytes."; return }
            let page = FlashPage(storageBuffer: bytes)
            // An earlier session may still occupy the oldest indices. A newer one cannot.
            guard page.classification == .audio, let session = page.session, session <= scope.session,
                  let index = page.index else {
                rejection = "Unexpected page \(page.index.map(String.init) ?? "?"), session \(page.session.map(String.init) ?? "?") on \(scope.device)."
                return
            }
            let digest = SHA256.hex(bytes)
            if let previous = hashes.updateValue(digest, forKey: index), previous != digest {
                rejection = "Differing bytes for page \(index), session \(session) on \(scope.device)."
                return
            }
            sessions[index] = session
        }
    }

    /// The exact ledger scope of every delivered index: this recorder and epoch, with the
    /// session carried by that page's own hashed bytes.
    func pageScopes() throws -> [UInt32: PageScope] {
        guard sessions.count == hashes.count else { throw StorageFreeingError.unexpectedBatch }
        var scopes: [UInt32: PageScope] = [:]
        for (index, session) in sessions {
            guard hashes[index] != nil, session <= scope.session else { throw StorageFreeingError.unexpectedBatch }
            scopes[index] = session == scope.session ? scope
                : try PageScope(device: scope.device, session: session, epoch: scope.epoch)
        }
        return scopes
    }

    public mutating func finish(_ status: StorageFreeingStatus) throws {
        guard stopped == nil, !rejected, status.scope == scope, status.connection == connection,
              started <= status.received else { throw StorageFreeingError.unexpectedBatch }
        // Sessions advance with the storage index. An older session after a newer one,
        // or a session-less delivery, means the index space is not one ordered window.
        var previous: UInt32?
        for index in sessions.keys.sorted() {
            guard let session = sessions[index], previous.map({ $0 <= session }) ?? true else {
                throw StorageFreeingError.unexpectedBatch
            }
            previous = session
        }
        guard sessions.count == hashes.count else { throw StorageFreeingError.unexpectedBatch }
        if let initial {
            let final = status.state
            guard hashes.keys.allSatisfy({ (final.oldest...final.newest).contains($0) }) else {
                throw StorageFreeingError.unexpectedBatch
            }
            if final.isRecordingGrowth(since: initial) { throw StorageFreeingError.recordingGrew }
            guard final == initial else { throw StorageFreeingError.changedWindow }
        }
        stopped = status
    }
}

struct PhoneAge: Codable {
    struct FileIdentity: Codable, Equatable {
        let device: UInt64
        let inode: UInt64
        let seconds: Int64
        let nanos: Int64

        init(_ url: URL) throws {
            try LocalFiles.checkPath(url)
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw LocalFiles.posixError() }
            guard info.st_mode & S_IFMT == S_IFREG else { throw CoreError.unsafePath }
            device = UInt64(truncatingIfNeeded: info.st_dev)
            inode = UInt64(info.st_ino)
            #if canImport(Darwin)
            let change = info.st_ctimespec
            #else
            let change = info.st_ctim
            #endif
            seconds = Int64(change.tv_sec)
            nanos = Int64(change.tv_nsec)
        }
    }

    let primary: FileIdentity
    let backup: FileIdentity?
    let hash: String
    let verified: Date
    let uptime: TimeInterval

    /// Elapsed time since boot including suspend, so a locked phone ages overnight.
    static func bootElapsed() -> TimeInterval {
        #if canImport(Darwin)
        var scale = mach_timebase_info_data_t()
        guard mach_timebase_info(&scale) == KERN_SUCCESS, scale.denom != 0 else { return 0 }
        return Double(mach_continuous_time()) * Double(scale.numer) / Double(scale.denom) / 1_000_000_000
        #else
        var value = timespec()
        guard clock_gettime(CLOCK_BOOTTIME, &value) == 0 else { return 0 }
        return Double(value.tv_sec) + Double(value.tv_nsec) / 1_000_000_000
        #endif
    }

    func isOldEnough(at date: Date, uptime current: TimeInterval, minimum: TimeInterval) -> Bool {
        // Reboot can only shorten the proven interval. Moving wall time forward alone
        // cannot mature a new page. Moving it backwards postpones eligibility.
        guard uptime > 0, current > 0 else { return false }
        let elapsed = current >= uptime ? current - uptime : current
        return elapsed >= minimum && date.timeIntervalSince(verified) >= minimum
    }
}
