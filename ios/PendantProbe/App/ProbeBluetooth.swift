import Foundation

#if targetEnvironment(simulator) || os(Linux)
@MainActor
final class ProbeBluetooth: ProbeRadio {
    var onEvent: ((ProbeRadioEvent) -> Void)?

    func start() { onEvent?(.failure("Bluetooth is disabled in the simulator build.")) }
    func connectedCandidates() -> [ProbeCandidate] { [] }
    func scan() {}
    func stopScan() {}
    func connect(to id: UUID) {}
    func disconnect() {}
    func shutdown() {}
}
#else
import CoreBluetooth

@MainActor
final class ProbeBluetooth: NSObject, ProbeRadio, @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    var onEvent: ((ProbeRadioEvent) -> Void)?

    private let pendantService = CBUUID(string: ProbeGATT.pendantService)
    private var central: CBCentralManager?
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var active: CBPeripheral?
    private var disconnectCallback = DisconnectCallback()
    private var isDisconnecting: Bool { disconnectCallback.isDisconnecting }
    private var hasBeenReady = false
    private var receivedServices = false
    private var metadata = ProbeMetadata()
    private var pendingReads: [(ProbeGATT.Reading, CBService)] = []
    private var currentRead: (ProbeGATT.Reading, CBService)?
    private var currentCharacteristic: CBCharacteristic?

    func start() {
        central = CBCentralManager(delegate: self, queue: .main, options: [
            CBCentralManagerOptionShowPowerAlertKey: false
        ])
    }

    func connectedCandidates() -> [ProbeCandidate] {
        guard let central, central.state == .poweredOn else { return [] }
        return central.retrieveConnectedPeripherals(withServices: [pendantService]).map { peripheral in
            peripherals[peripheral.identifier] = peripheral
            return ProbeCandidate(id: peripheral.identifier, name: peripheral.name,
                                  route: .alreadyConnected, advertisement: nil)
        }
    }

    func scan() {
        central?.scanForPeripherals(withServices: [pendantService], options: nil)
    }

    func stopScan() { central?.stopScan() }

    func connect(to id: UUID) {
        guard let central, central.state == .poweredOn, let peripheral = peripherals[id] else {
            onEvent?(.failure("The selected peripheral is unavailable."))
            return
        }
        active = peripheral
        peripheral.delegate = self
        central.connect(peripheral, options: nil)
    }

    func disconnect() {
        disconnectCallback.isDisconnecting = true
        guard let active else {
            onEvent?(.disconnected(error: nil))
            return
        }
        // A disconnect callback may already be queued for this peripheral.
        guard active.state != .disconnected else { return }
        central?.cancelPeripheralConnection(active)
    }

    func shutdown() {
        stopScan()
        if let active {
            active.delegate = nil
            if !isDisconnecting, active.state != .disconnected {
                central?.cancelPeripheralConnection(active)
            }
        }
        central?.delegate = nil
        central = nil
        active = nil
        peripherals.removeAll()
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            hasBeenReady = true
            onEvent?(.ready)
        case .unknown where !hasBeenReady, .resetting where !hasBeenReady:
            break
        case .unauthorized:
            onEvent?(.failure("Bluetooth access was denied."))
        case .poweredOff:
            onEvent?(.failure("Bluetooth is off."))
        case .unsupported:
            onEvent?(.failure("Bluetooth LE is unavailable."))
        default:
            onEvent?(.failure("Bluetooth became unavailable."))
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let isConnectable = (advertisementData[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue
        guard isConnectable != false else { return }
        let serviceData = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data] ?? [:]
        let advertisement = ProbeAdvertisement(
            localName: advertisementData[CBAdvertisementDataLocalNameKey] as? String,
            serviceUUIDs: uuidStrings(advertisementData[CBAdvertisementDataServiceUUIDsKey]),
            overflowServiceUUIDs: uuidStrings(advertisementData[CBAdvertisementDataOverflowServiceUUIDsKey]),
            solicitedServiceUUIDs: uuidStrings(advertisementData[CBAdvertisementDataSolicitedServiceUUIDsKey]),
            manufacturerDataHex: (advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data).map(hex),
            serviceDataHex: Dictionary(uniqueKeysWithValues: serviceData.map { ($0.key.uuidString, hex($0.value)) }),
            transmitPower: (advertisementData[CBAdvertisementDataTxPowerLevelKey] as? NSNumber)?.intValue,
            isConnectable: isConnectable,
            rssi: RSSI.intValue
        )
        peripherals[peripheral.identifier] = peripheral
        onEvent?(.discovered(ProbeCandidate(id: peripheral.identifier, name: peripheral.name ?? advertisement.localName,
                                            route: .advertisement, advertisement: advertisement)))
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard active === peripheral else { return }
        guard !isDisconnecting else {
            central.cancelPeripheralConnection(peripheral)
            return
        }
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard active === peripheral else { return }
        peripheral.delegate = nil
        active = nil
        if isDisconnecting {
            onEvent?(.disconnected(error: nil))
        } else {
            onEvent?(.failure(error?.localizedDescription ?? "The selected peripheral could not connect."))
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard active === peripheral else { return }
        onEvent?(disconnectCallback.event(for: error))
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard active === peripheral, !isDisconnecting, !receivedServices else { return }
        receivedServices = true
        if let error {
            onEvent?(.failure(error.localizedDescription))
            return
        }
        let services = peripheral.services ?? []
        metadata.services = Array(Set(services.map { $0.uuid.uuidString })).sorted()
        guard metadata.hasPendantService else {
            onEvent?(.readsFinished(metadata))
            return
        }
        pendingReads = Self.planMetadataReads(in: services, metadata: &metadata) { service, uuid in
            service.uuid == CBUUID(string: uuid)
        }
        readNext(on: peripheral)
    }

    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        guard active === peripheral, !isDisconnecting else { return }
        onEvent?(.failure("The peripheral services changed during the probe."))
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard active === peripheral, !isDisconnecting, let (reading, expected) = currentRead,
              service === expected, currentCharacteristic == nil else { return }
        if let error {
            onEvent?(.failure("\(reading.label) characteristic discovery failed. \(error.localizedDescription)"))
            return
        }
        let matches = (service.characteristics ?? []).filter { $0.uuid == CBUUID(string: reading.characteristic) }
        guard matches.count == 1, let characteristic = matches.first, characteristic.properties.contains(.read) else {
            metadata.notes.append("\(reading.label) characteristic was absent, ambiguous, or unreadable.")
            readNext(on: peripheral)
            return
        }
        currentCharacteristic = characteristic
        peripheral.readValue(for: characteristic)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard active === peripheral, !isDisconnecting, characteristic === currentCharacteristic,
              let (reading, _) = currentRead else { return }
        if let error {
            onEvent?(.failure("\(reading.label) read failed. \(error.localizedDescription)"))
            return
        }
        reading.record(characteristic.value, in: &metadata)
        readNext(on: peripheral)
    }

    private func readNext(on peripheral: CBPeripheral) {
        currentCharacteristic = nil
        guard !pendingReads.isEmpty else {
            currentRead = nil
            onEvent?(.readsFinished(metadata))
            return
        }
        onEvent?(.readProgress(metadata))
        let (reading, service) = pendingReads.removeFirst()
        currentRead = (reading, service)
        peripheral.discoverCharacteristics([CBUUID(string: reading.characteristic)], for: service)
    }

    private func uuidStrings(_ value: Any?) -> [String] {
        (value as? [CBUUID] ?? []).map(\.uuidString).sorted()
    }

    private func hex(_ bytes: Data) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}
#endif

extension ProbeBluetooth {
    struct DisconnectCallback {
        var isDisconnecting = false

        func event(for error: Error?) -> ProbeRadioEvent {
            // The terminal callback confirms the local disconnect even when it carries an error.
            .disconnected(error: error?.localizedDescription)
        }
    }

    static func planMetadataReads<Service>(in services: [Service], metadata: inout ProbeMetadata,
                                           matchesService: (Service, String) -> Bool) -> [(ProbeGATT.Reading, Service)] {
        var reads: [(ProbeGATT.Reading, Service)] = []
        for reading in ProbeGATT.Reading.allCases {
            let matches = services.filter { matchesService($0, reading.service) }
            if matches.count == 1, let service = matches.first {
                reads.append((reading, service))
            } else {
                metadata.notes.append("\(reading.label) service was \(matches.isEmpty ? "absent" : "ambiguous").")
            }
        }
        return reads
    }
}
