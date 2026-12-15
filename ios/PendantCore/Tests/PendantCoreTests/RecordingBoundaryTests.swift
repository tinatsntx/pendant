import Foundation
import XCTest
@_spi(KeeperStorageFreeing) @testable import PendantCore

/// Synthetic pages with the structure a real Pendant delivered on December 2, 2026. Packet bytes are filler.
/// pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f proto/flash_page.proto:24-64, proto/server.proto:281-289.
private struct RealPage {
    enum Boundary { case start, stop }
    var index: UInt32 = 2_799_840
    var session: UInt32 = 270_019
    var packets = 30
    var boundary: Boundary?
    var boundaryRecord = Wire.integer(9, 1)
    /// A valid start marker beside whatever `boundary` adds.
    var startMarker = false
    var statusChunks = true
    var numFrames = false

    var bytes: Data {
        var chunks = Data()
        func chunk(_ offset: UInt64?, _ body: Data) { chunks += Wire.bytes(3, (offset.map { Wire.integer(1, $0) } ?? Data()) + body) }
        func record(_ fields: Data) -> Data { Wire.bytes(2, fields) }
        for i in 0..<packets {
            let packet = Data([0xb8]) + Data(repeating: UInt8(i), count: 38 + i % 7)
            // Real pages omit offset zero and can carry a time offset of -1.
            chunk(i == 0 ? nil : (i == 1 ? UInt64.max : UInt64(i * 20)),
                  record(Wire.bytes(4, packet) + (numFrames ? Wire.integer(11, 1) : Data())))
            if boundary == .start || startMarker, i == 3 { chunk(UInt64(i * 20 + 1), record(Wire.integer(8, 1))) }
        }
        if statusChunks {
            chunk(262, Wire.bytes(8, Wire.bytes(1, Data(repeating: 1, count: 15))))
            chunk(295, Wire.bytes(10, Wire.bytes(1, Data(repeating: 0x41, count: 103))))
            chunk(15, Wire.bytes(12, Wire.integer(1, 1)))
        }
        if boundary == .stop { chunk(UInt64(packets * 20), record(boundaryRecord)) }
        let flash = Wire.integer(1, 1_796_262_397_055) + Wire.integer(2, 341_914_562) + chunks
        return Wire.integer(1, 2) + Wire.integer(2, UInt64(session)) + Wire.integer(3, 17) + Wire.integer(4, UInt64(index))
            + Wire.integer(5, UInt64(index)) + Wire.bytes(6, flash)
    }
}

final class RecordingBoundaryTests: XCTestCase {
    func testRealBoundaryPagesKeepEveryPacketAndTheirStatusClassification() {
        for boundary in [RealPage.Boundary.start, .stop] {
            let raw = RealPage(boundary: boundary).bytes
            for page in [FlashPage(storageBuffer: raw), FlashPage.trialPage(storageBuffer: raw)] {
                XCTAssertEqual(page.classification, .unverified)
                XCTAssertEqual(page.index, 2_799_840)
                XCTAssertEqual(page.session, 270_019)
                XCTAssertNotNil(page.timestampMilliseconds)
                XCTAssertEqual(page.frames.count, 30)
                XCTAssertTrue(page.frames.allSatisfy { $0.first == 0xb8 })
                XCTAssertEqual(page.didStartRecording, boundary == .start)
                XCTAssertEqual(page.didStopRecording, boundary == .stop)
            }
        }
        // The neighboring verified pages: same classification, no boundary.
        let plain = FlashPage(storageBuffer: RealPage().bytes)
        XCTAssertEqual(plain.classification, .unverified)
        XCTAssertFalse(plain.didStartRecording || plain.didStopRecording)
    }

    func testBoundaryNeverWidensTheAckSchema() {
        let audio = RealPage(statusChunks: false, numFrames: true)
        XCTAssertEqual(FlashPage(storageBuffer: audio.bytes).classification, .audio)
        var marked = audio
        marked.boundary = .stop
        XCTAssertEqual(FlashPage(storageBuffer: marked.bytes).classification, .unverified)
        marked.boundary = .start
        XCTAssertEqual(FlashPage(storageBuffer: marked.bytes).classification, .unverified)
    }

    func testBoundaryOnlyPageIsStoredAsNonAudio() {
        let page = FlashPage(storageBuffer: RealPage(packets: 0, boundary: .stop, statusChunks: false).bytes)
        XCTAssertNotEqual(page.classification, .malformed)
        XCTAssertNotEqual(page.classification, .audio)
        XCTAssertTrue(page.frames.isEmpty)
        XCTAssertTrue(page.didStopRecording)
    }

    func testMalformedBoundaryRecordsStayMalformed() {
        let invalid = [
            Wire.integer(9, 2),
            Wire.integer(9, 1) + Wire.integer(9, 1),
            Wire.bytes(9, Data([1])),
            Wire.integer(9, 1) + Wire.integer(6, 1),
            Data(),
        ]
        for record in invalid {
            let page = FlashPage(storageBuffer: RealPage(boundary: .stop, boundaryRecord: record).bytes)
            XCTAssertEqual(page.classification, .malformed, "\(record as NSData)")
        }
        let truncated = RealPage(boundary: .stop).bytes.dropLast()
        XCTAssertEqual(FlashPage(storageBuffer: Data(truncated)).classification, .malformed)
    }

