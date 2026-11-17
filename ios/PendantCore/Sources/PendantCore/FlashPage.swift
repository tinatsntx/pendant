import Foundation

public enum PageClassification: String, Codable, Sendable {
    case audio, noAudio, malformed, suspectedEncrypted, unverified
}

/// Raw is the complete StorageBuffer envelope, including every undecoded field.
/// Frames can be salvaged from an unsafe page; classification alone controls eligibility.
public struct FlashPage {
    public let raw: Data
    public private(set) var index: UInt32?
    public private(set) var session: UInt32?
    public private(set) var timestampMilliseconds: UInt64?
    public private(set) var frames: [Data] = []
    public private(set) var classification: PageClassification = .malformed

    public init(storageBuffer raw: Data) {
        self.raw = raw
        do {
            let fields = try Wire.fields(raw)
            // omi@fab07e226686d94f8ae506f5f83c64de947f53b6
            // app/ios/Runner/Limitless/LimitlessProtocol.swift:212-270.
            // pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f proto/server.proto:281-288.
            guard let i = try Wire.unique(fields, 5)?.value, i <= UInt32.max,
                  let s = try Wire.unique(fields, 2)?.value, s <= UInt32.max else { return }
            index = UInt32(i)
            session = UInt32(s)
            guard let pageField = try Wire.unique(fields, 6), pageField.type == 2,
                  let page = pageField.bytes, !page.isEmpty else { return }
            let result = Wire.prefix(page)
            timestampMilliseconds = try Wire.unique(result.fields, 1)?.value
            var unknown = !result.complete || fields.contains {
                !(1...7).contains($0.number) || ($0.number == 6 ? $0.type != 2 : $0.type != 0)
            } || Set(fields.map(\.number)).count != fields.count
            if result.fields.filter({ $0.number == 2 }).count > 1 { unknown = true }
            if let error = try Wire.unique(fields, 7), error.value != 0 { unknown = true }
            var encrypted = false
            var failed = false
            // pendant-cli at the revision above, proto/flash_page.proto:59-64:
            // page fields 1 timestamp, 2 uptime, 3 repeated chunk.
            for field in result.fields {
                if field.number == 1 || field.number == 2 {
                    if field.type != 0 { unknown = true }
                    continue
                }
                guard field.number == 3, field.type == 2, let bytes = field.bytes else { unknown = true; continue }
                let chunk = Wire.prefix(bytes)
                if !chunk.complete { failed = true }
                if chunk.fields.isEmpty || chunk.fields.filter({ $0.number == 1 }).count > 1 ||
                    chunk.fields.filter({ $0.number == 2 }).count > 1 { unknown = true }
                // Same proto/flash_page.proto:42-56: chunk field 1 offset; 2 audio; 3...13 status.
                for member in chunk.fields {
                    if member.number == 1 && member.type == 0 { continue }
                    guard member.number == 2, member.type == 2, let audio = member.bytes else { unknown = true; continue }
                    let audioFields = Wire.prefix(audio)
                    if !audioFields.complete { failed = true }
                    // Same proto/flash_page.proto:24-39, encrypted payload is field 13.
                    if audioFields.fields.contains(where: { $0.number == 13 }) { encrypted = true }
                    let salvaged = Self.extract(audio, depth: 0)
                    frames.append(contentsOf: salvaged.frames)
                    // UNVERIFIED: Omi's recursive TOC heuristic (same pinned Swift file:396-426)
                    // disagrees with pendant-cli's field 4/5 schema. Heuristic output is salvage
                    // only. ACK eligibility requires the narrow, explicit single-packet schema.
                    let candidates = audioFields.fields.filter { $0.number == 4 || $0.number == 5 }
                    let count = try Wire.unique(audioFields.fields, 11)?.value
                    let known = audioFields.fields.allSatisfy {
                        (($0.number == 4 || $0.number == 5) && $0.type == 2) || ($0.number == 11 && $0.type == 0)
                    }
                    if !known || candidates.count != 1 || count != 1 || !salvaged.complete { unknown = true }
                    if let packet = candidates.first?.bytes, Self.isTwentyMillisecondPacket(packet),
                       salvaged.frames != [packet] { unknown = true }
                    else if candidates.first?.bytes.map(Self.isTwentyMillisecondPacket) != true { unknown = true }
                    if salvaged.frames.isEmpty { failed = true }
                }
            }
            if encrypted || (frames.isEmpty && Self.looksEncrypted(page)) { classification = .suspectedEncrypted }
            else if !result.complete || failed { classification = .malformed }
            else if frames.isEmpty { classification = unknown ? .unverified : .noAudio }
            else { classification = unknown || timestampMilliseconds == nil ? .unverified : .audio }
        } catch { classification = .malformed }
    }

