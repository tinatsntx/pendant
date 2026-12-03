import Foundation
import PendantCore

/// Ordinary sync commands. Storage freeing uses a separate typed sink.
enum KeeperCommand: String, CaseIterable, Codable {
    case status, startBatch, stopBatch

    func packet(index: UInt32) throws -> Data {
        let command: CommandPolicy
        switch self {
        case .status: command = .getStatus
        case .startBatch: command = .downloadPages(batch: true, realtime: false)
        case .stopBatch: command = .downloadPages(batch: false, realtime: false)
        }
        return try command.encode(messageIndex: index, requestID: UInt64(index))
    }
}

/// Every GATT write passes through this allowlist. It is the same three-packet
/// boundary that Pendant Trial used on hardware (status, batch start, batch stop).
#if SWIFT_PACKAGE
// The app declares this type alongside its audited GATT sink in KeeperBluetooth.swift.
enum KeeperWriteBoundary {}
#endif

extension KeeperWriteBoundary {
    static func send(_ packet: Data, index: UInt32, transmit: (Data) -> Void) throws {
        let allowed: [CommandPolicy] = [.getStatus, .downloadPages(batch: true, realtime: false),
                                        .downloadPages(batch: false, realtime: false)]
        guard try allowed.contains(where: { try $0.encode(messageIndex: index, requestID: UInt64(index)) == packet }) else {
            throw CoreError.invalidScope
        }
        transmit(packet)
    }
}

enum KeeperRadioEvent {
    /// `linked` is the physical connection. `ready` follows once service discovery and notifications succeed.
    case found(UUID, String), linked, ready, payload(Data), invalidPayload(Data, String), wrote(KeeperCommand), statusWritten(UInt32), storageFreeWritten, disconnected(String?), failed(String)
    /// The system ended a connect request before the physical link because the recorder never answered.
    case unreachable(String)
}

/// Why the system ended a connect request before the physical link.
enum KeeperConnectFailure: Equatable {
    /// The recorder never answered, as when it is out of range. The same as a search that times out.
    case unreachable
    /// Anything range does not explain, such as pairing, encryption or an unknown error. It backs off.
    case problem

    /// `CBErrorDomain`. The SwiftPM build has no CoreBluetooth, so the domain is compared as text.
    static let coreBluetoothDomain = "CBErrorDomain"
    /// `CBError.Code.connectionTimeout`: the peer did not answer the connection request in time.
    static let connectionTimeout = 6

    /// Only `connectionTimeout` qualifies. It is the one code that says the peer never answered.
    /// `connectionFailed` (10) and `peripheralDisconnected` (7) do not say why, so a fault could hide behind them.
    /// Pairing and encryption codes are real problems: `peerRemovedPairingInformation` (14),
    /// `encryptionTimedOut` (15) and `tooManyLEPairedDevices` (16). So are `unknownDevice` (12),
    /// any other domain such as an ATT authorization error, and a missing error.
    init(domain: String?, code: Int?) {
        self = domain == Self.coreBluetoothDomain && code == Self.connectionTimeout ? .unreachable : .problem
    }

    /// What the owner sees for a `problem`, with the system's description when there is one.
    static func message(_ detail: String?) -> String {
        "Could not connect to the Pendant." + (detail.map { " (\($0))" } ?? "")
    }
}

/// What the standing connection to the saved recorder reported.
enum KeeperStandbyLink: Equatable {
    /// The link was already connected when standby was armed. Nothing changed in range.
    case adopted
    /// A pending standby connect completed.
    case connected
    /// A pending standby connect completed after this standby lost the link.
    case returned
    /// The system refused the standing connect for a reason range does not explain, such as pairing or
    /// encryption. The engine records the refusal before the radio asks `KeeperStandbyStart` whether to reissue.
    case failed(String)
}