    /// Review of 0a697b7: a valid start marker followed by a corrupt stop record that carries a packet. The packet
    /// was salvaged and the page passed as a boundary page. Flags are checked before any salvage.
    func testCorruptStopRecordBesideAPacketIsMalformedNotSalvaged() {
        let packet = Data([0xb8]) + Data(repeating: 0, count: 38)
        let corrupt: [(String, Data)] = [
            ("field 9 as bytes shaped like a packet", Wire.bytes(9, packet)),
            ("flag value 2 beside a packet", Wire.integer(9, 2) + Wire.bytes(4, packet)),
            ("duplicate flag beside a packet", Wire.integer(9, 1) + Wire.integer(9, 1) + Wire.bytes(4, packet)),
            ("duplicate false flag beside a packet", Wire.integer(8, 0) + Wire.integer(8, 0) + Wire.bytes(4, packet)),
            ("flag as fixed32 beside a packet", Data([0x4d, 1, 0, 0, 0]) + Wire.bytes(4, packet)),
            ("truncated record beside a packet", Wire.integer(9, 1) + Wire.bytes(4, packet).dropLast()),
            ("truncated flag", Data([0x48])),
        ]
        for (name, record) in corrupt {
            let raw = RealPage(boundary: .stop, boundaryRecord: record, startMarker: true).bytes
            for page in [FlashPage(storageBuffer: raw), FlashPage.trialPage(storageBuffer: raw)] {
                XCTAssertEqual(page.classification, .malformed, name)
                XCTAssertFalse(page.didStopRecording, name)
                XCTAssertEqual(page.frames.count, 30, "\(name): the corrupt record's packet was salvaged")
            }
        }
        // The well-formed pair: a start marker and a stop record holding both flags once each.
        for record in [Wire.integer(9, 1), Wire.integer(8, 0) + Wire.integer(9, 1)] {
            let page = FlashPage(storageBuffer: RealPage(boundary: .stop, boundaryRecord: record, startMarker: true).bytes)
            XCTAssertEqual(page.classification, .unverified)
            XCTAssertTrue(page.didStartRecording && page.didStopRecording)
            XCTAssertEqual(page.frames.count, 30)
        }
    }

    /// Round-2 review of 2cd3c62: pendant-cli@5e0eace proto/flash_page.proto:23-46 declares the packet (field 4)
    /// and the boundary bools (8, 9) as independent PendantAudioData fields. Main played such a record; 2cd3c62
    /// kept its page only as evidence. A well-formed flag beside packets is accepted, the packets are kept, and
    /// the page stays out of strict `.audio`.
    func testWellFormedFlagBesidePacketsIsPlayableButNeverStrictAudio() {
        let packet = Data([0xb8]) + Data(repeating: 0, count: 38)
        let accepted: [(String, Data, start: Bool, stop: Bool)] = [
            ("stop flag beside a packet", Wire.integer(9, 1) + Wire.bytes(4, packet), false, true),
            ("start flag beside a packet", Wire.integer(8, 1) + Wire.bytes(4, packet) + Wire.integer(11, 1), true, false),
            ("false flag beside a packet", Wire.integer(9, 0) + Wire.bytes(4, packet), false, false),
            ("both flags around a packet", Wire.integer(8, 1) + Wire.bytes(4, packet) + Wire.integer(9, 1), true, true),
            ("flag beside two packets", Wire.bytes(4, packet) + Wire.integer(9, 1) + Wire.bytes(4, packet), false, true),
        ]
        for (name, record, start, stop) in accepted {
            let raw = RealPage(boundary: .stop, boundaryRecord: record).bytes
            for page in [FlashPage(storageBuffer: raw), FlashPage.trialPage(storageBuffer: raw)] {
                XCTAssertEqual(page.classification, .unverified, name)
                XCTAssertEqual(page.didStartRecording, start, name)
                XCTAssertEqual(page.didStopRecording, stop, name)
                XCTAssertEqual(page.frames.count, 30 + record.count / packet.count, name)
            }
            // Even a page that is otherwise strict audio is never `.audio` with a flag beside its packet.
            var strict = RealPage(statusChunks: false, numFrames: true)
            strict.boundary = .stop
            strict.boundaryRecord = record
            XCTAssertEqual(FlashPage(storageBuffer: strict.bytes).classification, .unverified, name)
        }
        // A flag beside a packet field that yields no packet is still malformed. (A flag beside codec_type alone
        // is a schema-valid packet-free record: see testSchemaValidPacketFreeRecordsAreNotMalformed.)
        let page = FlashPage(storageBuffer: RealPage(boundary: .stop, boundaryRecord: Wire.integer(9, 1) + Wire.bytes(4, Data([0, 1]))).bytes)
        XCTAssertEqual(page.classification, .malformed)
    }

