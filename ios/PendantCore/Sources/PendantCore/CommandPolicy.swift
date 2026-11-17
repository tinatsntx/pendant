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
        // Same pinned file:86-96. Single-fragment TX; RequestData field 30.
        let payload = command + Wire.bytes(30, Wire.integer(1, requestID) + Wire.integer(2, 0))
        return Wire.integer(1, UInt64(messageIndex)) + Wire.integer(2, 0) + Wire.integer(3, 1) + Wire.bytes(4, payload)
    }

    // Same pinned file:117-122 identifies cumulative msg 7. No encoder exists in M0.
    // Removing this compile-time prohibition requires the separately approved M4 change.
    @available(*, unavailable, message: "ACK encoding is compiled out until approved Milestone 4")
    public static func ack(_ token: AckBoundary.Token, messageIndex: UInt32, requestID: UInt64) -> Data {
        fatalError("Unavailable in this milestone")
    }
}
