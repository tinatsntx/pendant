import Foundation

/// Encoding only: this package has no transport and never sends commands.
public enum CommandPolicy {
    case setTime(milliseconds: UInt64)
    case getStatus
    case downloadPages(batch: Bool, realtime: Bool)

    public func encode(messageIndex: UInt32, requestID: UInt64) throws -> Data {
        guard requestID > 0, requestID <= Int64.max else { throw CoreError.malformed }
        let command: Data
        // omi@fab07e226686d94f8ae506f5f83c64de947f53b6
        // app/ios/Runner/Limitless/LimitlessProtocol.swift:99-114,125-130.
        switch self {
        case .setTime(let milliseconds):
            guard milliseconds <= Int64.max else { throw CoreError.overflow }
            command = Wire.bytes(6, Wire.integer(1, milliseconds))
        case .getStatus: command = Wire.bytes(21, Data())
        case .downloadPages(let batch, let realtime):
            guard !(batch && realtime) else { throw CoreError.malformed }
            command = Wire.bytes(8, Wire.integer(1, batch ? 1 : 0) + Wire.integer(2, realtime ? 1 : 0))
        }
        return Self.envelope(command, index: messageIndex, request: requestID)
    }

    private static func envelope(_ command: Data, index: UInt32, request: UInt64) -> Data {
        // Same pinned file:86-96. Single-fragment TX; RequestData field 30.
        let payload = command + Wire.bytes(30, Wire.integer(1, request) + Wire.integer(2, 0))
        return Wire.integer(1, UInt64(index)) + Wire.integer(2, 0) + Wire.integer(3, 1) + Wire.bytes(4, payload)
    }

    /// Submit synchronously while Archive holds its writer lock. The radio owner supplies
    /// the live scope and connection generation. An attempted submission spends the grant.
    @_spi(KeeperStorageFreeing)
    public static func ack(_ token: AckBoundary.Token, scope: PageScope, connection: UUID,
                           index: UInt32, transmit: (Data) throws -> Void) throws {
        try token.consume(scope: scope, connection: connection)
        guard index > 0 else { throw CoreError.invalidScope }
        // omi@fab07e226686d94f8ae506f5f83c64de947f53b6 LimitlessProtocol.swift:117-122.
        // pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f proto/server.proto:72-74,161-171.
        let command = Wire.bytes(7, Wire.integer(1, UInt64(token.upTo)))
        try transmit(envelope(command, index: index, request: UInt64(index)))
    }
}