    /// Follow-up to PR #12 (round-3 review of 7ddcbbb). pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f
    /// proto/flash_page.proto:24-40 declares PCM sample fields (1, 2, 3, 7) and int32 descriptors (10, 12) that
    /// carry no Opus packet. A field-13 encrypted chunk beside a PCM chunk, or beside a stop flag with codec_type,
    /// was `malformed` on 9a1b198 and stayed incomplete on every retry. Main archived both as suspected encryption.
    func testSchemaValidPacketFreeRecordsAreNotMalformed() {
        func page(_ records: Data...) -> Data {
            Wire.integer(2, 3) + Wire.integer(5, 100) + Wire.bytes(6, Wire.integer(1, 1_796_000_000_000) + records.reduce(Data(), +))
        }
        func audio(_ record: Data) -> Data { Wire.bytes(3, Wire.integer(1, 40) + Wire.bytes(2, record)) }
        let pcm = Data(repeating: 0x10, count: 64)
        let encrypted = audio(Wire.bytes(13, Wire.bytes(2, Data(repeating: 77, count: 100))))
        let packetFree: [(String, Data, stop: Bool)] = [
            ("PCM chunk", Wire.bytes(1, pcm), false),
            ("directional PCM with codec_type", Wire.bytes(2, pcm) + Wire.integer(10, 1), false),
            ("stop flag with codec_type", Wire.integer(9, 1) + Wire.integer(10, 1), true),
            ("codec_type before a start flag", Wire.integer(10, 1) + Wire.integer(8, 1), false),
            ("stop flag with codec_type and direction", Wire.integer(9, 1) + Wire.integer(10, 1) + Wire.integer(12, 90), true),
        ]
        for (name, record, stop) in packetFree {
            // Beside an encrypted chunk the page is suspected encryption, as on main, and completes.
            for raw in [page(encrypted, audio(record)), page(audio(record), encrypted)] {
                for parsed in [FlashPage(storageBuffer: raw), FlashPage.trialPage(storageBuffer: raw)] {
                    XCTAssertEqual(parsed.classification, .suspectedEncrypted, name)
                    XCTAssertEqual(parsed.didStopRecording, stop, name)
                    XCTAssertTrue(parsed.frames.isEmpty, name)
                }
            }
            // Beside ordinary packets the packets are kept and the page is never strict `.audio`.
            let raw = RealPage(boundary: .stop, boundaryRecord: record).bytes
            for parsed in [FlashPage(storageBuffer: raw), FlashPage.trialPage(storageBuffer: raw)] {
                XCTAssertEqual(parsed.classification, .unverified, name)
                XCTAssertEqual(parsed.frames.count, 30, name)
            }
            var strict = RealPage(statusChunks: false, numFrames: true)
            strict.boundary = .stop
            strict.boundaryRecord = record
            XCTAssertEqual(FlashPage(storageBuffer: strict.bytes).classification, .unverified, name)
        }

        // Shapes the schema does not allow without a packet stay malformed, with or without encryption beside them.
        let packet = Data([0xb8]) + Data(repeating: 0, count: 38)
        let stillMalformed: [(String, Data)] = [
            ("lone codec_type", Wire.integer(10, 1)),
            ("lone direction", Wire.integer(12, 90)),
            ("stop flag with num_frames", Wire.integer(9, 1) + Wire.integer(11, 1)),
            ("stop flag with codec_type as bytes", Wire.integer(9, 1) + Wire.bytes(10, Data([1]))),
            ("stop flag with codec_type twice", Wire.integer(9, 1) + Wire.integer(10, 1) + Wire.integer(10, 2)),
            ("stop flag with reserved field 6", Wire.integer(9, 1) + Wire.bytes(6, pcm)),
            ("stop flag with an unknown field", Wire.integer(9, 1) + Wire.integer(14, 1)),
            ("PCM as a varint", Wire.integer(1, 5)),
            ("PCM twice", Wire.bytes(1, pcm) + Wire.bytes(1, pcm)),
            ("PCM with num_frames", Wire.bytes(1, pcm) + Wire.integer(11, 1)),
            ("PCM with a packet field that yields no packet", Wire.bytes(1, pcm) + Wire.bytes(4, Data([0, 1]))),
            ("PCM with an invalid flag", Wire.bytes(1, pcm) + Wire.integer(9, 2)),
            ("codec_type with a duplicate flag", Wire.integer(10, 1) + Wire.integer(9, 1) + Wire.integer(9, 1)),
            ("codec_type with a flag as fixed32", Wire.integer(10, 1) + Data([0x4d, 1, 0, 0, 0])),
            ("truncated PCM record", (Wire.integer(9, 1) + Wire.bytes(1, pcm)).dropLast()),
        ]
        for (name, record) in stillMalformed {
            for raw in [page(encrypted, audio(record)), page(audio(record)), RealPage(boundary: .stop, boundaryRecord: record).bytes,
                        page(audio(Wire.bytes(4, packet)), audio(record), Wire.bytes(3, Wire.bytes(10, Data((0...255).map(UInt8.init)))))] {
                for parsed in [FlashPage(storageBuffer: raw), FlashPage.trialPage(storageBuffer: raw)] {
                    XCTAssertEqual(parsed.classification, .malformed, name)
                }
            }
        }
        // Wholly unparseable bytes stay malformed.
        XCTAssertEqual(FlashPage(storageBuffer: Data([0xff, 0xff])).classification, .malformed)
        XCTAssertEqual(FlashPage(storageBuffer: page(encrypted, audio(Wire.bytes(1, pcm))) + Data([0xff])).classification, .malformed)
    }

