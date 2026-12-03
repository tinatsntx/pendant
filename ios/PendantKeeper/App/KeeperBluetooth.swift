import CoreBluetooth
import Foundation
import PendantCore

enum KeeperWriteBoundary {
    @MainActor
    static func send(_ packet: Data, index: UInt32, peripheral: CBPeripheral, characteristic: CBCharacteristic) throws {
        try send(packet, index: index) { allowedPacket in
            peripheral.writeValue(allowedPacket, for: characteristic, type: .withResponse)
        }
    }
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
    private enum Pending { case command(KeeperCommand, UInt32), storageFree }
    private var pending: [Pending] = []
    private var generation: UUID?
    private var liveScope: PageScope?
    private var statusRequest: UInt32?

    func beginGeneration(_ generation: UUID) {
        self.generation = generation
        liveScope = nil
        statusRequest = nil
    }
    private var inboundBytes = 0
    private var closing = false
    private var resumeID: UUID?
    /// A sanity bound per connection. A full Pendant holds far less than this.
    private let receiveLimit = 2 * 1024 * 1024 * 1024

    private var watching: UUID?
    private var onConnection: ((UUID, KeeperStandbyLink) -> Void)?
    /// When a standing connect may start, from the engine's saved record of a refused connect's retry.
    private var start: () -> KeeperStandbyStart = { .now }
    /// The standing connect is down because a refusal came before its retry.
    private var held = false
    /// An attempt promoted a standing connect that waits for a refused connect's retry. It restarts that request.
    private var restartDelayed: UUID?
    private var returnedAfterLoss = false
    private var fresh = false
    private var draining: CBPeripheral?
    private var restartingPending: UUID?
    private var restored: [UUID: CBPeripheral] = [:]

    // Recreate this manager during didFinishLaunching, including a headless restoration launch.
    func openForRestoration() {
        if central == nil {
            central = CBCentralManager(delegate: self, queue: .main, options: [
                CBCentralManagerOptionRestoreIdentifierKey: "com.tinatsntx.pendantkeeper.central"
            ])
        }
    }

    var unavailable: String? { central.flatMap { KeeperRadioPower($0.state).problem } }

    func standby(_ id: UUID?, start: @escaping () -> KeeperStandbyStart,
                 connected: @escaping (UUID, KeeperStandbyLink) -> Void) {
        guard let id else {
            if watching != nil || (event == nil && central != nil) { retire() }
            return
        }
        onConnection = connected
        self.start = start
        if watching == id {
            // Re-arming keeps a pending request. A held one is reissued once its retry has passed, whichever path
            // observes that first, and needs no background time.
            if held { locate() }
            return
        }
        watching = id
        resumeID = id
        returnedAfterLoss = false
        fresh = false
        closing = false
        held = false
        openForRestoration()
        locate()
    }

    func find(previous: UUID?, fresh: Bool) {
        // Promote a standing connection without issuing a second connect. Start other
        // searches with a new delegate generation so late callbacks cannot enter the session.
        let promote = previous != nil && watching == previous
        if !promote && (target != nil || closing || !candidates.isEmpty) { retire() }
        // A promoted standing connect that still waits for a refused connect's retry would hold this attempt.
        restartDelayed = promote && start() != .now ? previous : nil
        watching = nil
        onConnection = nil
        held = false
        self.fresh = fresh
        resumeID = previous
        closing = false
        openForRestoration()
        if promote, let p = target {
            target = nil
            found(p)
        } else { locate() }
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        guard central === self.central else { return }
        for p in dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? [] {
            restored[p.identifier] = p
        }
        // willRestoreState can precede poweredOn. Identity and the durable batch gate
        // are supplied by the engine before any restored peripheral is used.
        locate()
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central === self.central else { return }
        guard central.state == .poweredOn else {
            if watching != nil {
                returnedAfterLoss = true
                clear()
            } else if !closing && event != nil {
                disconnect(reason: central.state == .unauthorized ? KeeperRadioPower.permissionOff : KeeperRadioPower.off)
            }
            return
        }
        locate()
    }

    private func locate() {
        guard let central, central.state == .poweredOn, target == nil, draining == nil, !closing,
              watching != nil || event != nil else { return }
        // Power-on, restoration and re-arming all arrive here. None starts a refused standing connect early: a
        // connect issued below waits for the retry, and a held one stays down until it.
        if watching != nil {
            held = start() == .held
            if held { return }
        }
        if let id = resumeID {
            if let p = restored.removeValue(forKey: id) ?? central.retrievePeripherals(withIdentifiers: [id]).first {
                found(p)
                return
            }
        }
        for p in central.retrieveConnectedPeripherals(withServices: [Self.service]) { found(p) }
        if target == nil && draining == nil { central.scanForPeripherals(withServices: [Self.service]) }
    }

