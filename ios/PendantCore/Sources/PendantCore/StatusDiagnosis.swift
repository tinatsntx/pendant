import Foundation

/// One field that a status reply check refused, described by structure only.
public struct StatusFieldReport: Codable, Equatable, Sendable {
    /// Dotted field path inside the reply, such as "5.9.3" (status 5, field 9, member 3).
    public let path: String
    public let wireType: UInt64?
    /// The varint value, for wire type 0 only.
    public let value: UInt64?
    /// The byte length, for length-delimited and fixed-width fields.
    public let length: Int?
    /// Why it was refused: "duplicate", "unknown field", "out of range", "wrong wire type" or "unparseable".
    public let problem: String

    public init(path: String, wireType: UInt64?, value: UInt64?, length: Int?, problem: String) {
        self.path = path
        self.wireType = wireType
        self.value = value
        self.length = length
        self.problem = problem
    }

    init(path: String, field: Wire.Field?, problem: String) {
        self.init(path: path, wireType: field?.type, value: field?.type == 0 ? field?.value : nil,
                  length: field.flatMap { $0.type == 0 ? nil : $0.bytes?.count }, problem: problem)
    }

    var label: String {
        var parts = [problem]
        if let wireType { parts.append("wire type \(wireType)") }
        if let value { parts.append("value \(value)") }
        if let length { parts.append("length \(length)") }
        return "field \(path): " + parts.joined(separator: ", ")
    }
}

/// Which condition of `TrialStorageSnapshot.confirmsBatchStopped` decided a status reply.
public enum BatchStopDiagnosis: Equatable, Sendable {
    case confirmed
    /// The request ID Keeper sent was zero, which can never correlate.
    case noRequestID
    /// The reply itself is not a complete protobuf message.
    case malformedPayload
    case unexpectedTopLevelField(UInt64)
    case noStatusMessage
    case noResponseMessage
    /// `received` is nil when the response carried no request ID.
    case requestIDMismatch(expected: UInt32, received: UInt64?)
    case extraResponseField(UInt64)
    /// Status field 6 (sync mode) was present and not OFF (0). Only `downloadModes` (1–3) mean downloads are on;
    /// any other value is an unknown mode and is described as such, never as downloads on.
    case downloadsOn(mode: UInt64)
    /// An envelope field was duplicated, had the wrong wire type or could not be parsed.
    case malformedField(StatusFieldReport)
    /// The device-status schema check refused a field.
    case deviceStatusFieldRejected(StatusFieldReport)
    /// Sync mode was omitted and has_all_fields (status field 8) was not 1.
    case modeOmitted(hasAllFields: UInt64)
    case storageMissing
    case storageInvalid

    /// The sync modes that mean downloads are on: pendant-cli `PendantSyncMode` 1 BLE batch, 2 BLE realtime and
    /// 3 Wi-Fi (proto/server.proto:8-13 at the pinned revision). 0 is OFF; anything else is unknown.
    public static let downloadModes: ClosedRange<UInt64> = 1...3

    /// A stable identifier for logs.
    public var code: String {
        switch self {
        case .confirmed: "confirmed"
        case .noRequestID: "noRequestID"
        case .malformedPayload: "malformedPayload"
        case .unexpectedTopLevelField: "unexpectedTopLevelField"
        case .noStatusMessage: "noStatusMessage"
        case .noResponseMessage: "noResponseMessage"
        case .requestIDMismatch: "requestIDMismatch"
        case .extraResponseField: "extraResponseField"
        case let .downloadsOn(mode): Self.downloadModes.contains(mode) ? "downloadsOn" : "unknownMode"
        case .malformedField: "malformedField"
        case .deviceStatusFieldRejected: "deviceStatusFieldRejected"
        case .modeOmitted: "modeOmitted"
        case .storageMissing: "storageMissing"
        case .storageInvalid: "storageInvalid"
        }
    }

    /// One sentence for the owner, ending with a period.
    public var summary: String {
        switch self {
        case .confirmed: "Pendant confirmed downloads off."
        case .noRequestID: "Keeper had no request ID to match."
        case .malformedPayload: "The Pendant's reply could not be parsed."
        case let .unexpectedTopLevelField(number): "The Pendant's reply carried unexpected field \(number)."
        case .noStatusMessage: "The Pendant's reply had no device status."
        case .noResponseMessage: "The Pendant's reply had no response message."
        case let .requestIDMismatch(expected, received?): "The Pendant answered request \(received), not \(expected)."
        case let .requestIDMismatch(expected, nil): "The Pendant's reply had no request ID (expected \(expected))."
        case let .extraResponseField(number): "The Pendant's response carried unexpected field \(number)."
        case let .downloadsOn(mode):
            Self.downloadModes.contains(mode) ? "Pendant reported downloads on, mode \(mode)." : "Pendant reported an unknown mode \(mode)."
        case let .malformedField(report): "Pendant reply \(report.label)."
        case let .deviceStatusFieldRejected(report): "Pendant status \(report.label)."
        case let .modeOmitted(hasAllFields): "Pendant omitted the sync mode with has_all_fields = \(hasAllFields)."
        case .storageMissing: "Pendant omitted the storage status."
        case .storageInvalid: "Pendant storage status was invalid."
        }
    }
}