    /// PR #15 review, P2 at FlashPage.swift:120. A valid PCM sibling let a malformed field-13 record complete: a field
    /// 13 with the wrong wire type, or with truncated nested ciphertext, archived as `.suspectedEncrypted` on af7a247.
    /// pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f proto/flash_page.proto:14-20,38: field 13 is an
    /// EncryptedBytes message. A field 13 that doesn't frame as one makes the page malformed, whatever its siblings.
    func testMalformedEncryptedRecordIsMalformedWhateverItsSiblings() {
        func page(_ records: Data...) -> Data {
            Wire.integer(2, 3) + Wire.integer(5, 100) + Wire.bytes(6, Wire.integer(1, 1_796_000_000_000) + records.reduce(Data(), +))
        }
        func audio(_ record: Data) -> Data { Wire.bytes(3, Wire.integer(1, 40) + Wire.bytes(2, record)) }
        let ciphertext = Data(repeating: 77, count: 100)
        let pcm = audio(Wire.bytes(1, Data(repeating: 0x10, count: 64)))
        let packet = audio(Wire.bytes(4, Data([0xb8]) + Data(repeating: 0, count: 38)))
        let entropyLog = Wire.bytes(3, Wire.bytes(10, Data((0...255).map(UInt8.init))))
        let malformed: [(String, Data)] = [
            ("field 13 as a varint", Wire.integer(13, 5)),
            ("field 13 as fixed32", Data([0x6d, 1, 2, 3, 4])),
            ("truncated nested ciphertext", Wire.bytes(13, Wire.bytes(2, ciphertext).dropLast())),
            ("opaque bytes that are not EncryptedBytes", Wire.bytes(13, Data(repeating: 0xff, count: 40))),
            ("field 13 twice", Wire.bytes(13, Wire.bytes(2, ciphertext)) + Wire.bytes(13, Wire.bytes(2, ciphertext))),
            ("ciphertext twice", Wire.bytes(13, Wire.bytes(2, ciphertext) + Wire.bytes(2, ciphertext))),
            ("ciphertext as a varint", Wire.bytes(13, Wire.integer(2, 1))),
            ("no ciphertext", Wire.bytes(13, Wire.bytes(1, Data(repeating: 1, count: 12)))),
            ("empty ciphertext", Wire.bytes(13, Wire.bytes(2, Data()))),
            ("empty EncryptedBytes", Wire.bytes(13, Data())),
            ("unknown EncryptedBytes field", Wire.bytes(13, Wire.bytes(2, ciphertext) + Wire.integer(9, 1))),
            ("truncated packed offsets", Wire.bytes(13, Wire.bytes(2, ciphertext) + Wire.bytes(4, Data([0x80])))),
        ]
        for (name, record) in malformed {
            for raw in [page(audio(record)), page(audio(record), pcm), page(pcm, audio(record)), page(packet, audio(record)),
                        page(audio(record), entropyLog), page(audio(record + Wire.integer(10, 1)), pcm),
                        page(audio(Wire.integer(9, 1) + record), pcm)] {
                for parsed in [FlashPage(storageBuffer: raw), FlashPage.trialPage(storageBuffer: raw)] {
                    XCTAssertEqual(parsed.classification, .malformed, name)
                }
            }
        }
        // Well-formed EncryptedBytes still archive as suspected encryption, alone or beside a PCM record.
        let wellFormed: [(String, Data)] = [
            ("ciphertext only", Wire.bytes(2, ciphertext)),
            ("nonce, ciphertext and tag", Wire.bytes(1, Data(repeating: 1, count: 12)) + Wire.bytes(2, ciphertext)
                + Wire.bytes(3, Data(repeating: 2, count: 16))),
            ("plain packet offsets", Wire.bytes(2, ciphertext) + Wire.integer(4, 40) + Wire.integer(4, 80)),
            ("packed packet offsets", Wire.bytes(2, ciphertext) + Wire.bytes(4, Wire.varint(40) + Wire.varint(300))),
        ]
        for (name, encrypted) in wellFormed {
            for raw in [page(audio(Wire.bytes(13, encrypted))), page(audio(Wire.bytes(13, encrypted)), pcm),
                        page(audio(Wire.bytes(13, encrypted) + Wire.integer(10, 1)))] {
                for parsed in [FlashPage(storageBuffer: raw), FlashPage.trialPage(storageBuffer: raw)] {
                    XCTAssertEqual(parsed.classification, .suspectedEncrypted, name)
                    XCTAssertTrue(parsed.frames.isEmpty, name)
                }
            }
        }
    }

