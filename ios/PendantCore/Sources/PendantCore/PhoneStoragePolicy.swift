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

    /// Correlated OFF status for real-Pendant archived-backlog freeing. Accepts both open-newest
    /// (`total - free == newest - oldest`) and closed-newest (`total - free == newest - oldest + 1`)
    /// slot counts, matching `SyncWindow.newestIsOpen`.
    public init(backlogPayload payload: Data, scope: PageScope, connection: UUID, requestID: UInt32) throws {
        received = .now
        guard (try? TrialStorageSnapshot.confirmsBatchStopped(payload, requestID: requestID)) == true,
              let parsed = try? StorageState(payload: payload) else {
            throw StorageFreeingError.unexpectedStatus
        }
        state = parsed
        guard scope.session == state.session,
              state.oldest <= state.newest, state.newest <= UInt32(Int32.max),
              state.totalPages <= UInt64(UInt32.max), state.freePages <= state.totalPages else {
            throw StorageFreeingError.unexpectedStatus
        }
        let occupied = state.totalPages - state.freePages
        let span = UInt64(state.newest - state.oldest)
        guard occupied == span || occupied == span + 1 else {
            throw StorageFreeingError.unexpectedStatus
        }
        self.scope = scope
        self.connection = connection
        self.requestID = requestID
    }

    /// Closed index range of complete stored pages (excluding an open `newest` page being written).
    public var storedRange: ClosedRange<UInt32>? {
        guard state.oldest <= state.newest, state.freePages <= state.totalPages else { return nil }
        let occupied = state.totalPages - state.freePages
        guard occupied > 0 else { return nil }
        let span = UInt64(state.newest - state.oldest)
        if occupied == span {
            guard state.newest > state.oldest else { return nil }
            return state.oldest...(state.newest - 1)
        }
        if occupied == span + 1 {
            return state.oldest...state.newest
        }
        return nil
    }

    /// True if more than `duration` has elapsed since this status arrived from the radio.
    public func isOlderThan(_ duration: Duration) -> Bool {
        received.duration(to: .now) >= duration
    }

    /// Identify the response separately from validating its complete OFF status.
    /// pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f proto/server.proto:117-130,148-151.
    public static func matchesResponse(_ payload: Data, requestID: UInt32) throws -> Bool {
        guard requestID != 0, let response = try Wire.message(Wire.fields(payload), 6) else { return false }
        return try Wire.scalar(Wire.fields(response), 1, default: 0) == UInt64(requestID)
    }

    /// While STOP is pending a confirmed batch may still deliver pages for archive verification.
    public static func isBatchEnvelope(_ payload: Data) -> Bool {
        isValidEnvelope(payload, allowStorage: true)
    }

    /// Only well-formed status and response messages may arrive between STOP and a write.
    public static func isControlEnvelope(_ payload: Data) -> Bool {
        isValidEnvelope(payload, allowStorage: false)
    }

    private static func isValidEnvelope(_ payload: Data, allowStorage: Bool) -> Bool {
        guard let fields = try? Wire.fields(payload), !fields.isEmpty else { return false }
        return fields.allSatisfy { field in
            if allowStorage && field.number == 2 { return field.type == 2 && field.bytes != nil }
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

/// Feed every reassembled notification, before Keeper filters by index or session.
/// Retains only hashes. A malformed envelope or conflicting delivery poisons the batch.
public struct StorageFreeingBatch: Sendable {
    public let connection: UUID
    public let scope: PageScope
    let started: ContinuousClock.Instant
    private(set) var hashes: [UInt32: String] = [:]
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
            guard page.classification == .audio, page.session == scope.session, let index = page.index else {
                rejection = "Unexpected page \(page.index.map(String.init) ?? "?"), session \(page.session.map(String.init) ?? "?") on \(scope.device)."
                return
            }
            let digest = SHA256.hex(bytes)
            if let previous = hashes.updateValue(digest, forKey: index), previous != digest {
                rejection = "Differing bytes for page \(index), session \(scope.session) on \(scope.device)."
                return
            }
        }
    }

    public mutating func finish(_ status: StorageFreeingStatus) throws {
        guard stopped == nil, !rejected, status.scope == scope, status.connection == connection,
              started <= status.received else { throw StorageFreeingError.unexpectedBatch }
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
    /// False when backlog freeing started this wait: it checks the bytes, but never decodes the audio. Records from
    /// before this field have none, and were only written after decoding.
    var decoded: Bool?
    var isDecoded: Bool { decoded ?? true }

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

    /// Time until `isOldEnough` could pass on this boot. Only for deciding when to look again, never as permission.
    func remaining(at date: Date, uptime current: TimeInterval, minimum: TimeInterval) -> TimeInterval {
        guard uptime > 0, current > 0 else { return minimum }
        let elapsed = current >= uptime ? current - uptime : current
        return max(0, minimum - elapsed, minimum - date.timeIntervalSince(verified))
    }
}

/// The two clocks that prove a phone copy's age. Never the Pendant's clock, a page timestamp or a file date.
struct PhoneClock: Sendable {
    let date: @Sendable () -> Date
    let uptime: @Sendable () -> TimeInterval

    static let system = PhoneClock(date: { Date() }, uptime: { PhoneAge.bootElapsed() })
}
