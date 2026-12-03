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
    /// encryption. The radio leaves that connect down until the engine's retry has passed.
    case failed(String)
}

/// What the standing connection does when CoreBluetooth drops its link or ends its pending connect.
enum KeeperStandbyLoss: Equatable {
    /// The system is already reconnecting. Issuing another connect would duplicate it.
    case awaitSystem
    /// Issue the standing connect again, starting after `delay` seconds when set.
    case reconnect(delay: Double?)
    /// A real fault, such as pairing or encryption. Report it and do not reissue the connect. The same fault
    /// would fail again at once, so `KeeperStandbyHold` keeps it down until the engine's backoff ends.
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

/// Whether standby may issue its connect to the saved recorder. After a `report`, the system refused that connect
/// for a real fault, and the same fault would fail again at once. The connect stays down while that fault's backoff
/// is pending, even when Bluetooth powers back on or iOS restores the central. The first time the radio is reached
/// after the retry, from a re-arm, power-on or restoration, it issues the connect again. That needs no background
/// time, so the recorder's return can still wake Keeper when the wake that observed the retry was too short to search.
struct KeeperStandbyHold: Equatable {
    /// The last standing connect was refused and has not been reissued.
    private(set) var refused = false

    /// The radio reported a real fault and left the standing connect down.
    mutating func refuse() { refused = true }

    /// A new standby, or an attempt's search, starts from a clean state.
    mutating func reset() { refused = false }

    /// Whether to issue the standing connect now. `backoff` is true while the engine's retry is still pending.
    /// A held connect is released once that retry has passed.
    mutating func mayConnect(backoff: Bool) -> Bool {
        guard refused else { return true }
        if backoff { return false }
        refused = false
        return true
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
}

@MainActor
protocol KeeperRadio: AnyObject {
    var event: ((KeeperRadioEvent) -> Void)? { get set }
    /// Bluetooth is off, unauthorized or unsupported. A silent search then is not a recorder out of range.
    var unavailable: String? { get }
    /// Arm the standing connect to `id`, or retire it for nil. Re-arming the same recorder keeps its request.
    /// `backoff` reports whether a real fault's retry is still pending. A connect that the system refused stays
    /// down while it is, and is reissued on the first re-arm, power-on or restoration after it.
    func standby(_ id: UUID?, backoff: @escaping () -> Bool, connected: @escaping (UUID, KeeperStandbyLink) -> Void)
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
