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
    case found(UUID, String), ready, payload(Data), invalidPayload(Data, String), wrote(KeeperCommand), statusWritten(UInt32), storageFreeWritten, disconnected(String?), failed(String)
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
    func standby(_ id: UUID?, connected: @escaping (UUID, Bool) -> Void)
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
