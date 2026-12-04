import Foundation
import PendantCore

/// The name the owner sees for this install. The sideload build ("Keeper S") renames the app so it
/// can sit next to the Xcode install, and Files and Settings list each copy under its own name.
enum KeeperAppName {
    static let display: String = {
        let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
        return name.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 } ?? "Pendant Keeper"
    }()
}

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
    /// One raw GATT notification of this many bytes. Sent for every notification before the reassembler sees it, and
    /// so before any `payload` or `invalidPayload` it produces, so traffic that completes no message still counts.
    case notified(Int)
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
}

/// How the standing connection to the saved recorder became ready.
enum KeeperStandbyLink: Equatable {
    /// The link was already connected when standby was armed. Nothing changed in range.
    case adopted
    /// A pending standby connect completed.
    case connected
    /// A pending standby connect completed after this standby lost the link.
    case returned
}

/// The central's power state, as far as automatic sync needs it.
enum KeeperRadioPower: Equatable {
    case unknown, resetting, unsupported, unauthorized, poweredOff, poweredOn

    static let permissionOff = "Bluetooth permission is off for \(KeeperAppName.display). Turn it on in Settings › \(KeeperAppName.display)."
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
    func standby(_ id: UUID?, connected: @escaping (UUID, KeeperStandbyLink) -> Void)
    func find(previous: UUID?, fresh: Bool)
    func connect(_ id: UUID)
    func beginGeneration(_ generation: UUID)
    func write(_ command: KeeperCommand) throws -> UInt32
    func writeStorageFree(_ token: AckBoundary.Token) throws
    /// Drops every incomplete multipart message on this connection, so no fragment received before now can complete
    /// a later message, and reports each one dropped, including any the radio dropped itself when a link closed or a
    /// new one began since the last call. Complete messages already delivered are unaffected.
    @discardableResult func discardPartialMessages() -> [FragmentReassembler.Unfinished]
    /// The incomplete multipart messages, unchanged: those still open and those a closed link dropped that no
    /// `discardPartialMessages` has reported yet. Storage freeing proceeds only while this is empty.
    var unfinishedMessages: [FragmentReassembler.Unfinished] { get }
    /// Called while handling `.notified`: the radio does nothing more with that notification. The reassembler never
    /// sees it, so it neither completes nor poisons a group, and no message or error from it is delivered.
    func consumeCurrentNotification()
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
    private let queue: DispatchQueue

    init(label: String = "PendantKeeper.archive", qos: DispatchQoS = .userInitiated) {
        queue = DispatchQueue(label: label, qos: qos)
    }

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