/// A structural description of a status reply: field numbers, wire types, varint values and byte lengths.
/// It never holds payload bytes. Only the status (5) and response (6) envelopes, and the status message's
/// declared nested messages, are expanded; any other length-delimited field is reported by length only.
public struct StatusPayloadDump: Codable, Equatable, Sendable {
    public struct Field: Codable, Equatable, Sendable {
        public let path: String
        public let wireType: UInt64
        public let value: UInt64?
        public let length: Int?
    }

    public let byteCount: Int
    /// The top-level message parsed completely.
    public let complete: Bool
    public let fields: [Field]
    /// Expanded fields whose contents did not parse completely.
    public let unparsed: [String]
    /// More than `fieldLimit` fields were present.
    public let truncated: Bool

    public static let fieldLimit = 128
    /// pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f proto/server.proto:250-259: the message-typed
    /// members of DeviceStatus, matching `validateDeviceStatus`.
    static let statusMessages: Set<UInt64> = [1, 2, 3, 5, 7, 9]

    public init(payload: Data) {
        var fields: [Field] = []
        var unparsed: [String] = []
        var truncated = false
        func add(_ field: Wire.Field, _ path: String) -> Bool {
            guard fields.count < Self.fieldLimit else { truncated = true; return false }
            fields.append(Field(path: path, wireType: field.type, value: field.type == 0 ? field.value : nil,
                                length: field.type == 0 ? nil : field.bytes?.count))
            return true
        }
        func expand(_ field: Wire.Field, _ path: String, into: (Wire.Field, String) -> Void) {
            guard field.type == 2, let bytes = field.bytes else { return }
            let parsed = Wire.prefix(bytes)
            if !parsed.complete { unparsed.append(path) }
            for member in parsed.fields { into(member, "\(path).\(member.number)") }
        }
        let top = Wire.prefix(payload)
        for field in top.fields {
            let path = String(field.number)
            guard add(field, path) else { break }
            switch field.number {
            case 5:
                expand(field, path) { member, memberPath in
                    guard add(member, memberPath) else { return }
                    if Self.statusMessages.contains(member.number) {
                        expand(member, memberPath) { inner, innerPath in _ = add(inner, innerPath) }
                    }
                }
            case 6:
                expand(field, path) { member, memberPath in _ = add(member, memberPath) }
            default: break
            }
        }
        byteCount = payload.count
        complete = top.complete
        self.fields = fields
        self.unparsed = unparsed
        self.truncated = truncated
    }

    /// A structural description of a BLE fragment packet that failed to parse. Only the recognized header varints
    /// (field 1 index, 2 sequence, 3 count) keep their values, as in `Fragment.headerDescription`. Every other field,
    /// including the payload (4) and any varint, is listed by number, wire type and length only, with no value.
    public init(fragment packet: Data) {
        var fields: [Field] = []
        var truncated = false
        let top = Wire.prefix(packet)
        for field in top.fields {
            guard fields.count < Self.fieldLimit else { truncated = true; break }
            let header = field.type == 0 && (1...3).contains(field.number)
            fields.append(Field(path: String(field.number), wireType: field.type, value: header ? field.value : nil,
                                length: field.type == 0 ? nil : field.bytes?.count))
        }
        byteCount = packet.count
        complete = top.complete
        self.fields = fields
        unparsed = []
        self.truncated = truncated
    }

    /// For example `5:len 12 {5.5:len 4 {5.5.1=7 5.5.5=20} 5.8=1} 6:len 2 {6.1=42}`.
    public var compact: String {
        var out: [String] = []
        var open: [String] = []
        func closeUntil(_ path: String) {
            while let last = open.last, !path.hasPrefix(last + ".") { out[out.count - 1] += "}"; open.removeLast() }
        }
        for field in fields {
            closeUntil(field.path)
            if let value = field.value {
                out.append("\(field.path)=\(value)")
            } else if field.wireType == 0 {
                out.append("\(field.path):varint")
            } else {
                let width = field.wireType == 2 ? "len" : "wire\(field.wireType) len"
                let opens = fields.contains { $0.path.hasPrefix(field.path + ".") }
                out.append("\(field.path):\(width) \(field.length ?? 0)" + (opens ? " {" : ""))
                if opens { open.append(field.path) }
            }
        }
        closeUntil("")
        var text = out.joined(separator: " ").replacingOccurrences(of: "{ ", with: "{")
        if !complete { text += " (incomplete)" }
        if !unparsed.isEmpty { text += " (unparsed \(unparsed.joined(separator: ",")))" }
        if truncated { text += " (truncated)" }
        return "\(byteCount) bytes: " + text
    }
}