    /// PR #15 review, P3 at FlashPage.swift:191. One packet-free record holding a stop flag and PCM, beside valid
    /// encryption, completed on af7a247. The pinned schema declares both fields, but no observed page holds them in one
    /// record, so the strict reading applies: without a packet such a record is malformed and preserved. PCM-only
    /// records and flag-only records, each with optional descriptors 10/12, stay accepted.
    func testFlagAndPCMInOnePacketFreeRecordAreMalformed() {
        func page(_ records: Data...) -> Data {
            Wire.integer(2, 3) + Wire.integer(5, 100) + Wire.bytes(6, Wire.integer(1, 1_796_000_000_000) + records.reduce(Data(), +))
        }
        func audio(_ record: Data) -> Data { Wire.bytes(3, Wire.integer(1, 40) + Wire.bytes(2, record)) }
        let pcm = Data(repeating: 0x10, count: 64)
        let encrypted = audio(Wire.bytes(13, Wire.bytes(2, Data(repeating: 77, count: 100))))
        let mixed: [(String, Data)] = [
            ("stop flag with PCM", Wire.integer(9, 1) + Wire.bytes(1, pcm)),
            ("PCM before a start flag", Wire.bytes(2, pcm) + Wire.integer(8, 1)),
            ("stop flag with PCM and codec_type", Wire.integer(9, 1) + Wire.bytes(3, pcm) + Wire.integer(10, 1)),
            ("cleared stop flag with PCM", Wire.integer(9, 0) + Wire.bytes(7, pcm)),
        ]
        for (name, record) in mixed {
            for raw in [page(encrypted, audio(record)), page(audio(record), encrypted), page(audio(record)),
                        RealPage(boundary: .stop, boundaryRecord: record).bytes] {
                for parsed in [FlashPage(storageBuffer: raw), FlashPage.trialPage(storageBuffer: raw)] {
                    XCTAssertEqual(parsed.classification, .malformed, name)
                }
            }
        }
        // The two accepted shapes, beside valid encryption.
        let accepted: [(String, Data)] = [
            ("PCM only", Wire.bytes(1, pcm)),
            ("PCM with descriptors", Wire.bytes(2, pcm) + Wire.integer(10, 1) + Wire.integer(12, 90)),
            ("flag only", Wire.integer(9, 1)),
            ("flag with descriptors", Wire.integer(9, 1) + Wire.integer(10, 1) + Wire.integer(12, 90)),
        ]
        for (name, record) in accepted {
            XCTAssertEqual(FlashPage(storageBuffer: page(encrypted, audio(record))).classification, .suspectedEncrypted, name)
        }
    }

    /// PR #15 round-3 review, P2 at FlashPage.swift:130. A stop flag beside 64 PCM bytes starting with 0xb8 yielded one
    /// salvaged "Opus frame" with no packet field, so the packet-free boundary record passed. On ecabcd5 the page was
    /// `.unverified` alone and `.suspectedEncrypted` beside valid encryption: Keeper reported Complete with no evidence.
    /// Records are validated before any frame is kept, and frames come only from the packet fields 4 and 5.
    func testPCMBytesNeverCountAsAPacket() {
        func page(_ records: Data...) -> Data {
            Wire.integer(2, 3) + Wire.integer(5, 100) + Wire.bytes(6, Wire.integer(1, 1_796_000_000_000) + records.reduce(Data(), +))
        }
        func audio(_ record: Data) -> Data { Wire.bytes(3, Wire.integer(1, 40) + Wire.bytes(2, record)) }
        let tocPCM = Data([0xb8]) + Data(repeating: 0x10, count: 63)
        let packet = Data([0xb8]) + Data(repeating: 0, count: 38)
        let encrypted = audio(Wire.bytes(13, Wire.bytes(2, Data(repeating: 77, count: 100))))
        let mixed: [(String, Data)] = [
            ("stop flag with TOC-like PCM", Wire.integer(9, 1) + Wire.bytes(1, tocPCM)),
            ("start flag with TOC-like PCM in field 7", Wire.integer(8, 1) + Wire.bytes(7, tocPCM)),
            ("stop flag with nested TOC-like PCM", Wire.integer(9, 1) + Wire.bytes(2, Wire.bytes(1, tocPCM))),
        ]
        for (name, record) in mixed {
            for raw in [page(audio(record)), page(encrypted, audio(record)), page(audio(record), encrypted),
                        RealPage(boundary: .stop, boundaryRecord: record).bytes] {
                for parsed in [FlashPage(storageBuffer: raw), FlashPage.trialPage(storageBuffer: raw)] {
                    XCTAssertEqual(parsed.classification, .malformed, name)
                    XCTAssertFalse(parsed.frames.contains(tocPCM), name)
                }
            }
        }
        // A PCM-only record with no boundary flag is schema-valid. Its samples yield a frame only through Omi's
        // salvage path (round 4), which never makes the page strict `.audio`.
        for raw in [page(audio(Wire.bytes(1, tocPCM))), page(encrypted, audio(Wire.bytes(1, tocPCM)))] {
            let parsed = FlashPage(storageBuffer: raw)
            XCTAssertNotEqual(parsed.classification, .malformed)
            XCTAssertNotEqual(parsed.classification, .audio)
            XCTAssertEqual(parsed.frames, [tocPCM])
        }
        let silentPCM = FlashPage(storageBuffer: page(audio(Wire.bytes(1, Data(repeating: 0x10, count: 64)))))
        XCTAssertEqual(silentPCM.classification, .unverified)
        XCTAssertTrue(silentPCM.frames.isEmpty)
        // In a boundary record, PCM bytes beside a real packet add no frame.
        let besidePacket = FlashPage(storageBuffer: RealPage(boundary: .stop, boundaryRecord: Wire.integer(9, 1)
            + Wire.bytes(4, packet) + Wire.bytes(1, tocPCM)).bytes)
        XCTAssertEqual(besidePacket.classification, .unverified)
        XCTAssertTrue(besidePacket.didStopRecording)
        XCTAssertEqual(besidePacket.frames.count, 31)
        XCTAssertFalse(besidePacket.frames.contains(tocPCM))
        // In a record with no flag, Omi's salvage path reads them too (round 4); the page is still never strict `.audio`.
        let flagless = FlashPage(storageBuffer: RealPage(boundary: .stop, boundaryRecord: Wire.bytes(4, packet)
            + Wire.bytes(1, tocPCM)).bytes)
        XCTAssertEqual(flagless.classification, .unverified)
        XCTAssertEqual(flagless.frames.suffix(2), [packet, tocPCM])
        // Sample-field frames never stand in for a broken packet field beside them (round-4 review), with or
        // without the record's other declared fields.
        let brokenPacket = Data([0xb8, 0x00])
        for extra in [Data(), Wire.integer(11, 1), Wire.bytes(6, Data([1, 2]))] {
            for pcm in [tocPCM, Data(repeating: 0x10, count: 64)] {
                let raw = RealPage(boundary: .stop, boundaryRecord: Wire.bytes(1, pcm) + Wire.bytes(4, brokenPacket) + extra).bytes
                for parsed in [FlashPage(storageBuffer: raw), FlashPage.trialPage(storageBuffer: raw)] {
                    XCTAssertEqual(parsed.classification, .malformed, "pcm \(pcm.first ?? 0), extra \(extra.count)")
                }
            }
        }
        // A declared field with another wire type makes the page malformed even beside a packet that would yield.
        let wrongWire: [(String, Data)] = [
            ("PCM as a varint beside a packet", Wire.integer(1, 5) + Wire.bytes(4, packet)),
            ("codec_type as bytes beside a packet", Wire.bytes(10, Data([1])) + Wire.bytes(4, packet)),
            ("num_frames as bytes beside a packet", Wire.bytes(4, packet) + Wire.bytes(11, Data([1]))),
            ("field 4 as a varint beside a field 5 packet", Wire.integer(4, 1) + Wire.bytes(5, packet)),
            ("field 5 as fixed32 beside a field 4 packet", Wire.bytes(4, packet) + Data([0x2d, 1, 0, 0, 0])),
        ]
        for (name, record) in wrongWire {
            for raw in [page(audio(record)), RealPage(boundary: .stop, boundaryRecord: record).bytes] {
                XCTAssertEqual(FlashPage(storageBuffer: raw).classification, .malformed, name)
            }
        }
    }

