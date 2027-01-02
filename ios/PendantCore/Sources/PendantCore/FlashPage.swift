import Foundation

public enum PageClassification: String, Codable, Sendable {
    case audio, noAudio, malformed, suspectedEncrypted, unverified
}

/// Raw is the complete StorageBuffer envelope, including every undecoded field.
/// Frames come only from audio records that pass validation: from the packet fields (4, 5), and, in a record with no
/// recording-boundary flag, also from the sample fields Omi reads (see `salvageSources`). They can be salvaged from an
/// otherwise unsafe page; classification alone controls eligibility.
public struct FlashPage {
    /// Bump whenever a change to this parser can change a page's classification, frames, index, session or timestamp.
    /// Derived caches built from parsed pages (such as PendantAudio's recording index) key on it and rebuild.
    /// 1: every earlier parser, including 1e49a56 and e10bb85 (caches from before the revision was recorded).
    /// 2: PR #15 round 4. Wire types (now including reserved field 6) are validated before salvage, boundary records
    ///    salvage only fields 4/5, and flagless records keep Omi's sample-field salvage.
    public static let interpretationRevision = 2

    public let raw: Data
    public private(set) var flashPageBytes: Data?
    public private(set) var index: UInt32?
    public private(set) var session: UInt32?
    public private(set) var timestampMilliseconds: UInt64?
    public private(set) var frames: [Data] = []
    public private(set) var classification: PageClassification = .malformed
    /// A structurally valid encrypted audio field was found. High entropy alone never sets this.
    /// This is diagnostic only. A malformed page still takes precedence over any valid siblings.
    public private(set) var hasEncryptedAudioRecord = false
    /// Recording-boundary flags carried by a chunk's audio record. They mark where a recording
    /// starts or stops inside an otherwise ordinary page and carry no audio of their own.
    public private(set) var didStartRecording = false
    public private(set) var didStopRecording = false

    public init(storageBuffer raw: Data) {
        self.init(storageBuffer: raw, allowImplicitZeroIndex: false)
    }

    /// Trial playback accepts proto3's omitted index zero. The archive's ACK checks use the strict initializer.
    public static func trialPage(storageBuffer raw: Data) -> FlashPage {
        FlashPage(storageBuffer: raw, allowImplicitZeroIndex: true)
    }

