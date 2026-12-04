import Foundation

public enum CoreError: Error, Equatable {
    case malformed, overflow, limit, conflict, invalidScope, unsafePath
    case corruptLedger, storageFailure, archiveBusy, unsupportedAudio
}

/// A bounded protobuf wire subset, without a generated schema or external dependency.
enum Wire {
    struct Field: Equatable {
        let number: UInt64
        let value: UInt64?
        let bytes: Data?
        let type: UInt64
    }

    static func varint(_ value: UInt64) -> Data {
        var v = value
        var result = Data()
        repeat {
            let byte = UInt8(v & 0x7f)
            v >>= 7
            result.append(byte | (v == 0 ? 0 : 0x80))
        } while v != 0
        return result
    }

    static func readVarint(_ data: Data, _ offset: inout Int) throws -> UInt64 {
        var value: UInt64 = 0
        for n in 0..<10 {
            guard offset < data.count else { throw CoreError.malformed }
            let byte = data[data.startIndex + offset]
            offset += 1
            guard n != 9 || byte <= 1 else { throw CoreError.overflow }
            value |= UInt64(byte & 0x7f) << (n * 7)
            if byte & 0x80 == 0 {
                guard n == 0 || byte != 0 else { throw CoreError.malformed }
                return value
            }
        }
        throw CoreError.overflow
    }

    static func integer(_ field: UInt64, _ value: UInt64) -> Data {
        varint(field << 3) + varint(value)
    }

    static func bytes(_ field: UInt64, _ value: Data) -> Data {
        varint((field << 3) | 2) + varint(UInt64(value.count)) + value
    }

    /// A partially parsed prefix is useful for salvage, but never implies ACK eligibility.
    static func prefix(_ data: Data) -> (fields: [Field], complete: Bool) {
        guard data.count <= 4 * 1024 * 1024 else { return ([], false) }
        var fields: [Field] = []
        var offset = 0
        do {
            while offset < data.count {
                guard fields.count < 65_536 else { throw CoreError.limit }
                let tag = try readVarint(data, &offset)
                let number = tag >> 3
                let type = tag & 7
                guard number > 0, number <= 0x1fff_ffff else { throw CoreError.malformed }
                switch type {
                case 0:
                    fields.append(Field(number: number, value: try readVarint(data, &offset), bytes: nil, type: type))
                case 1, 2, 5:
                    let count: Int
                    if type == 2 {
                        let length = try readVarint(data, &offset)
                        guard length <= UInt64(data.count - offset) else { throw CoreError.malformed }
                        count = Int(length)
                    } else { count = type == 1 ? 8 : 4 }
                    guard count <= data.count - offset else { throw CoreError.malformed }
                    let start = data.startIndex + offset
                    fields.append(Field(number: number, value: nil, bytes: Data(data[start..<start + count]), type: type))
                    offset += count
                default: throw CoreError.malformed
                }
            }
            return (fields, true)
        } catch { return (fields, false) }
    }

    static func fields(_ data: Data) throws -> [Field] {
        let parsed = prefix(data)
        guard parsed.complete else { throw CoreError.malformed }
        return parsed.fields
    }

    static func unique(_ fields: [Field], _ number: UInt64) throws -> Field? {
        let matches = fields.filter { $0.number == number }
        guard matches.count <= 1 else { throw CoreError.conflict }
        return matches.first
    }

    static func scalar(_ fields: [Field], _ number: UInt64, default fallback: UInt64) throws -> UInt64 {
        guard let field = try unique(fields, number) else { return fallback }
        guard let value = field.value else { throw CoreError.malformed }
        return value
    }

    static func message(_ fields: [Field], _ number: UInt64) throws -> Data? {
        guard let field = try unique(fields, number) else { return nil }
        guard field.type == 2 else { throw CoreError.malformed }
        return field.bytes
    }
}

public struct Fragment: Equatable {
    public let index: UInt32
    public let sequence: Int
    public let count: Int
    public let payload: Data

    // pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f
    // src/pendant_client/ble.py:14-25 (uint32 index; fields 1,2,3,4; zero-based sequence).
    /// Structural diagnostics only. Never include payload bytes or unknown scalar values.
    public static func headerDescription(_ packet: Data) -> String {
        let parsed = Wire.prefix(packet)
        let fields = parsed.fields.prefix(12).map { field in
            if (1...3).contains(field.number), let value = field.value { return "\(field.number)=\(value)" }
            return "\(field.number)/wire\(field.type)/len\(field.bytes?.count ?? 0)"
        }
        return "\(packet.count) bytes, complete=\(parsed.complete), header [\(fields.joined(separator: ","))]"
    }