    private func linkAction(_ p: CBPeripheral) -> KeeperLinkAction {
        let state: KeeperLinkState
        switch p.state {
        case .disconnected: state = .disconnected
        case .connecting: state = .connecting
        case .connected: state = .connected
        default: state = .disconnecting
        }
        return .decide(recorder: p.identifier, wanted: resumeID, state: state, fresh: fresh)
    }

    private func found(_ p: CBPeripheral) {
        guard target == nil, draining == nil, !closing, linkAction(p) != .ignore else { return }
        candidates[p.identifier] = p
        if restartingPending == p.identifier || watching == p.identifier {
            connect(p.identifier)
        } else {
            event?(.found(p.identifier, p.name ?? "Pendant"))
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard central === self.central else { return }
        found(peripheral)
    }

    func connect(_ id: UUID) {
        guard let p = candidates[id], let central, central.state == .poweredOn else {
            event?(.failed("The selected Pendant is unavailable.")); return
        }
        central.stopScan()
        closing = false
        pending = []
        assembler = FragmentReassembler(allowUnindexedSingle: true)
        inboundBytes = 0
        target = p
        p.delegate = self
        let restarting = restartingPending == id
        if restarting { restartingPending = nil }
        let action = linkAction(p).adjusted(restarting: restarting, delayedStandby: restartDelayed == id)
        restartDelayed = nil
        switch action {
        case .adopt: linkConnected(p, adopted: true)
        case .awaitConnection: break // The restored/standing connect is already pending.
        case .connect:
            central.connect(p, options: watching == p.identifier ? standingOptions(delay: nil) : nil)
        case .restartPending:
            // Cancelling a pending connect need not produce a disconnect callback.
            // A new central also fences off any late failure from the old request.
            retire()
            restartingPending = id
            resumeID = id
            closing = false
            openForRestoration()
        case .drain:
            // Drain only after this recorder has been selected. Merely displaying
            // candidates for an unidentified recovery gate must not cancel any link.
            draining = p
            central.cancelPeripheralConnection(p)
        case .ignore: event?(.failed("The selected Pendant does not match the saved recorder."))
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) {
        guard central === self.central, !closing, draining == nil, target === p else { return }
        linkConnected(p, adopted: false)
    }

    /// `adopted` is a link that was already connected when Keeper asked for it.
    private func linkConnected(_ p: CBPeripheral, adopted: Bool) {
        if watching == p.identifier {
            let returned = returnedAfterLoss
            returnedAfterLoss = false
            onConnection?(p.identifier, returned ? .returned : adopted ? .adopted : .connected)
        } else {
            // The physical link is up. Missing GATT readiness from here on is a real failure.
            event?(.linked)
            guard !closing, target === p else { return }
            p.discoverServices([Self.service])
        }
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
        if r[0].isNotifying { event?(.ready) }
        else { p.setNotifyValue(true, for: r[0]) }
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
        pending.append(.command(command, requestID))
        liveScope = nil
        statusRequest = command == .status ? requestID : nil
        return requestID
    }

    func writeStorageFree(_ token: AckBoundary.Token) throws {
        guard !closing, let p = target, p.state == .connected, let tx, rx?.isNotifying == true,
              let scope = liveScope, let generation, pending.isEmpty, index < UInt32.max else {
            throw StorageFreeingError.wrongConnection
        }
        try KeeperWriteBoundary.send(token, scope: scope, connection: generation, index: index,
                                     peripheral: p, characteristic: tx)
        index += 1
        liveScope = nil
        pending.append(.storageFree)
    }

    func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
        guard !closing, target === p, c === tx, !pending.isEmpty else { return }
        let completed = pending.removeFirst()
        if let error { event?(.failed("Pendant write failed: \(error.localizedDescription)")); return }
        switch completed {
        case .command(.status, let id): event?(.statusWritten(id))
        case .command(let command, _): event?(.wrote(command))
        case .storageFree: event?(.storageFreeWritten)
        }
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        guard !closing, target === p, c === rx else { return }
        guard error == nil, let bytes = c.value else { event?(.failed("Pendant notification failed.")); return }
        inboundBytes += bytes.count
        guard inboundBytes <= receiveLimit else { event?(.failed("Receive limit reached for this connection.")); return }
        do {
            guard let message = try assembler.receive(bytes) else { return }
            if let id = statusRequest, let generation,
               (try? StorageFreeingStatus.matchesResponse(message, requestID: id)) == true {
                statusRequest = nil
                liveScope = nil
                if let storage = try? StorageState(payload: message),
                   let scope = try? PageScope(device: p.identifier.uuidString, session: storage.session, epoch: KeeperArchive.epoch),
                   (try? StorageFreeingStatus(payload: message, scope: scope, connection: generation, requestID: id)) != nil {
                    liveScope = scope
                }
            }
            event?(.payload(message))
        }
        catch { event?(.invalidPayload(bytes, "Invalid Pendant fragment (\(error)). \(Fragment.headerDescription(bytes))")) }
    }

    func disconnect() {
        disconnect(reason: nil)
    }

    private func disconnect(reason: String?) {
        restartingPending = nil
        generation = nil
        liveScope = nil
        statusRequest = nil
        closing = true
        let poweredOn = central?.state == .poweredOn
        if poweredOn { central?.stopScan() }
        closeLink(poweredOn: poweredOn, connecting: target?.state == .connecting, connected: target?.state == .connected,
                  reason: reason, cancelRequest: {
            if let target { central?.cancelPeripheralConnection(target) }
        }, clear: clear)
    }

    /// Leave a pending connection in CoreBluetooth even when this process is suspended. While a refused
    /// connect's retry is pending, the system itself must not start it before the retry.
    private func standingOptions(delay: Double?) -> [String: Any] {
        var options: [String: Any] = [CBConnectPeripheralOptionEnableAutoReconnect: true]
        if let delay = start().startDelay(delay) { options[CBConnectPeripheralOptionStartDelayKey] = delay }
        return options
    }

    func retire() {
        closing = true
        watching = nil
        onConnection = nil
        restartDelayed = nil
        if let central, central.state == .poweredOn {
            central.stopScan()
            if let p = draining ?? target { central.cancelPeripheralConnection(p) }
        }
        draining = nil
        restartingPending = nil
        restored = [:]
        held = false
        central?.delegate = nil
        clear()
        candidates = [:]
        central = nil
    }

    private func clear() {
        generation = nil
        liveScope = nil
        statusRequest = nil
        target?.delegate = nil
        target = nil
        tx = nil
        rx = nil
        pending = []
        assembler = FragmentReassembler(allowUnindexedSingle: true)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        lost(p, central: central, failed: true, error: error)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        lost(p, central: central, failed: false)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral,
                        timestamp: CFAbsoluteTime, isReconnecting: Bool, error: Error?) {
        lost(p, central: central, failed: false, reconnecting: isReconnecting)
    }

    private func lost(_ p: CBPeripheral, central: CBCentralManager, failed: Bool, error: Error? = nil,
                      reconnecting: Bool = false) {
        guard central === self.central else { return }
        if draining === p {
            draining = nil
            clear()
            if closing { event?(.disconnected(nil)) }
            else { connect(p.identifier) }
            return
        }
        guard target === p else { return }
        clear()
        let reason = error.map { $0 as NSError }
        if watching == p.identifier && !closing && central.state == .poweredOn {
            returnedAfterLoss = true
            switch KeeperStandbyLoss.decide(failed: failed, reconnecting: reconnecting, domain: reason?.domain,
                                            code: reason?.code, detail: reason?.localizedDescription) {
            case .awaitSystem:
                target = p
                p.delegate = self
            case .reconnect(let delay):
                target = p
                p.delegate = self
                central.connect(p, options: standingOptions(delay: delay))
            case .report(let detail):
                // A pairing or encryption fault would fail again at once. The engine records it and its retry in
                // this callback, which may also re-arm or retire standby.
                onConnection?(p.identifier, .failed(detail))
                guard watching == p.identifier, target == nil, !closing, central === self.central,
                      central.state == .poweredOn else { return }
                if let wait = start().reissueAfterRefusal {
                    // Reissued at once, but the system starts it only at the retry. That pending request, not this
                    // process, wakes Keeper when the recorder answers it.
                    target = p
                    p.delegate = self
                    central.connect(p, options: standingOptions(delay: wait))
                } else {
                    // Refused again before its retry, so the system did not wait. Down until the retry.
                    held = true
                }
            }
        } else if reconnecting {
            // A promoted standby may still have system reconnect enabled. Fence off
            // that pending connection before the engine starts its fresh cleanup.
            central.cancelPeripheralConnection(p)
            retire()
            event?(.disconnected(nil))
        } else if failed && !closing {
            // Keep the reason: a connection timeout means the recorder never answered, which is not a fault.
            switch KeeperConnectFailure(domain: reason?.domain, code: reason?.code) {
            case .unreachable: event?(.unreachable("The Pendant didn’t answer the connection request."))
            case .problem: event?(.failed(KeeperConnectFailure.message(reason?.localizedDescription)))
            }
        } else {
            event?(.disconnected(nil))
        }
    }
}

extension KeeperRadioPower {
    init(_ state: CBManagerState) {
        switch state {
        case .poweredOn: self = .poweredOn
        case .poweredOff: self = .poweredOff
        case .unauthorized: self = .unauthorized
        case .unsupported: self = .unsupported
        case .resetting: self = .resetting
        case .unknown: self = .unknown
        @unknown default: self = .unknown
        }
    }
}
