#if canImport(CoreBluetooth) && !SWIFT_PACKAGE
import CoreBluetooth
import Foundation
import PendantCore

extension KeeperWriteBoundary {
    /// Call on the radio's serial delegate actor with its current session, connection
    /// generation, peripheral and TX characteristic. The token never leaves this call.
    @MainActor
    static func send(_ token: AckBoundary.Token, scope: PageScope, connection: UUID, index: UInt32,
                     peripheral: CBPeripheral, characteristic: CBCharacteristic) throws {
        guard scope.device == peripheral.identifier.uuidString, peripheral.state == .connected,
              characteristic.service?.peripheral === peripheral, characteristic.uuid == KeeperBluetooth.transmit,
              characteristic.service?.uuid == KeeperBluetooth.service, characteristic.properties.contains(.write)
        else { throw StorageFreeingError.wrongConnection }
        try send(token, scope: scope, connection: connection, index: index) { packet in
            guard packet.count <= peripheral.maximumWriteValueLength(for: .withResponse) else { throw CoreError.limit }
            peripheral.writeValue(packet, for: characteristic, type: .withResponse)
        }
    }
}
#endif
