import CoreBluetooth
import Foundation
import PendantCore

/// The only commands Pendant Keeper can express. There is no deletion command:
/// `CommandPolicy.ack` stays compile-time unavailable and nothing here can reach it.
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
enum KeeperWriteBoundary {
    @MainActor
    static func send(_ packet: Data, index: UInt32, peripheral: CBPeripheral, characteristic: CBCharacteristic) throws {
        try send(packet, index: index) { allowedPacket in
            peripheral.writeValue(allowedPacket, for: characteristic, type: .withResponse)
        }
    }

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
    case found(UUID, String), ready, payload(Data), wrote(KeeperCommand), disconnected, failed(String)
}

@MainActor
protocol KeeperRadio: AnyObject {
    var event: ((KeeperRadioEvent) -> Void)? { get set }
    func find(previous: UUID?)
    func connect(_ id: UUID)
    func write(_ command: KeeperCommand) throws -> UInt32
    func disconnect()
}

/// CoreBluetooth central copied from Pendant Trial's hardware-validated radio.
/// It uses the iPhone's existing system pairing; it never pairs, bonds or unpairs.
@MainActor
final class KeeperBluetooth: NSObject, KeeperRadio, @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    var event: ((KeeperRadioEvent) -> Void)?
    // pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f src/pendant_client/__init__.py:10-19.
    static let service = CBUUID(string: "632DE001-604C-446B-A80F-7963E950F3FB")
    static let transmit = CBUUID(string: "632DE002-604C-446B-A80F-7963E950F3FB")
    static let receive = CBUUID(string: "632DE003-604C-446B-A80F-7963E950F3FB")
    private var central: CBCentralManager?
    private var candidates: [UUID: CBPeripheral] = [:]
    private var target: CBPeripheral?
    private var tx: CBCharacteristic?
    private var rx: CBCharacteristic?
    private var assembler = FragmentReassembler(allowUnindexedSingle: true)
    // pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f proto/server.proto:140-150.
    // Seed the request IDs to reduce reuse across relaunches. UNVERIFIED across firmware.
    private var index = UInt32.random(in: 1...(UInt32.max / 2))
    private var pending: [KeeperCommand] = []
    private var inboundBytes = 0
    private var closing = false
    private var resumeID: UUID?
    /// A sanity bound per connection. A full Pendant holds far less than this.
    private let receiveLimit = 2 * 1024 * 1024 * 1024

    func find(previous: UUID? = nil) {
        // Retire a connection that has not reported its disconnect yet, so a new search is never blocked by it.
        if let old = target, let central, old.state != .disconnected { central.cancelPeripheralConnection(old) }
        clear()
        central?.stopScan()
        resumeID = previous
        closing = false
        candidates = [:]
        central = CBCentralManager(delegate: self, queue: .main)
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central === self.central else { return }
        if central.state == .unknown || central.state == .resetting { return }
        guard central.state == .poweredOn else {
            event?(.failed(central.state == .unauthorized
                ? "Bluetooth permission is off for Pendant Keeper. Turn it on in Settings › Pendant Keeper."
                : "Bluetooth is off or unavailable."))
            return
        }
        guard target == nil, !closing else { return }
        if let id = resumeID {
            for p in central.retrievePeripherals(withIdentifiers: [id]) { found(p) }
            if !candidates.isEmpty { return }
        }
        for p in central.retrieveConnectedPeripherals(withServices: [Self.service]) { found(p) }
        if target == nil { central.scanForPeripherals(withServices: [Self.service]) }
    }

    private func found(_ p: CBPeripheral) {
        guard target == nil, !closing, resumeID == nil || resumeID == p.identifier else { return }
        candidates[p.identifier] = p
        event?(.found(p.identifier, p.name ?? "Pendant"))
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard central === self.central else { return }
        found(peripheral)
    }

    func connect(_ id: UUID) {
        guard let p = candidates[id], let central else { event?(.failed("The selected Pendant is unavailable.")); return }
        central.stopScan()
        closing = false
        pending = []
        assembler = FragmentReassembler(allowUnindexedSingle: true)
        inboundBytes = 0
        target = p
        p.delegate = self
        central.connect(p)
    }

    func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) {
        guard central === self.central, !closing, target === p else { return }
        p.discoverServices([Self.service])
    }

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard !closing, target === p else { return }
        let services = (p.services ?? []).filter { $0.uuid == Self.service }
        guard error == nil, services.count == 1 else { event?(.failed("Pendant service discovery failed.")); return }
        p.discoverCharacteristics([Self.transmit, Self.receive], for: services[0])
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        guard !closing, target === p, s.uuid == Self.service else { return }
        let t = (s.characteristics ?? []).filter { $0.uuid == Self.transmit }
        let r = (s.characteristics ?? []).filter { $0.uuid == Self.receive }
        guard error == nil, t.count == 1, r.count == 1, t[0].properties.contains(.write),
              r[0].properties.contains(.notify) || r[0].properties.contains(.indicate) else {
            event?(.failed("The expected Pendant command and notification characteristics are unavailable.")); return
        }
        tx = t[0]
        rx = r[0]
        p.setNotifyValue(true, for: r[0])
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
        guard !closing, target === p, rx === c else { return }
        guard error == nil, c.isNotifying else { event?(.failed("Pendant notifications unavailable.")); return }
        event?(.ready)
    }

    func write(_ command: KeeperCommand) throws -> UInt32 {
        guard !closing, let p = target, p.state == .connected, let tx, rx?.isNotifying == true,
              index < UInt32.max, pending.count < 3 else { throw CoreError.conflict }
        let requestID = index
        let data = try command.packet(index: requestID)
        guard data.count <= p.maximumWriteValueLength(for: .withResponse) else { throw CoreError.limit }
        try KeeperWriteBoundary.send(data, index: requestID, peripheral: p, characteristic: tx)
        index += 1
        pending.append(command)
        return requestID
    }

    func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
        guard !closing, target === p, c === tx, !pending.isEmpty else { return }
        let command = pending.removeFirst()
        if let error { event?(.failed("Command \(command.rawValue) failed: \(error.localizedDescription)")); return }
        event?(.wrote(command))
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        guard !closing, target === p, c === rx else { return }
        guard error == nil, let bytes = c.value else { event?(.failed("Pendant notification failed.")); return }
        inboundBytes += bytes.count
        guard inboundBytes <= receiveLimit else { event?(.failed("Receive limit reached for this connection.")); return }
        do { if let message = try assembler.receive(bytes) { event?(.payload(message)) } }
        catch { event?(.failed("Invalid Pendant fragment (\(error)). \(Fragment.headerDescription(bytes))")) }
    }

    func disconnect() {
        central?.stopScan()
        closing = true
        if let p = target, p.state != .disconnected { central?.cancelPeripheralConnection(p) }
        else { clear(); event?(.disconnected) }
    }

    private func clear() {
        target = nil
        tx = nil
        rx = nil
        pending = []
        assembler = FragmentReassembler(allowUnindexedSingle: true)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        guard central === self.central, target === p else { return }
        clear()
        event?(.failed("Could not connect to the Pendant."))
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        guard central === self.central, target === p else { return }
        clear()
        event?(.disconnected)
    }
}