    /// PR #15 round-4 review, P2 at FlashPage.swift:127. Restricting salvage to fields 4/5 broke Omi's tested receive
    /// path: its golden vectors carry Opus frames in field 1 (`nested_audio_containers` nests more in field 2). On
    /// e10bb85 four of the five audio vectors were `.malformed` and `nested_audio_containers` had no frames; on 1e49a56
    /// all five were `.unverified` with frames. A record with no boundary flag salvages Omi's sample fields again; its
    /// page stays `.unverified`, never strict `.audio`. A boundary record still salvages fields 4/5 only.
    func testOmiFieldOneFramesAreSalvagedOnlyOutsideBoundaryRecords() throws {
        let expectedFrames = ["single_fragment_audio_page": 8, "three_fragments_out_of_order": 24,
                              "nested_audio_containers": 6, "invalid_toc_interleaved": 3, "truncated_trailing_field": 8]
        for (name, count) in expectedFrames {
            let vector = try fixture(name)
            var parts: [UInt64: Data] = [:]
            for string in vector["packets"] as! [String] {
                let fields = Wire.prefix(hex(string)).fields
                let part = fields.first { $0.number == 2 }?.value ?? 0
                parts[part] = fields.first { $0.number == 4 }!.bytes!
            }
            let payload = parts.keys.sorted().reduce(Data()) { $0 + parts[$1]! }
            let buffer = Wire.prefix(payload).fields.first { $0.number == 2 }!.bytes!
            for page in [FlashPage(storageBuffer: buffer), FlashPage.trialPage(storageBuffer: buffer)] {
                XCTAssertEqual(page.classification, .unverified, name)
                XCTAssertEqual(page.frames.count, count, name)
            }
            // The same record behind a boundary flag is marker plus PCM: malformed, nothing salvaged.
            let flash = Wire.prefix(buffer).fields.first { $0.number == 6 }!.bytes!
            let chunk = Wire.prefix(flash).fields.first { $0.number == 3 }!.bytes!
            let record = Wire.prefix(chunk).fields.first { $0.number == 2 }!.bytes!
            for flag in [Wire.integer(8, 1), Wire.integer(9, 1), Wire.integer(9, 0)] {
                let marked = Wire.integer(2, 7) + Wire.integer(5, 100) + Wire.bytes(6, Wire.integer(1, 1_750_000_000_000)
                    + Wire.bytes(3, Wire.integer(1, 0) + Wire.bytes(2, flag + record)))
                for page in [FlashPage(storageBuffer: marked), FlashPage.trialPage(storageBuffer: marked)] {
                    XCTAssertEqual(page.classification, .malformed, name)
                    XCTAssertTrue(page.frames.isEmpty, name)
                }
            }
        }
        // A flagless sample record added to a strict real page makes it `.unverified`, never strict `.audio`.
        let toc = Data([0xb8]) + Data(repeating: 3, count: 39)
        var plain = RealPage()
        plain.statusChunks = false
        plain.numFrames = true
        XCTAssertEqual(FlashPage(storageBuffer: plain.bytes).classification, .audio)
        var withSamples = plain
        withSamples.boundary = .stop
        withSamples.boundaryRecord = Wire.bytes(1, toc)
        let salvaged = FlashPage(storageBuffer: withSamples.bytes)
        XCTAssertEqual(salvaged.classification, .unverified)
        XCTAssertEqual(salvaged.frames.count, 31)
        XCTAssertEqual(salvaged.frames.last, toc)
    }