/// What the standing connection does when CoreBluetooth drops its link or ends its pending connect.
enum KeeperStandbyLoss: Equatable {
    /// The system is already reconnecting. Issuing another connect would duplicate it.
    case awaitSystem
    /// Issue the standing connect again, starting after `delay` seconds when set.
    case reconnect(delay: Double?)
    /// A real fault, such as pairing or encryption. Report it before anything is reissued. The same fault would
    /// fail again at once, so `KeeperStandbyStart` decides whether the connect is reissued and when it may start.
    case report(String)

    /// A failed standing connect that only timed out starts its next request after this delay.
    static let unreachableDelay: Double = 5

    /// `failed` is `didFailToConnect`. Otherwise the established link disconnected.
    static func decide(failed: Bool, reconnecting: Bool, domain: String?, code: Int?, detail: String?) -> Self {
        guard failed else { return reconnecting ? .awaitSystem : .reconnect(delay: nil) }
        switch KeeperConnectFailure(domain: domain, code: code) {
        case .unreachable: return .reconnect(delay: unreachableDelay)
        case .problem: return .report(KeeperConnectFailure.message(detail))
        }
    }
}

/// When standby may start its connect to the saved recorder. The engine answers from its saved record of a
/// standing connect that the system refused for a real fault, so a relaunched Keeper answers the same way.
///
/// After a refusal, the radio reissues the connect at once with a system start delay that runs to the retry.
/// The pending request belongs to CoreBluetooth, so even if iOS grants Keeper no other execution, the recorder
/// completing it after the retry wakes Keeper. A recorder that is in range and still refuses fails it once per
/// backoff window, and that failure counts toward the backoff. If a refusal arrives before the retry, the system
/// did not wait. A request issued again could repeat that fail-and-wake cycle, so the connect is `held`: it stays
/// down until the retry, and the background refresh is requested for the retry instead.
/// UNVERIFIED on hardware: iOS honoring a start delay of several minutes or hours for a suspended app.
enum KeeperStandbyStart: Equatable {
    /// No refused connect's retry is pending.
    case now
    /// Issue the connect, but the system must not start it for this many seconds.
    case after(Double)
    /// A refusal came before its retry. Leave the connect down until the retry has passed.
    case held

    /// The start delay for a standing connect that would otherwise use `delay`. A pending retry outlasts it.
    func startDelay(_ delay: Double?) -> Double? {
        guard case let .after(wait) = self else { return delay }
        return max(wait, delay ?? 0)
    }

    /// After a refusal: the start delay to reissue the connect with, or nil to leave it down.
    var reissueAfterRefusal: Double? {
        guard case let .after(wait) = self else { return nil }
        return wait
    }
}

/// The central's power state, as far as automatic sync needs it.
enum KeeperRadioPower: Equatable {
    case unknown, resetting, unsupported, unauthorized, poweredOff, poweredOn

    static let permissionOff = "Bluetooth permission is off for Pendant Keeper. Turn it on in Settings › Pendant Keeper."
    static let off = "Bluetooth is off or unavailable."

    /// A settled state that no range change can fix. Unknown and resetting are transient.
    var problem: String? {
        switch self {
        case .unauthorized: return Self.permissionOff
        case .unsupported, .poweredOff: return Self.off
        case .unknown, .resetting, .poweredOn: return nil
        }
    }
}

/// A restored connection can already be connected or still be awaiting range.
enum KeeperLinkState { case disconnected, connecting, connected, disconnecting }
enum KeeperLinkAction {
    case ignore, drain, restartPending, connect, awaitConnection, adopt

    static func decide(recorder: UUID, wanted: UUID?, state: KeeperLinkState, fresh: Bool) -> Self {
        guard wanted == nil || wanted == recorder else { return .ignore }
        switch state {
        case .connected: return fresh ? .drain : .adopt
        case .connecting: return fresh ? .restartPending : .awaitConnection
        case .disconnected: return .connect
        case .disconnecting: return .drain
        }
    }

