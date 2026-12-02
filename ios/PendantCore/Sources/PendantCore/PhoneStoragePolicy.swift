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
    case noLongerEligible, damagedJournal, priorBoundary(UInt32)
}

/// Construct this in the matching RX callback, using the request ID returned by the
/// radio, the physical peripheral identity, and this connection's unique generation.
public struct StorageFreeingStatus {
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

    func requireFresh(since start: ContinuousClock.Instant) throws {
        let now = ContinuousClock.now
        guard received >= start, received <= now, now < received.advanced(by: AckPlanner.statusLifetime) else {
            throw StorageFreeingError.staleStatus
        }
    }
}

/// Feed every reassembled notification, before Keeper filters by index or session.
/// Retains only hashes. A malformed envelope or conflicting delivery poisons the batch.
public struct StorageFreeingBatch {
    public let connection: UUID
    public let scope: PageScope
    let started: ContinuousClock.Instant
    private(set) var hashes: [UInt32: String] = [:]
    private(set) var rejected = false
    private(set) var stopped: StorageFreeingStatus?

    public init(scope: PageScope, connection: UUID) {
        self.scope = scope
        self.connection = connection
        started = .now
    }

    public mutating func receive(_ payload: Data) {
        // pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f
        // proto/server.proto:117-130. Only storage, status and response envelopes
        // are understood during this batch. A wrong wire type must not hide a delivery.
        guard !rejected, stopped == nil, let fields = try? Wire.fields(payload), !fields.isEmpty,
              fields.allSatisfy({ [2, 5, 6].contains($0.number) && $0.type == 2 }) else {
            rejected = true
            return
        }
        for field in fields where field.number == 2 {
            guard let bytes = field.bytes else { rejected = true; return }
            let page = FlashPage(storageBuffer: bytes)
            guard page.classification == .audio, page.session == scope.session, let index = page.index else {
                rejected = true
                return
            }
            let digest = SHA256.hex(bytes)
            if let previous = hashes.updateValue(digest, forKey: index), previous != digest {
                rejected = true
                return
            }
        }
    }

    public mutating func finish(_ status: StorageFreeingStatus) throws {
        guard stopped == nil, !rejected, status.scope == scope, status.connection == connection,
              started <= status.received else { throw StorageFreeingError.unexpectedBatch }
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