    /// PR #15 round-4 review, P2 at FlashPage.swift:276. The wire-type table left out reserved field 6, which the pinned
    /// schema declares `bytes reserved_1 = 6` (pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f
    /// proto/flash_page.proto:24-31). A varint in field 6 beside a valid packet yielded a frame and an `.unverified`
    /// page; Keeper reported Complete with no evidence. Every declared field with another wire type is malformed.
    func testEveryDeclaredAudioFieldRequiresItsWireType() {
        func page(_ record: Data) -> Data {
            Wire.integer(2, 3) + Wire.integer(5, 100)
                + Wire.bytes(6, Wire.integer(1, 1_796_000_000_000) + Wire.bytes(3, Wire.integer(1, 40) + Wire.bytes(2, record)))
        }
        let packet = Data([0xb8]) + Data(repeating: 0, count: 39)
        let fixed32 = { (field: UInt64) in Wire.varint(field << 3 | 5) + Data([1, 0, 0, 0]) }
        let fixed64 = { (field: UInt64) in Wire.varint(field << 3 | 1) + Data(repeating: 0, count: 8) }
        // Field 6 as a varint, the reviewer's repro, and as fixed32/fixed64. Nothing in the record is salvaged.
        for wrong in [Wire.integer(6, 3), fixed32(6), fixed64(6)] {
            for raw in [page(wrong + Wire.bytes(4, packet)), page(Wire.bytes(4, packet) + wrong)] {
                for parsed in [FlashPage(storageBuffer: raw), FlashPage.trialPage(storageBuffer: raw)] {
                    XCTAssertEqual(parsed.classification, .malformed)
                    XCTAssertTrue(parsed.frames.isEmpty)
                }
            }
            let real = RealPage(boundary: .stop, boundaryRecord: wrong + Wire.integer(9, 1)).bytes
            XCTAssertEqual(FlashPage(storageBuffer: real).classification, .malformed)
            XCTAssertEqual(FlashPage.trialPage(storageBuffer: real).classification, .malformed)
        }
        // Field 6 as bytes is declared: beside a packet the page is playable but never strict `.audio`.
        let reserved = FlashPage(storageBuffer: page(Wire.bytes(6, Data([1, 2])) + Wire.bytes(4, packet) + Wire.integer(11, 1)))
        XCTAssertEqual(reserved.classification, .unverified)
        XCTAssertEqual(reserved.frames, [packet])
        // A record of reserved bytes alone holds no packet the schema allows to be missing.
        XCTAssertEqual(FlashPage(storageBuffer: page(Wire.bytes(6, Data([1, 2])))).classification, .malformed)
        // Every declared field, checked against the pinned schema: bytes fields reject a varint, varint fields reject
        // bytes, and both reject fixed32/fixed64, beside a packet that would otherwise yield.
        let bytesFields: [UInt64] = [1, 2, 3, 4, 5, 6, 7, 13]
        let varintFields: [UInt64] = [8, 9, 10, 11, 12]
        for field in bytesFields + varintFields {
            let host: UInt64 = field == 4 ? 5 : 4
            var wrongs = [fixed32(field), fixed64(field)]
            wrongs.append(bytesFields.contains(field) ? Wire.integer(field, 1) : Wire.bytes(field, Data([1])))
            for wrong in wrongs {
                XCTAssertEqual(FlashPage(storageBuffer: page(Wire.bytes(host, packet) + wrong)).classification, .malformed,
                               "field \(field)")
            }
        }
    }