    /// PendantMessage storage field 2. The original envelope is returned intact.
    // omi@fab07e226686d94f8ae506f5f83c64de947f53b6
    // app/ios/Runner/Limitless/LimitlessProtocol.swift:183-210.
    public static func storageBuffers(in payload: Data) throws -> [Data] {
        try Wire.fields(payload).filter { $0.number == 2 && $0.type == 2 }.compactMap(\.bytes)
    }

    private static func extract(_ data: Data, depth: Int) -> (frames: [Data], complete: Bool) {
        guard depth < 8 else { return ([], false) }
        let parsed = Wire.prefix(data)
        var complete = parsed.complete
        var frames: [Data] = []
        for field in parsed.fields where field.type == 2 {
            guard let value = field.bytes else { continue }
            // omi at the pinned revision above, LimitlessProtocol.swift:408-426.
            if (10...200).contains(value.count), let toc = value.first,
               [0xb8, 0x78, 0xf8, 0xb0, 0x70, 0xf0].contains(toc) { frames.append(value) }
            else if value.count > 10 {
                let nested = extract(value, depth: depth + 1)
                frames.append(contentsOf: nested.frames)
                complete = complete && nested.complete
            } else { complete = false }
        }
        return (frames, complete)
    }

    // UNVERIFIED: a TOC match is not a successful libopus decode. Until a decoder is
    // approved, M0 reports structural eligibility only and has no ACK byte encoder.
    // RFC 6716 section 3.1, and Omi's pinned TOC heuristic at :425-426.
    static func isTwentyMillisecondPacket(_ packet: Data) -> Bool {
        guard (10...200).contains(packet.count), let toc = packet.first else { return false }
        return [0xb8, 0x78, 0xf8].contains(toc)
    }

    private static func looksEncrypted(_ data: Data) -> Bool {
        guard data.count >= 128 else { return false }
        var bins = [Int](repeating: 0, count: 256)
        for byte in data { bins[Int(byte)] += 1 }
        let entropy = bins.filter { $0 > 0 }.reduce(0.0) {
            let p = Double($1) / Double(data.count)
            return $0 - p * log2(p)
        }
        // UNVERIFIED conservative classifier; never used as evidence that data is plaintext.
        return entropy > 6.5
    }
}

public struct StorageState: Equatable {
    public let oldest: UInt32
    public let newest: UInt32
    public let session: UInt32
    public let freePages: UInt64
    public let totalPages: UInt64

    public init(payload: Data) throws {
        // Omi's fixture nests fields 4/5/5 (LimitlessProtocol.swift:429-502 at
        // fab07e226686d94f8ae506f5f83c64de947f53b6). pendant-cli's schema has
        // top-level field 5 (proto/server.proto:124-136 at 5e0eace94042096a74944861cc4d60060cd3aa8f).
        // UNVERIFIED: these disagree. Parsing supports both; a caller must not infer
        // a device's starting boundary from an unapproved hardware observation in M0.
        let top = try Wire.fields(payload)
        let bytes: Data
        if let direct = try Wire.unique(top, 5)?.bytes {
            guard let nested = try Wire.unique(Wire.fields(direct), 5)?.bytes else { throw CoreError.malformed }
            bytes = nested
        } else {
            guard let outer = try Wire.unique(top, 4)?.bytes,
                  let inner = try Wire.unique(Wire.fields(outer), 5)?.bytes,
                  let storage = try Wire.unique(Wire.fields(inner), 5)?.bytes else { throw CoreError.malformed }
            bytes = storage
        }
        let fields = try Wire.fields(bytes)
        guard fields.count == 5 else { throw CoreError.malformed }
        var values: [UInt64] = []
        for n: UInt64 in 1...5 {
            guard let value = try Wire.unique(fields, n)?.value else { throw CoreError.malformed }
            values.append(value)
        }
        guard values[0] <= UInt32.max, values[1] <= UInt32.max, values[2] <= UInt32.max,
              values[3] <= values[4] else { throw CoreError.malformed }
        oldest = UInt32(values[0]); newest = UInt32(values[1]); session = UInt32(values[2])
        freePages = values[3]; totalPages = values[4]
    }
}