    private init(storageBuffer raw: Data, allowImplicitZeroIndex: Bool) {
        self.raw = raw
        do {
            let fields = try Wire.fields(raw)
            // omi@fab07e226686d94f8ae506f5f83c64de947f53b6
            // app/ios/Runner/Limitless/LimitlessProtocol.swift:212-270.
            // pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f proto/server.proto:268-276.
            // StorageBuffer session and index are signed int32. Both must be nonnegative.
            let i = try Self.trialIndex(in: fields, allowImplicitZero: allowImplicitZeroIndex)
            let s = try Self.trialIdentifier(2, in: fields)
            index = i
            session = s
            guard let pageField = try Wire.unique(fields, 6), pageField.type == 2,
                  let page = pageField.bytes, !page.isEmpty else { return }
            flashPageBytes = page
            let result = Wire.prefix(page)
            timestampMilliseconds = try Wire.unique(result.fields, 1)?.value
            var unknown = !result.complete || !Self.hasKnownEnvelopeShape(fields)
            if result.fields.filter({ $0.number == 2 }).count > 1 { unknown = true }
            if let error = try Wire.unique(fields, 7), error.value != 0 { unknown = true }
            // A structural parse failure: truncated wire data, a declared audio field with another wire type, an invalid
            // boundary flag or encrypted record, or an audio record that yields no packet from fields 4/5 where the
            // schema expects one (see `carriesNoPacketByDesign`). Once recorded it decides
            // the result; no later encryption or entropy classification can replace it.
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
                    // Every record is validated before any frame is taken from it. A truncated record, or a declared
                    // PendantAudioData field with another wire type, makes the page malformed, and nothing in that
                    // record is salvaged.
                    guard audioFields.complete, audioFields.fields.allSatisfy(Self.hasDeclaredWireType) else {
                        failed = true
                        continue
                    }
                    // pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f proto/flash_page.proto:23-46.
                    // PendantAudioData declares codec_beamforming_data (4) and the recording-boundary bools
                    // did_start_recording (8) and did_stop_recording (9) as independent fields, so one record may
                    // hold packets and a flag. The "at most one optional field" rule (:42) is about the enclosing
                    // Chunk, not about PendantAudioData.
                    // Flags are checked before any packet salvage. Each flag appears at most once, as varint 0 or 1.
                    // A duplicate or another value makes the page malformed, with or without packets beside it, and
                    // the record's packets are not salvaged.
                    let flags = audioFields.fields.filter { $0.number == 8 || $0.number == 9 }
                    if !flags.isEmpty {
                        guard Self.areRecordingBoundaryFlags(flags) else {
                            failed = true
                            continue
                        }
                        for flag in flags where flag.value == 1 {
                            if flag.number == 8 { didStartRecording = true }
                            if flag.number == 9 { didStopRecording = true }
                        }
                        // A boundary is not a missing packet. Real pages put it in a record of its own beside
                        // ordinary packets, as the first or last chunk of a recording.
                        // UNVERIFIED for ACK: a boundary keeps its page out of the narrow `.audio` schema, whether
                        // or not its record also holds packets.
                        unknown = true
                        if flags.count == audioFields.fields.count { continue }
                    }
                    let content = audioFields.fields.filter { $0.number != 8 && $0.number != 9 }
                    // Same proto/flash_page.proto:14-20 and :38, encrypted payload is field 13, an EncryptedBytes
                    // message. Its structure is checked before the record or page can count as encrypted: a field 13
                    // that is repeated or doesn't frame as EncryptedBytes makes the page malformed, whatever its other
                    // records hold, and the record's packets are not salvaged.
                    let encryptedFields = content.filter { $0.number == 13 }
                    let encryptedRecord = !encryptedFields.isEmpty
                    if encryptedRecord {
                        guard encryptedFields.count == 1, let payload = encryptedFields[0].bytes,
                              Self.isEncryptedBytes(payload) else {
                            failed = true
                            continue
                        }
                        hasEncryptedAudioRecord = true
                    }
                    // Frames are salvaged from the packet fields 4 and 5, and in a record with no boundary flag also
                    // from Omi's sample fields (see `salvageSources`). A boundary record's PCM never yields a frame,
                    // even when its bytes start like an Opus TOC.
                    // UNVERIFIED: Omi's recursive TOC heuristic (same pinned Swift file:396-426) disagrees with
                    // pendant-cli's field 4/5 schema. Heuristic output is salvage only.
                    // ACK eligibility requires the narrow, explicit single-packet schema.
                    let candidates = content.filter { $0.number == 4 || $0.number == 5 }
                    let salvaged = Self.salvage(Self.salvageSources(content, boundary: !flags.isEmpty), depth: 0)
                    // An encrypted record is expected to yield no plaintext packet, and so are the other packet-free
                    // shapes the schema allows. Any other record must yield one from a packet field, or the page is
                    // malformed. The decision is made before any of the record's frames are kept.
                    if salvaged.frames.isEmpty && !encryptedRecord
                        && !Self.carriesNoPacketByDesign(content, boundary: !flags.isEmpty) {
                        failed = true
                        continue
                    }
                    // A record that declares a packet field must yield a frame from that field itself. Frames
                    // salvaged from Omi's sample fields never stand in for a broken packet beside them.
                    if !candidates.isEmpty && !encryptedRecord && Self.salvage(candidates, depth: 0).frames.isEmpty {
                        failed = true
                        continue
                    }
                    frames.append(contentsOf: salvaged.frames)
                    let count = try Wire.unique(content, 11)?.value
                    let known = content.allSatisfy { $0.number == 4 || $0.number == 5 || $0.number == 11 }
                    if !known || candidates.count != 1 || count != 1 || !salvaged.complete { unknown = true }
                    if let packet = candidates.first?.bytes, Self.isTwentyMillisecondPacket(packet),
                       salvaged.frames != [packet] { unknown = true }
                    else if candidates.first?.bytes.map(Self.isTwentyMillisecondPacket) != true { unknown = true }
                }
            }
            // A recorded structural failure takes precedence over the encryption and entropy heuristics below.
            if !result.complete || failed { classification = .malformed }
            else if hasEncryptedAudioRecord || (frames.isEmpty && Self.looksEncrypted(page)) { classification = .suspectedEncrypted }
            else if frames.isEmpty { classification = unknown ? .unverified : .noAudio }
            else { classification = unknown || timestampMilliseconds == nil ? .unverified : .audio }
        } catch { classification = .malformed }
    }

    /// PendantMessage storage field 2. The original envelope is returned intact.
    // omi@fab07e226686d94f8ae506f5f83c64de947f53b6
    // app/ios/Runner/Limitless/LimitlessProtocol.swift:183-210.
    public static func storageBuffers(in payload: Data) throws -> [Data] {
        let parsed = storageBufferPrefix(in: payload)
        guard parsed.complete else { throw CoreError.malformed }
        return parsed.buffers
    }

    /// Complete envelopes before a malformed outer field are still available for capture.
    public static func storageBufferPrefix(in payload: Data) -> (buffers: [Data], complete: Bool) {
        let parsed = Wire.prefix(payload)
        return (parsed.fields.filter { $0.number == 2 && $0.type == 2 }.compactMap(\.bytes), parsed.complete)
    }

    /// Inspect only the envelope identity before routing a batch frame. Do not parse historical flash content.
    public static func trialIndex(of buffer: Data) throws -> UInt32 {
        // Use the parsed prefix only for evidence routing. Verification requires the full envelope.
        let parsed = Wire.prefix(buffer)
        return try trialIndex(in: parsed.fields, allowImplicitZero: parsed.complete)
    }

    /// Candidates from the same parsed prefix, solely for routing unverified evidence.
    public static func trialIndexCandidates(of buffer: Data) -> [UInt32] {
        Wire.prefix(buffer).fields.compactMap { field in
            guard field.number == 5, let value = field.value, value <= UInt64(Int32.max) else { return nil }
            return UInt32(value)
        }
    }

    public static func trialSession(of buffer: Data) throws -> UInt32 {
        try trialIdentifier(2, in: Wire.fields(buffer))
    }

    private static func trialIndex(in fields: [Wire.Field], allowImplicitZero: Bool) throws -> UInt32 {
        // pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f proto/server.proto:268-276.
        // Proto3 omits a default int32 index. Require a recognizable, complete buffer to infer zero.
        if allowImplicitZero, try Wire.unique(fields, 5) == nil, hasKnownEnvelopeShape(fields),
           try Wire.message(fields, 6)?.isEmpty == false {
            _ = try trialIdentifier(2, in: fields)
            return 0
        }
        return try trialIdentifier(5, in: fields)
    }

    /// A PendantAudioData record whose content, once valid boundary flags are set aside, holds no Opus packet by
    /// design. pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f proto/flash_page.proto:24-40 declares PCM
    /// sample fields (1, 2, 3, 7, bytes) and int32 descriptors (codec_type 10, degree_of_arrival 12) beside the
    /// packet fields 4 and 5. Two shapes qualify, each with every field at most once and of its declared wire type:
    /// - PCM samples with no boundary flag, optionally with descriptors.
    /// - A boundary record whose other content is descriptors only, such as a stop flag beside codec_type.
    /// A record holding a packet field (4, 5), num_frames (11), reserved field 6 or an unknown field still must yield
    /// a packet, and so must a lone descriptor with no samples and no flag. A declared field with another wire type
    /// was already rejected: its record makes the page malformed before this check.
    /// A flag and PCM samples in one record: the pinned schema declares them as independent fields, but no observed
    /// page holds both. Strict reading: such a record must yield a packet, so without one the page is malformed and
    /// preserved as evidence.
    /// UNVERIFIED for ACK: neither shape is strict `.audio`; the record's page is at best `.unverified`.
    private static func carriesNoPacketByDesign(_ content: [Wire.Field], boundary: Bool) -> Bool {
        let samples: Set<UInt64> = [1, 2, 3, 7]
        let descriptors: Set<UInt64> = [10, 12]
        guard !content.isEmpty, Set(content.map(\.number)).count == content.count, content.allSatisfy({ field in
            (samples.contains(field.number) && field.type == 2) || (descriptors.contains(field.number) && field.type == 0)
        }) else { return false }
        let hasSamples = content.contains { samples.contains($0.number) }
        return boundary ? !hasSamples : hasSamples
    }

    /// pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f proto/flash_page.proto:14-20: EncryptedBytes holds nonce
    /// (1), ciphertext (2) and authentication_tag (3) as bytes, each at most once, and packet_offsets (4) as repeated
    /// int32, plain or packed. The message must parse completely, hold a non-empty ciphertext and nothing else.
    /// Structure only: this says nothing about whether the payload decrypts.
    private static func isEncryptedBytes(_ data: Data) -> Bool {
        let parsed = Wire.prefix(data)
        guard parsed.complete else { return false }
        var seen = Set<UInt64>()
        var ciphertext = false
        for field in parsed.fields {
            switch field.number {
            case 1, 2, 3:
                guard field.type == 2, seen.insert(field.number).inserted else { return false }
                if field.number == 2 { ciphertext = field.bytes?.isEmpty == false }
            case 4:
                if field.type == 0 { continue }
                guard field.type == 2, let packed = field.bytes, isPackedVarints(packed) else { return false }
            default: return false
            }
        }
        return ciphertext
    }

    private static func isPackedVarints(_ data: Data) -> Bool {
        var offset = 0
        while offset < data.count {
            guard (try? Wire.readVarint(data, &offset)) != nil else { return false }
        }
        return true
    }

    /// Fields 8 and 9 of one record: each at most once, each a bool varint (0 or 1).
    private static func areRecordingBoundaryFlags(_ flags: [Wire.Field]) -> Bool {
        Set(flags.map(\.number)).count == flags.count && flags.allSatisfy {
            ($0.number == 8 || $0.number == 9) && $0.type == 0 && ($0.value ?? 2) <= 1
        }
    }

    /// Keep the existing pending-file comparison limited to the fully specified status schemas.
    var isStrictDeviceStatus: Bool {
        classification == .unverified && hasOnlyDeviceRecords(allowDiagnostics: false)
    }

    /// Only usable with the original envelope observed in a complete batch. An entropy
    /// warning is not an audio marker. Never use the display-only packetlessLayout here.
    @_spi(KeeperStorageFreeing)
    public var isReplayDevicePage: Bool {
        (classification == .unverified || classification == .suspectedEncrypted)
            && hasOnlyDeviceRecords(allowDiagnostics: true)
    }

    /// Require a complete page whose every chunk positively identifies one device
    /// record. Reject even an empty audio field, an extra record or an unknown tag.
    /// pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f proto/flash_page.proto:39-78,
    /// shared.proto:64-111 and server.proto:268-275.
    private func hasOnlyDeviceRecords(allowDiagnostics: Bool) -> Bool {
        guard frames.isEmpty, !hasEncryptedAudioRecord,
              let envelope = try? Wire.fields(raw), Self.hasKnownEnvelopeShape(envelope),
              (try? Wire.scalar(envelope, 7, default: 0)) == 0,
              let ingest = try? Wire.scalar(envelope, 1, default: 0), ingest == 0 || ingest == 2,
              let body = flashPageBytes, let fields = try? Wire.fields(body),
              let timestampMilliseconds, timestampMilliseconds > 0,
              fields.filter({ $0.number == 2 }).count <= 1 else { return false }
        var found = false
        for field in fields {
            if (field.number == 1 || field.number == 2) && field.type == 0 { continue }
            guard field.number == 3, field.type == 2, let bytes = field.bytes,
                  let chunk = try? Wire.fields(bytes),
                  let offset = try? Wire.scalar(chunk, 1, default: 0),
                  Int32(exactly: Int64(bitPattern: offset)) != nil else { return false }
            let statuses = chunk.filter { $0.number != 1 }
            guard statuses.count == 1, let status = statuses.first, status.type == 2,
                  let payload = status.bytes, let members = try? Wire.fields(payload),
                  !members.isEmpty else { return false }
            if let schema = Self.statusSchemas[status.number] {
                guard Set(members.map(\.number)).count == members.count,
                      members.allSatisfy({ $0.number <= schema.count && schema[Int($0.number) - 1].accepts($0) })
                else { return false }
            } else {
                guard allowDiagnostics, Self.isDeviceDiagnostic(status.number, members: members) else { return false }
            }
            found = true
        }
        return found
    }

    /// The primary schema only names these five messages. Accept a narrow subset
    /// of the layouts in sdelcore/pendant-cli@1c7165976d1113707f5b73550510ee5ddfd6a89b
    /// proto/pendant.proto:229-272,295-316. No unknown members or opaque data.
    /// This is additional evidence for a byte-matched batch, never a local shortcut.
    private static func isDeviceDiagnostic(_ tag: UInt64, members: [Wire.Field]) -> Bool {
        if tag == 8 { // Repeated IMU readings, each containing only fixed32 axes.
            return members.allSatisfy { reading in
                guard reading.number == 1, reading.type == 2, let bytes = reading.bytes, let axes = try? Wire.fields(bytes),
                      !axes.isEmpty, Set(axes.map(\.number)).count == axes.count else { return false }
                return axes.allSatisfy { (1...6).contains($0.number) && $0.type == 5 }
            }
        }
        guard Set(members.map(\.number)).count == members.count else { return false }
        let schema: [TrialStorageSnapshot.StatusField]
        switch tag {
        case 5: schema = [.unsigned(1), .unsigned(UInt64(Int32.max))] // BLE
        case 10: // LogOutput must actually contain text. A level alone is insufficient.
            guard members.contains(where: { $0.number == 1 && $0.bytes?.isEmpty == false }) else { return false }
            schema = [.string, .signed32]
        case 11: schema = [.signed32, .signed32] // Runtime
        case 13: schema = [.unsigned(100), .signed32] // CPU
        default: return false
        }
        return members.allSatisfy { $0.number <= schema.count && schema[Int($0.number) - 1].accepts($0) }
    }

    private static let statusSchemas: [UInt64: [TrialStorageSnapshot.StatusField]] = {
        let u32 = TrialStorageSnapshot.StatusField.unsigned(UInt64(UInt32.max))
        let bool = TrialStorageSnapshot.StatusField.unsigned(1)
        return [
            3: [.unsigned(4), bool, u32, u32, u32, .unsigned(UInt64.max), u32, .signed32],
            4: [.unsigned(3), .signed32, .signed32, .string],
            6: [.unsigned(2), .signed32, .signed32, .signed32, .signed32, .signed32, bool, bool, bool],
            7: [bool],
            9: [.unsigned(2), bool, u32],
            12: [bool, bool]
        ]
    }()

    private static func hasKnownEnvelopeShape(_ fields: [Wire.Field]) -> Bool {
        Set(fields.map(\.number)).count == fields.count && fields.allSatisfy {
            (1...7).contains($0.number) && $0.type == ($0.number == 6 ? 2 : 0)
        }
    }

    private static func trialIdentifier(_ field: UInt64, in fields: [Wire.Field]) throws -> UInt32 {
        guard let value = try Wire.unique(fields, field)?.value, value <= UInt64(Int32.max) else { throw CoreError.malformed }
        return UInt32(value)
    }

    /// The fields of a validated record that frames may be salvaged from, in record order.
    /// - Packet fields 4 and 5, always.
    /// - In a record with no boundary flag, also the sample fields 1, 2, 3 and 7. Omi's golden receive vectors
    ///   (omi@fab07e226686d94f8ae506f5f83c64de947f53b6 app/test/fixtures/limitless_golden) carry their Opus frames in
    ///   field 1, repeated, and `nested_audio_containers` nests more in field 2; Omi's recursive heuristic reads
    ///   every byte field of the record. This keeps that path for unverified playback and Ogg export.
    ///   UNVERIFIED for ACK: such a record is never strict `.audio` (its fields are not the narrow packet schema), so
    ///   its page is at best `.unverified` and never ACK-eligible.
    /// - A boundary record (field 8 or 9 present) salvages fields 4 and 5 only. A flag beside PCM samples and no
    ///   packet stays malformed (see `carriesNoPacketByDesign`).
    /// Reserved field 6, EncryptedBytes 13 and unknown fields are never salvaged.
    private static func salvageSources(_ content: [Wire.Field], boundary: Bool) -> [Wire.Field] {
        let packets: Set<UInt64> = [4, 5]
        let omi: Set<UInt64> = [1, 2, 3, 4, 5, 7]
        return content.filter { (boundary ? packets : omi).contains($0.number) }
    }

    /// pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f proto/flash_page.proto:23-38: the wire type of every
    /// declared PendantAudioData field.
    /// - Bytes (2): pcm_omni_mic_data 1, pcm_directional_mic_data 2, pcm_beamforming_data 3,
    ///   codec_beamforming_data 4, codec_manual_beamforming_data 5, reserved_1 6, pcm_manual_beamforming_data 7,
    ///   encrypted_codec_beamforming_data 13 (an EncryptedBytes message).
    /// - Varint (0): did_start_recording 8, did_stop_recording 9 (bool), codec_type 10, num_frames 11,
    ///   degree_of_arrival 12 (int32).
    /// Unknown fields have no declared type; a record holding one must still yield a packet, and so must one holding
    /// reserved field 6.
    private static let declaredAudioWireTypes: [UInt64: UInt64] = [
        1: 2, 2: 2, 3: 2, 4: 2, 5: 2, 6: 2, 7: 2, 13: 2, 8: 0, 9: 0, 10: 0, 11: 0, 12: 0,
    ]

    private static func hasDeclaredWireType(_ field: Wire.Field) -> Bool {
        declaredAudioWireTypes[field.number].map { $0 == field.type } ?? true
    }

    private static func extract(_ data: Data, depth: Int) -> (frames: [Data], complete: Bool) {
        guard depth < 8 else { return ([], false) }
        let parsed = Wire.prefix(data)
        let nested = salvage(parsed.fields, depth: depth)
        return (nested.frames, parsed.complete && nested.complete)
    }

    /// Omi's TOC heuristic over the byte values of `fields`, recursing into larger values.
    private static func salvage(_ fields: [Wire.Field], depth: Int) -> (frames: [Data], complete: Bool) {
        var complete = true
        var frames: [Data] = []
        for field in fields where field.type == 2 {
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

    /// Identifies a complete, header-only StorageBuffer envelope with no flash_page payload (field 6).
    /// After freeing older slots, some Pendant firmwares still step through erased indices during sync
    /// and emit header-only envelopes (sometimes omitting proto3 default session=0 and/or setting field 7).
    public static func erasedHeader(storageBuffer raw: Data) -> (index: UInt32, session: UInt32?)? {
        guard !raw.isEmpty, let fields = try? Wire.fields(raw), hasKnownEnvelopeShape(fields) else { return nil }
        guard !fields.contains(where: { $0.number == 6 }) else { return nil }
        guard let index = try? trialIdentifier(5, in: fields) else { return nil }
        let session: UInt32?
        if let field = try? Wire.unique(fields, 2) {
            guard let value = field.value, value <= UInt64(Int32.max) else { return nil }
            session = UInt32(value)
        } else {
            session = nil
        }
        return (index, session)
    }

    /// Privacy-safe structural reason why `FlashPage.trialPage(storageBuffer:)` rejected a page.
    /// Reports only failure category, protobuf field numbers, wire types, lengths, and Opus TOC bytes
    /// (first byte only) — never audio payload bytes or decoded text.
    public static func diagnoseFailure(storageBuffer raw: Data) -> String {
        func sig(_ fields: [Wire.Field]) -> String {
            fields.prefix(12).map { "\($0.number):t\($0.type)" }.joined(separator: ",")
        }
        guard !raw.isEmpty else { return "emptyPayload" }
        let fields: [Wire.Field]
        do { fields = try Wire.fields(raw) }
        catch {
            let p = Wire.prefix(raw)
            return "truncatedEnvelope(bytes=\(raw.count),fields=[\(sig(p.fields))])"
        }
        let outerSig = sig(fields)
        if (try? Self.trialIndex(in: fields, allowImplicitZero: true)) == nil {
            return "missingOrInvalidIndex(outer=[\(outerSig)])"
        }
        if (try? Self.trialIdentifier(2, in: fields)) == nil {
            return "missingOrInvalidSession(outer=[\(outerSig)])"
        }
        guard let pageField = try? Wire.unique(fields, 6), pageField.type == 2 else {
            return "missingFlashPageField(outer=[\(outerSig)])"
        }
        guard let page = pageField.bytes, !page.isEmpty else {
            return "emptyFlashPageField(outer=[\(outerSig)])"
        }
        let result = Wire.prefix(page)
        if !result.complete {
            return "truncatedFlashPage(len=\(page.count),fields=[\(sig(result.fields))])"
        }
        for field in result.fields where field.number == 3 && field.type == 2 {
            guard let bytes = field.bytes else { continue }
            let chunk = Wire.prefix(bytes)
            if !chunk.complete {
                return "truncatedChunk(len=\(bytes.count),fields=[\(sig(chunk.fields))])"
            }
            for member in chunk.fields where member.number == 2 && member.type == 2 {
                guard let audio = member.bytes else { continue }
                let audioFields = Wire.prefix(audio)
                if !audioFields.complete {
                    return "truncatedAudioRecord(len=\(audio.count),fields=[\(sig(audioFields.fields))])"
                }
                if !audioFields.fields.allSatisfy(Self.hasDeclaredWireType) {
                    return "invalidAudioWireType(fields=[\(sig(audioFields.fields))])"
                }
                let flags = audioFields.fields.filter { $0.number == 8 || $0.number == 9 }
                if !flags.isEmpty && !Self.areRecordingBoundaryFlags(flags) {
                    return "invalidBoundaryFlag(fields=[\(sig(audioFields.fields))])"
                }
                if !flags.isEmpty && flags.count == audioFields.fields.count { continue }
                let content = audioFields.fields.filter { $0.number != 8 && $0.number != 9 }
                let encryptedFields = content.filter { $0.number == 13 }
                let encryptedRecord = !encryptedFields.isEmpty
                if encryptedRecord {
                    if encryptedFields.count != 1 || encryptedFields[0].bytes.map(Self.isEncryptedBytes) != true {
                        return "invalidEncryptedBytes(fields=[\(sig(content))])"
                    }
                }
                let candidates = content.filter { $0.number == 4 || $0.number == 5 }
                let salvaged = Self.salvage(Self.salvageSources(content, boundary: !flags.isEmpty), depth: 0)
                if salvaged.frames.isEmpty && !encryptedRecord
                    && !Self.carriesNoPacketByDesign(content, boundary: !flags.isEmpty) {
                    let sizes = candidates.compactMap { $0.bytes?.count }.prefix(4).map(String.init).joined(separator: ",")
                    let tocs = candidates.compactMap { $0.bytes?.first }.prefix(4).map { String(format: "0x%02x", $0) }.joined(separator: ",")
                    return "emptyAudioRecordNoPacket(boundary=\(!flags.isEmpty),fields=[\(sig(content))],pktLen=[\(sizes)],toc=[\(tocs)])"
                }
                if !candidates.isEmpty && !encryptedRecord && Self.salvage(candidates, depth: 0).frames.isEmpty {
                    let sizes = candidates.compactMap { $0.bytes?.count }.prefix(4).map(String.init).joined(separator: ",")
                    let tocs = candidates.compactMap { $0.bytes?.first }.prefix(4).map { String(format: "0x%02x", $0) }.joined(separator: ",")
                    return "packetFieldFailedSalvage(fields=[\(sig(content))],pktLen=[\(sizes)],toc=[\(tocs)])"
                }
            }
        }
        let parsed = Self.trialPage(storageBuffer: raw)
        return "parsed(\(parsed.classification.rawValue),outer=[\(outerSig)])"
    }
}

public struct StorageState: Equatable, Sendable {
    public let oldest: UInt32
    public let newest: UInt32
    public let session: UInt32
    public let freePages: UInt64
    public let totalPages: UInt64

    public init(payload: Data) throws {
        try self.init(snapshot: TrialStorageSnapshot(payload: payload))
    }

    public init(snapshot: TrialStorageSnapshot) throws {
        guard let upper = UInt32(exactly: snapshot.newest) else { throw CoreError.malformed }
        oldest = snapshot.oldest
        newest = upper
        session = snapshot.session
        freePages = snapshot.freePages
        totalPages = snapshot.totalPages
    }
}

/// The signed newest index can be -1 before a first page exists.
public struct TrialStorageSnapshot: Codable, Equatable {
    public let oldest: UInt32
    public let newest: Int64
    public let session: UInt32
    public let freePages: UInt64
    public let totalPages: UInt64
    public var isEmpty: Bool { newest < Int64(oldest) }

    public static func fieldNumbers(in payload: Data) throws -> [UInt64] {
        try Wire.fields(payload).map(\.number)
    }

    public static func confirmsBatchStopped(_ payload: Data, requestID: UInt32) throws -> Bool {
        let (diagnosis, error) = evaluateBatchStopped(payload, requestID: requestID)
        if let error { throw error }
        return diagnosis == .confirmed
    }

    /// The condition that decided `confirmsBatchStopped`, without throwing. A refused reply that the strict check
    /// throws on is reported as `.malformedPayload`, `.malformedField` or `.deviceStatusFieldRejected`.
    public static func batchStoppedDiagnosis(_ payload: Data, requestID: UInt32) -> BatchStopDiagnosis {
        evaluateBatchStopped(payload, requestID: requestID).diagnosis
    }

    /// The single implementation of the stop check. Each step runs in the original order, so a reply that
    /// returned false still returns false and one that threw still throws the same error.
    static func evaluateBatchStopped(_ payload: Data, requestID: UInt32) -> (diagnosis: BatchStopDiagnosis, error: Error?) {
        // pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f proto/server.proto:8-13,
        // 90-100 (sync mode 6; OFF = 0), 117-130 (status 5, response 6), 148-151 (ID and error).
        // Proto3 omits default-valued enums with implicit presence (protobuf.dev/programming-guides/field_presence/).
        // UNVERIFIED: whether firmware echoes the request ID and omits OFF in this status layout.
        // Require both fields in the same reassembled reply. Separate messages cannot establish correlation.
        func malformed(_ path: String, _ fields: [Wire.Field], _ number: UInt64, _ error: Error) -> (BatchStopDiagnosis, Error?) {
            // `Wire.message` and `Wire.scalar` throw only for a repeated field or the wrong wire type.
            let matches = fields.filter { $0.number == number }
            let problem = matches.count > 1 ? "duplicate" : "wrong wire type"
            return (.malformedField(StatusFieldReport(path: path, field: matches.first, problem: problem)), error)
        }
        let top: [Wire.Field]
        do { top = try Wire.fields(payload) } catch { return (.malformedPayload, error) }
        guard requestID != 0 else { return (.noRequestID, nil) }
        if let other = top.first(where: { $0.number != 5 && $0.number != 6 }) { return (.unexpectedTopLevelField(other.number), nil) }
        let statusBytes: Data?
        do { statusBytes = try Wire.message(top, 5) } catch { return malformed("5", top, 5, error) }
        guard let status = statusBytes else { return (.noStatusMessage, nil) }
        let responseBytes: Data?
        do { responseBytes = try Wire.message(top, 6) } catch { return malformed("6", top, 6, error) }
        guard let response = responseBytes else { return (.noResponseMessage, nil) }
        let fields: [Wire.Field]
        do { fields = try Wire.fields(response) } catch {
            return (.malformedField(StatusFieldReport(path: "6", field: top.first { $0.number == 6 }, problem: "unparseable")), error)
        }
        if let extra = fields.first(where: { $0.number != 1 }) { return (.extraResponseField(extra.number), nil) }
        let echoed: UInt64
        do { echoed = try Wire.scalar(fields, 1, default: 0) } catch { return malformed("6.1", fields, 1, error) }
        guard echoed == UInt64(requestID) else {
            return (.requestIDMismatch(expected: requestID, received: fields.first?.value), nil)
        }
        let content: [Wire.Field]
        do { content = try Wire.fields(status) } catch {
            return (.malformedField(StatusFieldReport(path: "5", field: top.first { $0.number == 5 }, problem: "unparseable")), error)
        }
        let mode: UInt64
        do { mode = try Wire.scalar(content, 6, default: 0) } catch { return malformed("5.6", content, 6, error) }
        guard mode == 0 else { return (.downloadsOn(mode: mode), nil) }
        if let rejection = deviceStatusRejection(content) { return (.deviceStatusFieldRejected(rejection.report), rejection.error) }
        if content.contains(where: { $0.number == 6 }) { return (.confirmed, nil) }
        // UNVERIFIED: use has_all_fields (field 8) and valid storage to distinguish
        // omitted default OFF from an omitted mode in a partial firmware update.
        let hasAllFields: UInt64
        do { hasAllFields = try Wire.scalar(content, 8, default: 0) } catch { return malformed("5.8", content, 8, error) }
        guard hasAllFields == 1 else { return (.modeOmitted(hasAllFields: hasAllFields), nil) }
        let storageBytes: Data?
        do { storageBytes = try Wire.message(content, 5) } catch { return malformed("5.5", content, 5, error) }
        guard let storage = storageBytes else { return (.storageMissing, nil) }
        return (try? Self(storage: storage)) != nil ? (.confirmed, nil) : (.storageInvalid, nil)
    }

    /// The sync mode of a status reply that would pass every condition of `confirmsBatchStopped` except OFF:
    /// the same envelope, response and request-ID correlation, a known non-OFF mode (pendant-cli
    /// `PendantSyncMode` 1 BLE batch, 2 BLE realtime, 3 Wi-Fi; proto/server.proto:8-13 at the pinned revision),
    /// the device-status schema and a valid storage status. Nil for anything else, including OFF, an unknown mode
    /// and a reply the strict check would throw on. It identifies downloads left on; it never confirms a stop.
    /// Keeper also requires the occupied-slot count to fit the bounds before it acts on one.
    public static func correlatedDownloadsOnMode(_ payload: Data, requestID: UInt32) -> UInt64? {
        let (diagnosis, error) = evaluateBatchStopped(payload, requestID: requestID)
        guard error == nil, case let .downloadsOn(mode) = diagnosis, BatchStopDiagnosis.downloadModes.contains(mode),
              let top = try? Wire.fields(payload), let statusBytes = try? Wire.message(top, 5),
              let content = try? Wire.fields(statusBytes), deviceStatusRejection(content) == nil,
              let storage = try? Wire.message(content, 5), (try? Self(storage: storage)) != nil else { return nil }
        return mode
    }

    fileprivate enum StatusField: Sendable {
        case unsigned(UInt64), signed32, string

        func accepts(_ field: Wire.Field) -> Bool {
            switch self {
            case .unsigned(let maximum): return field.value.map { $0 <= maximum } == true
            case .signed32: return field.value.map { Int32(exactly: Int64(bitPattern: $0)) != nil } == true
            case .string: return field.type == 2 && field.bytes.flatMap { String(data: $0, encoding: .utf8) } != nil
            }
        }

        /// Why `accepts` refused a field, for diagnostics.
        func problem(with field: Wire.Field) -> String {
            switch self {
            case .unsigned, .signed32: return field.type == 0 ? "out of range" : "wrong wire type"
            case .string: return field.type == 2 ? "invalid UTF-8" : "wrong wire type"
            }
        }
    }

    /// The first device-status field the schema refuses, and the error the strict check throws for it.
    private static func deviceStatusRejection(_ fields: [Wire.Field]) -> (report: StatusFieldReport, error: CoreError)? {
        // Same pinned revision, proto/server.proto:90-100, 250-259, 278-284;
        // proto/shared.proto:5-13, 24-32, 59-74, 87-91, 107-112.
        let u32 = StatusField.unsigned(UInt64(UInt32.max))
        let bool = StatusField.unsigned(1)
        let nested: [UInt64: [StatusField]] = [
            1: [.unsigned(3), .signed32, .signed32, .string],
            2: [.string, .string],
            3: [u32],
            5: [u32, .signed32, u32, u32, u32],
            7: [.unsigned(2), .unsigned(1), u32],
            9: [.unsigned(2), .signed32, .signed32, .signed32, .signed32, .signed32, bool, bool, .unsigned(1)]
        ]
        func duplicate(_ fields: [Wire.Field]) -> Wire.Field? {
            var seen = Set<UInt64>()
            return fields.first { !seen.insert($0.number).inserted }
        }
        if let repeated = duplicate(fields) {
            return (StatusFieldReport(path: "5.\(repeated.number)", field: repeated, problem: "duplicate"), .conflict)
        }
        for field in fields {
            let path = "5.\(field.number)"
            switch field.number {
            case 4 where u32.accepts(field), 6 where StatusField.unsigned(3).accepts(field), 8 where bool.accepts(field):
                continue
            case 4, 6, 8:
                let problem = field.type == 0 ? "out of range" : "wrong wire type"
                return (StatusFieldReport(path: path, field: field, problem: problem), .malformed)
            default:
                guard let schema = nested[field.number] else {
                    return (StatusFieldReport(path: path, field: field, problem: "unknown field"), .malformed)
                }
                guard field.type == 2, let bytes = field.bytes else {
                    return (StatusFieldReport(path: path, field: field, problem: "wrong wire type"), .malformed)
                }
                guard let members = try? Wire.fields(bytes) else {
                    return (StatusFieldReport(path: path, field: field, problem: "unparseable"), .malformed)
                }
                if let repeated = duplicate(members) {
                    return (StatusFieldReport(path: "\(path).\(repeated.number)", field: repeated, problem: "duplicate"), .malformed)
                }
                for member in members where !(member.number <= schema.count && schema[Int(member.number) - 1].accepts(member)) {
                    let problem = member.number > schema.count ? "unknown field" : schema[Int(member.number) - 1].problem(with: member)
                    return (StatusFieldReport(path: "\(path).\(member.number)", field: member, problem: problem), .malformed)
                }
            }
        }
        return nil
    }

    public init(payload: Data) throws {
        // Omi's fixture nests fields 4/5/5 (LimitlessProtocol.swift:429-502 at
        // fab07e226686d94f8ae506f5f83c64de947f53b6). pendant-cli's schema has
        // top-level field 5 (proto/server.proto:124-136 at 5e0eace94042096a74944861cc4d60060cd3aa8f).
        // UNVERIFIED: these disagree. Parsing supports both; a caller must not infer
        // a device's starting boundary from an unapproved hardware observation in M0.
        let top = try Wire.fields(payload)
        let direct = try Wire.message(top, 5)
        let alternate = try Wire.message(top, 4)
        guard direct == nil || alternate == nil else { throw CoreError.conflict }
        let status: Data
        if let direct {
            status = direct
        } else if let alternate, let inner = try Wire.message(Wire.fields(alternate), 5) {
            status = inner
        } else { throw CoreError.malformed }
        guard let bytes = try Wire.message(Wire.fields(status), 5) else { throw CoreError.malformed }
        try self.init(storage: bytes)
    }

    private init(storage: Data) throws {
        let fields = try Wire.fields(storage)
        // pendant-cli server.proto:278-284. The proto3 scalars default to zero.
        // Keep the unknown-field and duplicate-field rejection used by the probe.
        guard fields.allSatisfy({ (1...5).contains($0.number) }) else { throw CoreError.malformed }
        let oldestValue = try Wire.scalar(fields, 1, default: 0)
        let newestValue = try Wire.scalar(fields, 2, default: 0)
        let sessionValue = try Wire.scalar(fields, 3, default: 0)
        let free = try Wire.scalar(fields, 4, default: 0)
        let total = try Wire.scalar(fields, 5, default: 0)
        let signedNewest = Int64(bitPattern: newestValue)
        guard oldestValue <= UInt32.max, (-1...Int64(Int32.max)).contains(signedNewest),
              sessionValue <= UInt32.max, total > 0, total <= UInt32.max,
              free <= total else { throw CoreError.malformed }
        oldest = UInt32(oldestValue); newest = signedNewest; session = UInt32(sessionValue)
        freePages = free; totalPages = total
    }
}