    /// Round-2 review of 2cd3c62: a one-page window with flag value 2 beside a packet, plus an encrypted sibling
    /// record or a high-entropy log payload. The page reported `.suspectedEncrypted`, so Keeper archived it,
    /// reported Complete and qualified automation with no evidence. A recorded structural failure decides.
    func testStructuralFailureIsNeverMaskedByEncryptionOrEntropy() {
        let packet = Data([0xb8]) + Data(repeating: 0, count: 38)
        func page(_ records: Data...) -> Data {
            Wire.integer(2, 3) + Wire.integer(5, 100) + Wire.bytes(6, Wire.integer(1, 1_796_000_000_000) + records.reduce(Data(), +))
        }
        func audio(_ record: Data) -> Data { Wire.bytes(3, Wire.bytes(2, record)) }
        let corruptFlag = audio(Wire.integer(9, 2) + Wire.bytes(4, packet))
        let encryptedSibling = audio(Wire.bytes(13, Wire.bytes(2, Data(repeating: 77, count: 100))))
        let entropyLog = Wire.bytes(3, Wire.bytes(10, Data((0...255).map(UInt8.init))))
        let noPacket = audio(Wire.integer(10, 1))
        let cases: [(String, Data)] = [
            ("invalid flag beside an encrypted record", page(corruptFlag, encryptedSibling)),
            ("invalid flag beside a high-entropy log", page(corruptFlag, entropyLog)),
            ("encrypted record before an invalid flag", page(encryptedSibling, corruptFlag)),
            ("duplicate flag beside a high-entropy log", page(audio(Wire.integer(8, 1) + Wire.integer(8, 1)), entropyLog)),
            ("record with no packet beside a high-entropy log", page(noPacket, entropyLog)),
            ("truncated record beside an encrypted record", page(audio(Wire.bytes(4, packet).dropLast()), encryptedSibling)),
            ("truncated page with high entropy",
             Wire.integer(2, 3) + Wire.integer(5, 100) + Wire.bytes(6, Data((0..<1024).map { UInt8($0 % 256) }))),
        ]
        for (name, raw) in cases {
            for parsed in [FlashPage(storageBuffer: raw), FlashPage.trialPage(storageBuffer: raw)] {
                XCTAssertEqual(parsed.classification, .malformed, name)
            }
        }
        // Without a structural failure the heuristics still apply.
        for parse in [FlashPage.init(storageBuffer:), FlashPage.trialPage(storageBuffer:)] {
            let marked = parse(page(encryptedSibling))
            let log = parse(page(entropyLog))
            XCTAssertEqual(marked.classification, .suspectedEncrypted)
            XCTAssertEqual(log.classification, .suspectedEncrypted)
            XCTAssertTrue(marked.hasEncryptedAudioRecord)
            XCTAssertFalse(log.hasEncryptedAudioRecord)
            XCTAssertFalse(parse(page(audio(Wire.bytes(13, Data())))).hasEncryptedAudioRecord)
        }
        XCTAssertEqual(FlashPage(storageBuffer: page(audio(Wire.integer(9, 1)), encryptedSibling)).classification, .suspectedEncrypted)
    }

    func testArchivedBoundaryPageCannotEnterAnAckBoundary() throws {
        let parent = FileManager.default.temporaryDirectory.appending(path: "pendant-boundary-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: parent) }
        let backup = parent.appending(path: "backup")
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        let archive = try Archive(root: parent.appending(path: "primary"), backupRoot: backup, decodeVerified: { _, _ in true })
        defer { archive.close() }
        let scope = try PageScope(device: "synthetic-device", session: 7, epoch: "keeper")
        let plain = RealPage(index: 10, session: 7, statusChunks: false, numFrames: true)
        var marked = plain
        marked.index = 11
        marked.boundary = .stop
        try archive.capture(storageBuffer: plain.bytes, scope: scope, index: 10, day: "2026-12-02")
        try archive.capture(storageBuffer: marked.bytes, scope: scope, index: 11, day: "2026-12-02")
        let entry = try XCTUnwrap(archive.entries.first { $0.index == 11 })
        XCTAssertEqual(entry.classification, .unverified)
        XCTAssertFalse(entry.ackable)
        let boundary = archive.reverifyBoundary(scope: scope, oldest: 10, newest: 11)
        XCTAssertEqual(boundary.verifiedThrough, 10)
        XCTAssertEqual(boundary.blockedBy, .unsafePage(11, .unverified))
    }

    func testStorageFreeingRejectsBoundaryPagesAndAnOpenNewestCount() throws {
        let scope = try PageScope(device: "synthetic-device", session: 7, epoch: "keeper")
        var batch = StorageFreeingBatch(scope: scope, connection: UUID())
        batch.receive(Wire.bytes(2, RealPage(index: 11, session: 7, boundary: .stop, statusChunks: false, numFrames: true).bytes))
        XCTAssertNotNil(batch.rejection)

        // The December 2 status: 2799839...2799856 with 17 occupied slots. The phone's sync treats 2799856 as
        // the open page. Storage freeing keeps its one-slot-per-reported-index rule and refuses this status.
        func reply(free: UInt64) -> Data {
            let storage = Wire.integer(1, 2_799_839) + Wire.integer(2, 2_799_856) + Wire.integer(3, 7)
                + Wire.integer(4, free) + Wire.integer(5, 95_232)
            return Wire.bytes(5, Wire.bytes(5, storage) + Wire.integer(6, 0)) + Wire.bytes(6, Wire.integer(1, 9))
        }
        XCTAssertThrowsError(try StorageFreeingStatus(payload: reply(free: 95_215), scope: scope, connection: UUID(), requestID: 9)) {
            XCTAssertEqual($0 as? StorageFreeingError, .unexpectedStatus)
        }
        XCTAssertNoThrow(try StorageFreeingStatus(payload: reply(free: 95_214), scope: scope, connection: UUID(), requestID: 9))
    }
}