    /// `restarting`: Keeper cancelled this recorder's pending connect to issue its own, so a connecting state is
    /// stale. `delayedStandby`: the pending connect is the standing one, which waits for a refused fault's retry.
    /// An attempt must not wait for that, so it is restarted.
    func adjusted(restarting: Bool, delayedStandby: Bool) -> Self {
        if restarting { return self == .restartPending || self == .awaitConnection ? .connect : self }
        return self == .awaitConnection && delayedStandby ? .restartPending : self
    }
}

@MainActor
protocol KeeperRadio: AnyObject {
    var event: ((KeeperRadioEvent) -> Void)? { get set }
    /// Bluetooth is off, unauthorized or unsupported. A silent search then is not a recorder out of range.
    var unavailable: String? { get }
    /// Arm the standing connect to `id`, or retire it for nil. Re-arming the same recorder keeps its request.
    /// `start` says when a standing connect may start after a refused fault. Every standing connect issued while a
    /// retry is pending carries a start delay to it. A `held` connect is reissued on the first re-arm, power-on or
    /// restoration after the retry.
    func standby(_ id: UUID?, start: @escaping () -> KeeperStandbyStart,
                 connected: @escaping (UUID, KeeperStandbyLink) -> Void)
    func find(previous: UUID?, fresh: Bool)
    func connect(_ id: UUID)
    func beginGeneration(_ generation: UUID)
    func write(_ command: KeeperCommand) throws -> UInt32
    func writeStorageFree(_ token: AckBoundary.Token) throws
    func disconnect()
    /// Detach a closing central and its peripheral callbacks before starting a new search.
    func retire()
}

extension KeeperRadio {
    /// Only an established, powered link needs a didDisconnect handshake. A cancelled
    /// connection attempt or an unavailable central may never deliver that callback.
    func closeLink(poweredOn: Bool, connecting: Bool, connected: Bool, reason: String? = nil,
                   cancelRequest: () -> Void, clear: () -> Void) {
        if poweredOn && (connecting || connected) { cancelRequest() }
        if poweredOn && connected { return }
        clear()
        event?(.disconnected(reason))
    }
}

/// Keeper submits archive operations in radio arrival order. Main-actor completions use the same order.
protocol ArchiveWork: Sendable {
    @MainActor func submit<T: Sendable>(_ operation: @escaping @Sendable () throws -> T,
                                        then: @escaping @MainActor @Sendable (Result<T, Error>) -> Void)
}

final class SerialArchiveWork: ArchiveWork {
    private let queue = DispatchQueue(label: "PendantKeeper.archive", qos: .userInitiated)

    @MainActor func submit<T: Sendable>(_ operation: @escaping @Sendable () throws -> T,
                                        then: @escaping @MainActor @Sendable (Result<T, Error>) -> Void) {
        queue.async {
            let result = Result(catching: operation)
            DispatchQueue.main.async { then(result) }
        }
    }
}

protocol KeeperFilePolicy: Sendable {
    var journalProtection: Data.WritingOptions { get }
    func excludeFromBackup(_ directory: URL) throws
}

@MainActor protocol KeeperBackgroundTask: AnyObject {
    var remainingBackgroundTime: TimeInterval? { get }
    func begin(expiration: @escaping @MainActor () -> Void)
    func end()
}

/// A charging task may yield its background assertion after cancellation even if
/// recognition is slow to unwind. Its initial archive access must have ended first.
@MainActor
final class ChargingExpiration {
    private var archiveReadFinished = false
    private var graceElapsed = false
    private var finish: (() -> Void)?

    init(finish: @escaping () -> Void) { self.finish = finish }

    func finishedReadingArchive() { archiveReadFinished = true; finishIfReady() }
    func endedGracePeriod() { graceElapsed = true; finishIfReady() }

    private func finishIfReady() {
        guard archiveReadFinished, graceElapsed, let finish else { return }
        self.finish = nil
        finish()
    }
}
