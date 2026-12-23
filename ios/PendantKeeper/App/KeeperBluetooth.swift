import CoreBluetooth
import Foundation
import PendantCore

enum KeeperWriteBoundary {
    @MainActor
    static func send(_ packet: Data, index: UInt32, clockMilliseconds: UInt64? = nil, peripheral: CBPeripheral, characteristic: CBCharacteristic) throws {
        try send(packet, index: index, clockMilliseconds: clockMilliseconds) { allowedPacket in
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
    private var notificationsReady: Bool { rx?.isNotifying == true }
    private var assembler = FragmentReassembler(allowUnindexedSingle: true)
    // pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f proto/server.proto:140-150.
    // Seed the request IDs to reduce reuse across relaunches. UNVERIFIED across firmware.
    private var index = UInt32.random(in: 1...(UInt32.max / 2))
    private enum Pending { case command(KeeperCommand, UInt32), clock, storageFree }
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
    private var lookup = KeeperLookup.choose
    private(set) var searchState = KeeperSearchState.waitingForBluetooth
    var searchForeground = false {
        didSet {
            guard oldValue != searchForeground, case .nearbyOriginal = lookup,
                  let central, central.state == .poweredOn, !closing, event != nil,
                  target == nil, draining == nil else { return }
            // Background discovery requires a service filter. Keep the same search deadline.
            central.stopScan()
            scan(central)
        }
    }
    /// A sanity bound per connection. A full Pendant holds far less than this.
    private let receiveLimit = 2 * 1024 * 1024 * 1024

    private var watching: UUID?
    private var onConnection: ((UUID, KeeperStandbyLink) -> Void)?
    private var returnedAfterLoss = false
    private var fresh = false
    private var draining: CBPeripheral?
    private var restartingPending: UUID?
    private var restored: [UUID: CBPeripheral] = [:]
    /// The engine asked for no standing connection, and nothing has asked for one since.
    private var standbyReleased = false

    /// The Pendant card's battery and signal. Read-only GATT on the standard Battery Service and `readRSSI`:
    /// nothing here writes to the Pendant or uses the command channel (`write`, `KeeperCommand`, `CommandPolicy`).
    let link = PendantLinkStatus()
    private static let batteryService = CBUUID(string: PendantBattery.service)
    private static let batteryLevel = CBUUID(string: PendantBattery.level)
    /// Pendant-service discoveries asked for on this link and not yet answered.
    private var pendantDiscoveries = 0
    /// A battery-service discovery asked for on this link and not yet answered.
    private var batteryDiscovery = false
    private var batteryCharacteristic: CBCharacteristic?
    /// The battery service once found on this link, kept when the fence closed before its level was looked up.
    private var batteryServiceFound: CBService?
    /// The battery service or level is missing or failed on this link: not asked again until the link closes.
    private var batteryUnavailable = false

    override init() {
        super.init()
        link.request = { [weak self] due in self?.readLinkStatus(due) ?? .nothing }
    }

    // Recreate this manager during didFinishLaunching, including a headless restoration launch.
    func openForRestoration() {
        if central == nil {
            // Never restore an unfiltered foreground search into a later launch.
            if case .nearbyOriginal = lookup {
                central = CBCentralManager(delegate: self, queue: .main)
                return
            }
            central = CBCentralManager(delegate: self, queue: .main, options: [
                CBCentralManagerOptionRestoreIdentifierKey: "com.tinatsntx.pendantkeeper.central"
            ])
        }
    }

    var unavailable: String? { central.flatMap { KeeperRadioPower($0.state).problem } }

    func standby(_ id: UUID?, connected: @escaping (UUID, KeeperStandbyLink) -> Void) {
        guard let id else {
            standbyReleased = true
            // Afterwards, since an attempt also releases standby just before it asks for its own connection.
            Task { @MainActor [weak self] in self?.cancelUnwantedRestored() }
            if watching != nil || (event == nil && (target != nil || draining != nil || restartingPending != nil)) { retire() }
            return
        }
        standbyReleased = false
        if case .nearbyOriginal = lookup { retire() }
        onConnection = connected
        if watching == id { return }
        watching = id
        lookup = .saved(id)
        returnedAfterLoss = false
        fresh = false
        closing = false
        openForRestoration()
        locate()
    }

    func find(_ next: KeeperLookup, fresh: Bool) {
        // Fence off queued callbacks from the broader scan before reusing the radio for a chooser.
        if case .nearbyOriginal = lookup { retire() }
        let previous = next.cachedID
        // Promote a standing connection without issuing a second connect. Only retire
        // the central when an earlier link or drain is still live; recreating a restored
        // CBCentralManager on every clean sync churns CoreBluetooth unnecessarily.
        let promote = previous != nil && watching == previous
        if !promote && (target != nil || draining != nil || restartingPending != nil) {
            retire()
        } else if !promote {
            if let central, central.state == .poweredOn { central.stopScan() }
            candidates = [:]
            pending = []
            resetAssembler()
            inboundBytes = 0
        }
        standbyReleased = false
        watching = nil
        onConnection = nil
        self.fresh = fresh
        lookup = next
        searchState = .waitingForBluetooth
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
        cancelUnwantedRestored()
        locate()
    }

    /// iOS can restore a standing connection request after the engine released it, and would keep trying it. Only a
    /// request that is still pending, and only while no sync, cleanup or standby wants a connection. A restored link
    /// that is already connected is left alone.
    private func cancelUnwantedRestored() {
        guard standbyReleased, watching == nil, event == nil, let central, central.state == .poweredOn else { return }
        for (id, p) in restored where p.state == .connecting {
            restored[id] = nil
            central.cancelPeripheralConnection(p)
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central === self.central else { return }
        let power = KeeperRadioPower(central.state)
        guard power == .poweredOn else {
            if watching != nil {
                returnedAfterLoss = true
                clear()
            } else if !closing && event != nil {
                // restartingPending only remembers which recorder to request once powered on.
                let busy = target != nil || draining != nil
                if power.canWaitForSearch(lookup, connecting: busy) {
                    candidates = [:]
                    restored = [:]
                    searchState = .waitingForBluetooth
                    return
                }
                disconnect(reason: power.problem ?? "The iPhone’s Bluetooth service was interrupted.")
            }
            return
        }
        cancelUnwantedRestored()
        locate()
    }

    private func locate() {
        guard let central, central.state == .poweredOn, target == nil, draining == nil, !closing,
              watching != nil || event != nil else { return }
        if let id = lookup.cachedID {
            if let p = restored.removeValue(forKey: id) ?? central.retrievePeripherals(withIdentifiers: [id]).first {
                found(p)
                return
            }
        }
        for p in central.retrieveConnectedPeripherals(withServices: [Self.service]) { found(p) }
        if target == nil && draining == nil && !closing && central === self.central { scan(central) }
    }

    private func scan(_ central: CBCentralManager) {
        // An advertisement need not list every service. Only the original ID can reach
        // connect, and service/characteristic discovery still has to succeed before .ready.
        if searchState == .waitingForBluetooth { searchState = .scanning }
        let filtered = lookup.requiresAdvertisedService(foreground: searchForeground)
        central.scanForPeripherals(withServices: filtered ? [Self.service] : nil)
    }

    private func linkAction(_ p: CBPeripheral) -> KeeperLinkAction {
        let state: KeeperLinkState
        switch p.state {
        case .disconnected: state = .disconnected
        case .connecting: state = .connecting
        case .connected: state = .connected
        default: state = .disconnecting
        }
        return .decide(recorder: p.identifier, wanted: lookup.wanted, state: state, fresh: fresh)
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
        guard central === self.central, central.state == .poweredOn, !closing else { return }
        if case let .nearbyOriginal(id) = lookup, peripheral.identifier != id {
            searchState = .heardOtherSignal
            return
        }
        found(peripheral)
    }

    func connect(_ id: UUID) {
        // After a confirmed stop, Sync now can go straight to connect without another find.
        // Leave the temporary search manager behind before starting that background-capable link.
        if closing, case .nearbyOriginal = lookup {
            retire()
            lookup = .saved(id)
        }
        openForRestoration()
        guard let central else {
            event?(.failed("The selected Pendant is unavailable.")); return
        }
        if central.state == .unknown || central.state == .resetting {
            searchState = .waitingForBluetooth
            restartingPending = id
            lookup = .saved(id)
            closing = false
            return
        }
        guard central.state == .poweredOn,
              let p = candidates[id] ?? restored.removeValue(forKey: id) ?? central.retrievePeripherals(withIdentifiers: [id]).first else {
            event?(.failed("The selected Pendant is unavailable.")); return
        }
        candidates[id] = p
        searchState = .connecting
        central.stopScan()
        closing = false
        pending = []
        resetAssembler()
        inboundBytes = 0
        target = p
        p.delegate = self
        var action = linkAction(p)
        if restartingPending == id {
            restartingPending = nil
            if action == .restartPending { action = .connect }
        }
        switch action {
        case .adopt: linkConnected(p, adopted: true)
        case .awaitConnection: break // The restored/standing connect is already pending.
        case .connect:
            let options = watching == p.identifier ? [CBConnectPeripheralOptionEnableAutoReconnect: true] : nil
            central.connect(p, options: options)
        case .restartPending:
            // Cancelling a pending connect need not produce a disconnect callback.
            // A new central also fences off any late failure from the old request.
            retire()
            searchState = .waitingForBluetooth
            restartingPending = id
            lookup = .saved(id)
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
        link.linked()
        if watching == p.identifier {
            let returned = returnedAfterLoss
            returnedAfterLoss = false
            onConnection?(p.identifier, returned ? .returned : adopted ? .adopted : .connected)
        } else {
            // The physical link is up. Missing GATT readiness from here on is a real failure.
            event?(.linked)
            guard !closing, target === p else { return }
            pendantDiscoveries += 1
            p.discoverServices([Self.service])
        }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard !closing, target === p else { return }
        let services = (p.services ?? []).filter { $0.uuid == Self.service }
        // With no battery discovery outstanding this is the old check exactly (`PendantServiceDiscovery`).
        switch PendantServiceDiscovery.route(awaitingPendant: pendantDiscoveries > 0, awaitingBattery: batteryDiscovery,
                                             foundPendant: services.count == 1, failed: error != nil) {
        case .pendant:
            pendantDiscoveries -= 1
            p.discoverCharacteristics([Self.transmit, Self.receive], for: services[0])
        case .pendantFailed:
            pendantDiscoveries -= 1
            reportPairing(error)
            event?(.failed("Pendant service discovery failed." + errorSuffix(error)))
        case .battery:
            batteryDiscovery = false
            discoveredBattery(p, failed: error != nil)
        case .ignore:
            break
        }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        if s.uuid == Self.batteryService {
            discoveredBatteryLevel(p, in: s, failed: error != nil)
            return
        }
        guard !closing, target === p, s.uuid == Self.service else { return }
        let t = (s.characteristics ?? []).filter { $0.uuid == Self.transmit }
        let r = (s.characteristics ?? []).filter { $0.uuid == Self.receive }
        guard error == nil, t.count == 1, r.count == 1, t[0].properties.contains(.write),
              r[0].properties.contains(.notify) || r[0].properties.contains(.indicate) else {
            reportPairing(error)
            event?(.failed("The expected Pendant command and notification characteristics are unavailable." + errorSuffix(error))); return
        }
        tx = t[0]
        rx = r[0]
        if r[0].isNotifying { event?(.ready) }
        else { p.setNotifyValue(true, for: r[0]) }
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
        guard !closing, target === p, rx === c else { return }
        guard error == nil, c.isNotifying else {
            reportPairing(error)
            event?(.failed("Pendant notifications unavailable." + errorSuffix(error))); return
        }
        event?(.ready)
    }

    func writeClock(milliseconds: UInt64, register: (UInt32) -> Void) throws {
        guard !closing, let p = target, p.state == .connected, let tx, notificationsReady,
              index < UInt32.max, pending.count < 3 else { throw CoreError.conflict }
        let requestID = index
        let data = try KeeperWriteBoundary.clockPacket(milliseconds: milliseconds, index: requestID)
        guard data.count <= p.maximumWriteValueLength(for: .withResponse) else { throw CoreError.limit }
        try KeeperWriteBoundary.send(data, index: requestID, clockMilliseconds: milliseconds, peripheral: p, characteristic: tx)
        index += 1
        pending.append(.clock)
        register(requestID)
    }

    func write(_ command: KeeperCommand) throws -> UInt32 {
        guard !closing, let p = target, p.state == .connected, let tx, notificationsReady,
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

    @discardableResult func discardPartialMessages() -> [FragmentReassembler.Unfinished] {
        defer { closedPartials = [] }
        return closedPartials + assembler.discardUnfinished()
    }

    var unfinishedMessages: [FragmentReassembler.Unfinished] { closedPartials + assembler.unfinished }

    /// Open messages a closed link or a new connection dropped, kept until the engine is told of them.
    private var closedPartials: [FragmentReassembler.Unfinished] = []
    private func resetAssembler() {
        closedPartials += assembler.discardUnfinished()
        assembler = FragmentReassembler(allowUnindexedSingle: true)
    }

    /// Set while `.notified` is handled; the rest of that notification is then not delivered.
    private var currentNotificationConsumed = false
    func consumeCurrentNotification() { currentNotificationConsumed = true }

    func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
        guard !closing, target === p, c === tx, !pending.isEmpty else { return }
        let completed = pending.removeFirst()
        if let error {
            reportPairing(error)
            if case .clock = completed { event?(.clockWriteFailed) }
            else { event?(.failed("Pendant write failed: \(error.localizedDescription)")) }
            return
        }
        switch completed {
        case .clock: event?(.clockWritten)
        case .command(.status, let id): event?(.statusWritten(id))
        case .command(let command, _): event?(.wrote(command))
        case .storageFree: event?(.storageFreeWritten)
        }
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        // The battery level is a different characteristic from `rx`, so the Pendant's notifications never reach here.
        if c.uuid == Self.batteryLevel {
            guard !closing, target === p, c === batteryCharacteristic else { return }
            link.battery(error == nil ? c.value : nil)
            return
        }
        guard !closing, target === p, c === rx else { return }
        guard error == nil, let bytes = c.value else {
            reportPairing(error)
            event?(.failed("Pendant notification failed." + errorSuffix(error))); return
        }
        inboundBytes += bytes.count
        guard inboundBytes <= receiveLimit else { event?(.failed("Receive limit reached for this connection.")); return }
        // Counted before the reassembler sees it, so unfinished messages count too, and a consumed notification
        // never completes or poisons a group the engine is about to discard and report.
        currentNotificationConsumed = false
        event?(.notified(bytes.count))
        guard !closing, target === p, !currentNotificationConsumed else { currentNotificationConsumed = false; return }
        do {
            guard let message = try assembler.receive(bytes) else { return }
            if let id = statusRequest, let generation,
               (try? StorageFreeingStatus.matchesResponse(message, requestID: id)) == true {
                statusRequest = nil
                liveScope = nil
                if let storage = try? StorageState(payload: message),
                   let scope = try? PageScope(device: p.identifier.uuidString, session: storage.session, epoch: KeeperArchive.epoch),
                   ((try? StorageFreeingStatus(payload: message, scope: scope, connection: generation, requestID: id)) != nil
                    || (try? StorageFreeingStatus(backlogPayload: message, scope: scope, connection: generation, requestID: id)) != nil) {
                    liveScope = scope
                }
            }
            event?(.payload(message))
        }
        catch { event?(.invalidPayload(bytes, "Invalid Pendant fragment (\(error)). \(Fragment.headerDescription(bytes))")) }
    }

    func peripheral(_ p: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        guard !closing, target === p else { return }
        link.signal(error == nil ? RSSI.intValue : nil)
    }

    /// The link the card may read on, or nil: every battery and signal GATT operation, the follow-ups from
    /// callbacks included, passes this one fence for standby or a confirmed page stream.
    private func linkStatusPeripheral() -> CBPeripheral? {
        guard let p = target,
              PendantLinkFence.open(closing: closing, draining: draining != nil, standby: watching == p.identifier,
                                    engineAttempt: event != nil, unansweredWrites: pending.count,
                                    pendantDiscoveries: pendantDiscoveries, connected: p.state == .connected,
                                    access: link.readAccess(), recorder: p.identifier, generation: generation,
                                    subscribed: notificationsReady)
        else { return nil }
        return p
    }

    /// The card rate-limits and times out samples. Only service discovery must await its own callback
    /// even on timeout, since CoreBluetooth does not tag service-discovery replies with a request ID.
    private func readLinkStatus(_ due: PendantLinkSchedule.Due) -> PendantLinkSchedule.Due {
        guard let p = linkStatusPeripheral() else { return .nothing }
        var started = PendantLinkSchedule.Due.nothing
        if due.signal {
            p.readRSSI()
            started.signal = true
        }
        guard due.battery, !batteryUnavailable, !batteryDiscovery else { return started }
        if let level = batteryCharacteristic {
            p.readValue(for: level)
            started.battery = true
        } else if let service = batteryServiceFound ?? (p.services ?? []).first(where: { $0.uuid == Self.batteryService }) {
            batteryServiceFound = service
            p.discoverCharacteristics([Self.batteryLevel], for: service)
            started.battery = true
        } else {
            batteryDiscovery = true
            p.discoverServices([Self.batteryService])
            started.battery = true
        }
        return started
    }

    private func discoveredBattery(_ p: CBPeripheral, failed: Bool) {
        let service = failed ? nil : (p.services ?? []).first(where: { $0.uuid == Self.batteryService })
        guard linkStatusPeripheral() === p else {
            // Keep what was found, start nothing. The next allowed tick resumes from here.
            if let service { batteryServiceFound = service }
            return
        }
        guard let service else {
            batteryUnavailable = true
            link.battery(nil)
            return
        }
        batteryServiceFound = service
        p.discoverCharacteristics([Self.batteryLevel], for: service)
    }

    private func discoveredBatteryLevel(_ p: CBPeripheral, in s: CBService, failed: Bool) {
        guard !closing, target === p, s === batteryServiceFound else { return }
        let found = failed ? nil : (s.characteristics ?? []).first(where: { $0.uuid == Self.batteryLevel })
        let level = found?.properties.contains(.read) == true ? found : nil
        guard linkStatusPeripheral() === p else {
            // As above: keep the level for the next idle tick, read nothing now.
            if let level { batteryCharacteristic = level }
            return
        }
        guard let level else {
            batteryUnavailable = true
            link.battery(nil)
            return
        }
        batteryCharacteristic = level
        p.readValue(for: level)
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

    func retire() {
        closing = true
        lookup = .choose
        watching = nil
        onConnection = nil
        if let central, central.state == .poweredOn {
            central.stopScan()
            if let p = draining ?? target { central.cancelPeripheralConnection(p) }
        }
        draining = nil
        restartingPending = nil
        restored = [:]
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
        resetAssembler()
        pendantDiscoveries = 0
        batteryDiscovery = false
        batteryCharacteristic = nil
        batteryServiceFound = nil
        batteryUnavailable = false
        link.closed()
    }

    private func errorSuffix(_ error: Error?) -> String {
        guard let error else { return "" }
        let ns = error as NSError
        let domain = ns.domain == KeeperConnectFailure.coreBluetoothDomain ? "CBError" : ns.domain
        return " (\(domain) \(ns.code): \(ns.localizedDescription))"
    }

    private func disconnectDetail(_ error: Error?, reconnecting: Bool) -> String? {
        var parts: [String] = []
        if let error {
            let ns = error as NSError
            let domain = ns.domain == KeeperConnectFailure.coreBluetoothDomain ? "CBError" : ns.domain
            parts.append("\(domain) \(ns.code): \(ns.localizedDescription)")
        }
        if reconnecting { parts.append("system reconnecting") }
        return parts.isEmpty ? nil : parts.joined(separator: "; ")
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        lost(p, central: central, failed: true, error: error)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        lost(p, central: central, failed: false, error: error)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral,
                        timestamp: CFAbsoluteTime, isReconnecting: Bool, error: Error?) {
        lost(p, central: central, failed: false, error: error, reconnecting: isReconnecting)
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
        let wasClosing = closing
        clear()
        if watching == p.identifier && !wasClosing && central.state == .poweredOn {
            returnedAfterLoss = true
            target = p
            p.delegate = self
            if let problem = KeeperPairingProblem(error) {
                onConnection?(p.identifier, .pairingFailed(problem))
                // The engine may have released the standing connection, which already cancelled this link.
                guard central === self.central, watching == p.identifier, target === p else { return }
            }
            // Leave a pending connection in CoreBluetooth even when this process is suspended.
            if !reconnecting {
                var options: [String: Any] = [CBConnectPeripheralOptionEnableAutoReconnect: true]
                if failed { options[CBConnectPeripheralOptionStartDelayKey] = 5 }
                central.connect(p, options: options)
            }
        } else if reconnecting {
            let detail = disconnectDetail(error, reconnecting: true)
            // A promoted standby may still have system reconnect enabled. Fence off
            // that pending connection before the engine starts its fresh cleanup.
            central.cancelPeripheralConnection(p)
            retire()
            if !wasClosing { reportPairing(error) }
            event?(.disconnected(nil, detail: detail))
        } else if failed && !wasClosing {
            // Keep the reason: a connection timeout means the recorder never answered, which is not a fault.
            let reason = error.map { $0 as NSError }
            reportPairing(error)
            switch KeeperConnectFailure(domain: reason?.domain, code: reason?.code) {
            case .unreachable: event?(.unreachable("The Pendant didn’t answer the connection request."))
            case .problem:
                event?(.failed("Could not connect to the Pendant." + errorSuffix(error)))
            }
        } else {
            if !wasClosing { reportPairing(error) }
            event?(.disconnected(nil, detail: wasClosing ? nil : disconnectDetail(error, reconnecting: false)))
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