    public init(packet: Data) throws {
        try self.init(packet: packet, allowUnindexedSingle: false)
    }

    fileprivate init(packet: Data, allowUnindexedSingle: Bool) throws {
        let fields = try Wire.fields(packet)
        // Both pinned readers default an absent sequence to zero (Omi:135-156,
        // pendant-cli:190-204). An explicit field still needs a varint.
        let sequence = try Wire.scalar(fields, 2, default: 0)
        guard fields.allSatisfy({ [1, 2, 3, 4].contains($0.number) }),
              let count = try Wire.unique(fields, 3)?.value, count > 0, count <= 256,
              sequence < count,
              let payloadField = try Wire.unique(fields, 4), payloadField.type == 2,
              let payload = payloadField.bytes, payload.count <= 65_536 else { throw CoreError.malformed }
        // The physical Pendant also sends stand-alone proto3 envelopes with the
        // default message index omitted. They require no fragment-group identity.
        let index = try Wire.unique(fields, 1)
        if let index, let number = index.value, number <= UInt32.max {
            self.index = UInt32(number)
        } else if index == nil, allowUnindexedSingle, count == 1 {
            // UNVERIFIED across firmware. M3 observed omitted zero IDs only on standalone replies.
            self.index = 0
        } else { throw CoreError.malformed }
        self.sequence = Int(sequence)
        self.count = Int(count)
        self.payload = payload
    }
}

/// One instance per explicitly scoped connection/epoch. Reset on a new connection.
public struct FragmentReassembler {
    private struct Group { let count: Int; var pieces: [Int: Data] = [:]; var size = 0 }
    private var groups: [UInt32: Group] = [:]
    private var poisoned: Set<UInt32> = []
    private let allowUnindexedSingle: Bool
    public init(allowUnindexedSingle: Bool = false) { self.allowUnindexedSingle = allowUnindexedSingle }

    public mutating func receive(_ packet: Data) throws -> Data? {
        let fragment = try Fragment(packet: packet, allowUnindexedSingle: allowUnindexedSingle)
        // A standalone packet with the default ID is independent of multipart groups.
        if allowUnindexedSingle, fragment.index == 0, fragment.count == 1 { return fragment.payload }
        guard !poisoned.contains(fragment.index) else { throw CoreError.conflict }
        if groups[fragment.index] == nil {
            guard groups.count < 64 else { throw CoreError.limit }
            groups[fragment.index] = Group(count: fragment.count)
        }
        var group = groups[fragment.index]!
        if group.count != fragment.count ||
            (group.pieces[fragment.sequence] != nil && group.pieces[fragment.sequence] != fragment.payload) {
            groups.removeValue(forKey: fragment.index)
            guard poisoned.count < 64 else { throw CoreError.limit }
            poisoned.insert(fragment.index)
            throw CoreError.conflict
        }
        if group.pieces[fragment.sequence] == nil {
            guard group.size + fragment.payload.count <= 4 * 1024 * 1024 else { throw CoreError.limit }
            group.pieces[fragment.sequence] = fragment.payload
            group.size += fragment.payload.count
        }
        groups[fragment.index] = group
        // pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f ble.py:218-230.
        guard group.pieces.count == group.count else { return nil }
        groups.removeValue(forKey: fragment.index)
        return (0..<group.count).reduce(into: Data()) { $0.append(group.pieces[$1]!) }
    }

    /// An unfinished multipart message that `discardUnfinished` dropped. Structural only: no payload bytes.
    public struct Unfinished: Equatable, Sendable {
        public let index: UInt32
        public let received: Int
        public let count: Int
        public let bytes: Int
        /// Page indices named in the contiguous leading pieces (`FlashPage.leadingPageIndices`). Empty when the
        /// first piece is missing or names none. For describing what was dropped, never for verification.
        public let pageIndices: [UInt32]
    }

    /// Every group still waiting for pieces, without changing anything.
    public var unfinished: [Unfinished] {
        groups.keys.sorted().map { index -> Unfinished in
            let group = groups[index]!
            var leading = Data()
            var next = 0
            while let piece = group.pieces[next] { leading.append(piece); next += 1 }
            return Unfinished(index: index, received: group.pieces.count, count: group.count, bytes: group.size,
                              pageIndices: FlashPage.leadingPageIndices(in: leading))
        }
    }

    /// Drops every unfinished group, and forgets poisoned group IDs, exactly as a new reassembler would, and reports
    /// each dropped group so the caller can treat it as unexamined data.
    public mutating func discardUnfinished() -> [Unfinished] {
        let report = unfinished
        groups = [:]
        poisoned = []
        return report
    }
}
