import Foundation
import XCTest
@testable import PendantCore

func hex(_ string: String) -> Data {
    var data = Data()
    var cursor = string.startIndex
    while cursor < string.endIndex {
        let next = string.index(cursor, offsetBy: 2)
        data.append(UInt8(string[cursor..<next], radix: 16)!)
        cursor = next
    }
    return data
}

func synthetic(_ index: UInt32, session: UInt32 = 7, packet: Data? = nil, timestamp: UInt64? = 1_750_000_000_000) -> Data {
    let frame = packet ?? (Data([0xb8]) + Data(repeating: UInt8(index % 200), count: 39))
    let audio = Wire.bytes(4, frame) + Wire.integer(11, 1)
    let page = (timestamp.map { Wire.integer(1, $0) } ?? Data()) + Wire.bytes(3, Wire.integer(1, 0) + Wire.bytes(2, audio))
    return Wire.integer(2, UInt64(session)) + Wire.integer(4, UInt64(index)) + Wire.integer(5, UInt64(index)) + Wire.bytes(6, page)
}

func fixture(_ name: String) throws -> [String: Any] {
    let url = Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures")!
    return try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
}

private final class TestFiles: DurableFiles {
    let base = LocalFiles()
    var fail: ((String, URL) throws -> Void)?
    var after: ((String, URL) throws -> Void)?
    func read(_ url: URL) throws -> Data { try fail?("read", url); return try base.read(url) }
    func writeOnce(_ bytes: Data, to url: URL) throws { try fail?("write", url); try base.writeOnce(bytes, to: url); try after?("write", url) }
    func append(_ bytes: Data, through handle: FileHandle, at url: URL) throws { try fail?("append", url); try base.append(bytes, through: handle, at: url); try after?("append", url) }
}

private final class Rig {
    let parent: URL
    let root: URL
    let backup: URL
    let scope: PageScope
    let files = TestFiles()
    var archive: Archive
    init() throws {
        parent = FileManager.default.temporaryDirectory.appendingPathComponent("pendant-core-" + UUID().uuidString)
        root = parent.appendingPathComponent("primary")
        backup = parent.appendingPathComponent("backup")
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        scope = try PageScope(device: "synthetic-device", session: 7, epoch: "epoch-one")
        archive = try Archive(root: root, backupRoot: backup, files: files, decodeVerified: { _, _ in true })
    }
    deinit { archive.close(); try? FileManager.default.removeItem(at: parent) }
    func capture(_ index: UInt32, raw: Data? = nil) throws {
        try archive.capture(storageBuffer: raw ?? synthetic(index), scope: scope, index: index, day: "2026-10-30")
    }
    func boundary(_ newest: UInt32, oldest: UInt32 = 0) -> AckBoundary {
        archive.reverifyBoundary(scope: scope, oldest: oldest, newest: newest)
    }
    func reopen() throws {
        archive.close()
        archive = try Archive(root: root, backupRoot: backup, files: files, decodeVerified: { _, _ in true })
    }
}

final class WireTests: XCTestCase {
    func testCorrelatedStopStatusAcceptsOmittedOffModeAfterFragmentReassembly() throws {
        let status = Wire.bytes(5, Wire.bytes(5, Wire.integer(5, 20)) + Wire.integer(8, 1))
        let response = Wire.bytes(6, Wire.integer(1, 42))
        func fragment(_ sequence: UInt64, _ payload: Data) -> Data {
            Wire.integer(1, 7) + Wire.integer(2, sequence) + Wire.integer(3, 2) + Wire.bytes(4, payload)
        }
        var assembler = FragmentReassembler(allowUnindexedSingle: true)
        XCTAssertNil(try assembler.receive(fragment(0, status)))
        let reply = try XCTUnwrap(assembler.receive(fragment(1, response)))
        XCTAssertTrue(try TrialStorageSnapshot.confirmsBatchStopped(reply, requestID: 42))
        for uncorrelated in [status, response, reply + Wire.bytes(4, Data()), reply + Wire.bytes(2, Data())] {
            XCTAssertFalse(try TrialStorageSnapshot.confirmsBatchStopped(uncorrelated, requestID: 42))
        }
        XCTAssertFalse(try TrialStorageSnapshot.confirmsBatchStopped(reply, requestID: 43))
        XCTAssertFalse(try TrialStorageSnapshot.confirmsBatchStopped(Wire.bytes(5, Wire.integer(6, 1)) + response, requestID: 42))
        XCTAssertThrowsError(try TrialStorageSnapshot.confirmsBatchStopped(Wire.bytes(5, Wire.bytes(6, Data())) + response, requestID: 42))
        XCTAssertThrowsError(try TrialStorageSnapshot.confirmsBatchStopped(Wire.bytes(5, Wire.integer(6, 0) + Wire.integer(6, 0)) + response, requestID: 42))
    }

    func testImplicitOffRequiresFullStatusWithValidStorage() throws {
        let response = Wire.bytes(6, Wire.integer(1, 42))
        let storage = Wire.bytes(5, Wire.integer(5, 20))
        for hasAllFields in [Data(), Wire.integer(8, 0)] {
            let partial = storage + hasAllFields
            XCTAssertFalse(try TrialStorageSnapshot.confirmsBatchStopped(Wire.bytes(5, partial) + response, requestID: 42))
            XCTAssertTrue(try TrialStorageSnapshot.confirmsBatchStopped(Wire.bytes(5, partial + Wire.integer(6, 0)) + response, requestID: 42))
        }
        XCTAssertTrue(try TrialStorageSnapshot.confirmsBatchStopped(Wire.bytes(5, storage + Wire.integer(8, 1)) + response, requestID: 42))
        XCTAssertFalse(try TrialStorageSnapshot.confirmsBatchStopped(Wire.bytes(5, Wire.integer(8, 1)) + response, requestID: 42))
    }

    func testStopStatusRejectsEmptyOrWrongDeviceStatusInsideValidEnvelope() throws {
        let response = Wire.bytes(6, Wire.integer(1, 42))
        XCTAssertFalse(try TrialStorageSnapshot.confirmsBatchStopped(Wire.bytes(5, Data()) + response, requestID: 42))
        XCTAssertFalse(try TrialStorageSnapshot.confirmsBatchStopped(Wire.bytes(5, Wire.bytes(5, Data())) + response, requestID: 42))
        for malformed in [Wire.integer(5, 1), Wire.integer(10, 1), Wire.integer(8, 2), Wire.bytes(9, Wire.bytes(5, Data()))] {
            XCTAssertThrowsError(try TrialStorageSnapshot.confirmsBatchStopped(Wire.bytes(5, malformed) + response, requestID: 42))
        }
    }

    func testMatchingRequestCannotAuthorizeMalformedNestedStorageState() throws {
        let response = Wire.bytes(6, Wire.integer(1, 42))
        let malformed = Wire.bytes(5, Wire.bytes(1, Data()) + Wire.integer(5, 20))
        for mode in [Data(), Wire.integer(6, 0)] {
            let reply = Wire.bytes(5, malformed + mode) + response
            XCTAssertFalse(try TrialStorageSnapshot.confirmsBatchStopped(reply, requestID: 43))
            XCTAssertThrowsError(try TrialStorageSnapshot.confirmsBatchStopped(reply, requestID: 42))
        }
    }

    func testVarintRoundTripIncludingMaximumAndDataSlices() throws {
        for value: UInt64 in [0, 1, 127, 128, 16384, UInt64(UInt32.max), UInt64.max] {
            let encoded = Wire.varint(value)
            var offset = 0
            XCTAssertEqual(try Wire.readVarint(encoded, &offset), value)
            XCTAssertEqual(offset, encoded.count)
        }
        let data = Data([0, 8, 42]).dropFirst()
        XCTAssertEqual(try Wire.fields(data).first?.value, 42)
    }

    func testMalformedVarintsAndLengthsFailClosed() {
        for data in [Data([0x80]), Data(repeating: 0xff, count: 10), Data([0x80, 0]),
                     Data([0]), Data([0x0a, 0xff, 0x7f]), Data([0x0b])] {
            XCTAssertThrowsError(try Wire.fields(data), "\(data as NSData)")
        }
    }

    func testFragmentReorderingReplayAndConflicts() throws {
        func packet(_ seq: UInt64, _ bytes: Data, count: UInt64 = 3) -> Data {
            Wire.integer(1, 55) + Wire.integer(2, seq) + Wire.integer(3, count) + Wire.bytes(4, bytes)
        }
        var assembler = FragmentReassembler()
        XCTAssertNil(try assembler.receive(packet(2, Data([3]))))
        XCTAssertNil(try assembler.receive(packet(0, Data([1]))))
        XCTAssertNil(try assembler.receive(packet(0, Data([1]))))
        XCTAssertEqual(try assembler.receive(packet(1, Data([2]))), Data([1, 2, 3]))
        XCTAssertNil(try assembler.receive(packet(0, Data([1]))))
        XCTAssertThrowsError(try assembler.receive(packet(0, Data([9]))))
        XCTAssertThrowsError(try assembler.receive(packet(1, Data([2]))))
        XCTAssertThrowsError(try Fragment(packet: packet(3, Data())))
        XCTAssertThrowsError(try Fragment(packet: packet(0, Data(), count: 0)))
        XCTAssertThrowsError(try Fragment(packet: packet(0, Data(), count: 257)))
    }

    /// PR #30 re-review: dropping unfinished messages reports each one, structurally and without parsing it, and leaves the reassembler as a new one would be: a later piece of a dropped message never completes it, and
    /// a poisoned group ID is usable again.
    func testDiscardUnfinishedReportsEachDroppedMessage() throws {
        func packet(_ index: UInt64, _ seq: UInt64, _ count: UInt64, _ bytes: Data) -> Data {
            Wire.integer(1, index) + Wire.integer(2, seq) + Wire.integer(3, count) + Wire.bytes(4, bytes)
        }
        let message = Wire.bytes(2, synthetic(7)) + Wire.bytes(2, synthetic(8))
        let cut = message.count - 3
        var assembler = FragmentReassembler()
        XCTAssertNil(try assembler.receive(packet(4, 0, 2, Data(message.prefix(cut)))))
        XCTAssertNil(try assembler.receive(packet(6, 1, 3, Data([1, 2]))))
        XCTAssertNil(try assembler.receive(packet(9, 0, 2, Data([1]))))
        XCTAssertThrowsError(try assembler.receive(packet(9, 0, 3, Data([1])))) // Poisons group 9.
        let dropped = assembler.discardUnfinished()
        XCTAssertEqual(dropped, [
            FragmentReassembler.Unfinished(index: 4, received: 1, count: 2, bytes: cut),
            FragmentReassembler.Unfinished(index: 6, received: 1, count: 3, bytes: 2),
        ])
        XCTAssertEqual(assembler.discardUnfinished(), [])
        XCTAssertNil(try assembler.receive(packet(4, 1, 2, Data(message.suffix(from: message.startIndex + cut)))),
                     "the dropped message's last piece completes nothing")
        XCTAssertEqual(try assembler.receive(packet(9, 0, 1, Data([5]))), Data([5]), "group 9 is no longer poisoned")
    }

    func testFragmentCountMismatchAndMessageCapacity() throws {
        var assembler = FragmentReassembler()
        func packet(_ index: UInt64, _ count: UInt64) -> Data {
            Wire.integer(1, index) + Wire.integer(2, 0) + Wire.integer(3, count) + Wire.bytes(4, Data())
        }
        XCTAssertNil(try assembler.receive(packet(0, 2)))
        XCTAssertThrowsError(try assembler.receive(packet(0, 3)))
        for i: UInt64 in 1...64 { XCTAssertNil(try assembler.receive(packet(i, 2))) }
        XCTAssertThrowsError(try assembler.receive(packet(65, 2)))
    }

    func testOmittedFragmentSequenceDefaultsToZeroButRequiresValidEnvelope() throws {
        let first = Wire.integer(1, 20) + Wire.integer(3, 2) + Wire.bytes(4, Data([1]))
        let second = Wire.integer(1, 20) + Wire.integer(2, 1) + Wire.integer(3, 2) + Wire.bytes(4, Data([2]))
        var reassembler = FragmentReassembler()
        XCTAssertNil(try reassembler.receive(second))
        XCTAssertEqual(try reassembler.receive(first), Data([1, 2]))
        XCTAssertThrowsError(try Fragment(packet: first + Wire.bytes(2, Data([0]))))
        XCTAssertThrowsError(try Fragment(packet: first + Wire.integer(2, 0) + Wire.integer(2, 0)))
        XCTAssertThrowsError(try Fragment(packet: Wire.integer(3, 1) + Wire.bytes(4, Data([1]))))
        XCTAssertThrowsError(try Fragment(packet: Wire.integer(1, 20) + Wire.bytes(4, Data([1]))))
    }

    func testDefaultIndexForStandaloneTrialRepliesDoesNotDisturbMultipartGroups() throws {
        var decoder = FragmentReassembler(allowUnindexedSingle: true)
        let first = Wire.integer(1, 0) + Wire.integer(3, 2) + Wire.bytes(4, Data([1]))
        let last = Wire.integer(1, 0) + Wire.integer(2, 1) + Wire.integer(3, 2) + Wire.bytes(4, Data([2]))
        let standalone = Wire.integer(3, 1) + Wire.bytes(4, Data([42]))
        XCTAssertNil(try decoder.receive(first))
        XCTAssertEqual(try decoder.receive(standalone), Data([42]))
        XCTAssertEqual(try decoder.receive(last), Data([1, 2]))
        XCTAssertThrowsError(try decoder.receive(Wire.bytes(1, Data()) + standalone))
        XCTAssertThrowsError(try decoder.receive(Wire.integer(3, 2) + Wire.bytes(4, Data([1]))))
    }

    func testStorageStatusDefaultsAndRejectsConflictingEnvelopes() throws {
        let full = Wire.integer(1, 1) + Wire.integer(2, 9) + Wire.integer(3, 7) + Wire.integer(5, 100)
        let direct = Wire.bytes(5, Wire.bytes(5, full))
        let alternate = Wire.bytes(4, Wire.bytes(5, Wire.bytes(5, full)))
        let status = try StorageState(payload: direct)
        XCTAssertEqual(status.freePages, 0)
        XCTAssertEqual(status.totalPages, 100)
        XCTAssertEqual(status, try StorageState(payload: alternate))
        let zero = try StorageState(payload: Wire.bytes(5, Wire.bytes(5, Wire.integer(5, 100))))
        XCTAssertEqual(zero.oldest, 0)
        XCTAssertEqual(zero.newest, 0)
        XCTAssertEqual(zero.session, 0)
        let other = Wire.integer(1, 4) + Wire.integer(2, 9) + Wire.integer(3, 8) + Wire.integer(5, 100)
        let conflicting = Wire.bytes(4, Wire.bytes(5, Wire.bytes(5, other)))
        for payload in [direct + conflicting, conflicting + direct, direct + alternate] {
            XCTAssertThrowsError(try StorageState(payload: payload)) { error in
                XCTAssertEqual(error as? CoreError, .conflict)
            }
        }
        for value in [UInt64(Int32.max) + 1, UInt64(UInt32.max), UInt64.max] {
            let badNewest = Wire.integer(2, value) + Wire.integer(5, 100)
            XCTAssertThrowsError(try StorageState(payload: Wire.bytes(5, Wire.bytes(5, badNewest))))
        }
        let badFree = full + Wire.bytes(4, Data([0]))
        XCTAssertThrowsError(try StorageState(payload: Wire.bytes(5, Wire.bytes(5, badFree))))
        XCTAssertThrowsError(try StorageState(payload: Wire.bytes(5, Wire.bytes(5, Data()))))
    }

    func testFlashPageRejectsOutOfRangeSignedIdentity() {
        let maximum = UInt32(Int32.max)
        XCTAssertEqual(FlashPage(storageBuffer: synthetic(maximum, session: maximum)).index, maximum)
        for raw in [synthetic(maximum + 1), synthetic(0, session: maximum + 1), synthetic(UInt32.max)] {
            let page = FlashPage(storageBuffer: raw)
            XCTAssertEqual(page.raw, raw)
            XCTAssertNil(page.index)
            XCTAssertEqual(page.classification, .malformed)
        }
    }

    func testGoldenCommandVectorsExceptCompiledOutAck() throws {
        let vectors = try fixture("encoders")["vectors"] as! [[String: Any]]
        var checked = 0
        for vector in vectors {
            let name = vector["name"] as! String
            if name.hasPrefix("msg7") { continue } // Negative compiler test covers this API.
            let command: CommandPolicy
            if name.hasPrefix("msg6") { command = .setTime(milliseconds: (vector["timestampMs"] as! NSNumber).uint64Value) }
            else if name.hasPrefix("msg21") { command = .getStatus }
            else { command = .downloadPages(batch: vector["batchMode"] as! Bool, realtime: vector["realTime"] as! Bool) }
            XCTAssertEqual(try command.encode(messageIndex: (vector["messageIndex"] as! NSNumber).uint32Value,
                                               requestID: (vector["requestId"] as! NSNumber).uint64Value), hex(vector["hex"] as! String))
            checked += 1
        }
        XCTAssertEqual(checked, 6)
        XCTAssertThrowsError(try CommandPolicy.getStatus.encode(messageIndex: 0, requestID: 0))
        XCTAssertThrowsError(try CommandPolicy.downloadPages(batch: true, realtime: true).encode(messageIndex: 0, requestID: 1))
    }

    func testEveryGoldenReceiveFixtureAndConservativeRejection() throws {
        let names = ["single_fragment_audio_page", "three_fragments_out_of_order", "diagnostic_page_no_audio",
                     "nested_audio_containers", "invalid_toc_interleaved", "device_status", "truncated_trailing_field",
                     "audio_page_zero_frames", "overflow_varint_length", "fixed64_fields_page", "unknown_wiretype_page"]
        for name in names {
            let vector = try fixture(name)
            var assembler = FragmentReassembler()
            var buffers: [Data] = []
            var status: StorageState?
            for string in vector["packets"] as! [String] {
                let packet = hex(string)
                if name == "truncated_trailing_field" {
                    // Original Omi salvages a valid prefix of a malformed outer wrapper.
                    // Production RX rejects it; still exercise the inner golden frame vectors.
                    XCTAssertThrowsError(try assembler.receive(packet))
                    let payload = Wire.prefix(packet).fields.first { $0.number == 4 }!.bytes!
                    buffers += try FlashPage.storageBuffers(in: payload)
                } else if let payload = try assembler.receive(packet) {
                    buffers += try FlashPage.storageBuffers(in: payload)
                    status = try? StorageState(payload: payload)
                }
            }
            let pages = buffers.map { FlashPage(storageBuffer: $0) }
            let expected = vector["expectedPages"] as! [[String: Any]]
            if !expected.isEmpty {
                XCTAssertEqual(pages.count, expected.count, name)
                for (page, expected) in zip(pages, expected) {
                    XCTAssertEqual(page.index, (expected["index"] as! NSNumber).uint32Value, name)
                    XCTAssertEqual(page.session, (expected["session"] as! NSNumber).uint32Value, name)
                    XCTAssertEqual(page.timestampMilliseconds, (expected["timestampMs"] as! NSNumber).uint64Value, name)
                    XCTAssertEqual(page.frames, (expected["frames"] as! [String]).map(hex), name)
                }
            } else { XCTAssertTrue(pages.allSatisfy { $0.frames.isEmpty }, name) }
            XCTAssertTrue(pages.allSatisfy { $0.classification != .audio }, "Ambiguous golden schema must block: \(name)")
            if let expected = vector["expectedStorageState"] as? [String: Any] {
                XCTAssertEqual(status?.oldest, (expected["oldest_flash_page"] as! NSNumber).uint32Value)
                XCTAssertEqual(status?.newest, (expected["newest_flash_page"] as! NSNumber).uint32Value)
                XCTAssertEqual(status?.session, (expected["current_storage_session"] as! NSNumber).uint32Value)
                XCTAssertEqual(status?.freePages, (expected["free_capture_pages"] as! NSNumber).uint64Value)
                XCTAssertEqual(status?.totalPages, (expected["total_capture_pages"] as! NSNumber).uint64Value)
            }
        }
    }

    func testKnownSchemaAndEncryptionAreNotConfusedWithHeuristics() throws {
        let raw = synthetic(42)
        let page = FlashPage(storageBuffer: raw)
        XCTAssertEqual(page.raw, raw)
        XCTAssertEqual(page.classification, .audio)
        XCTAssertEqual(page.frames.count, 1)
        let encrypted = Wire.bytes(3, Wire.bytes(2, Wire.bytes(13, Wire.bytes(2, Data(repeating: 0xff, count: 40)))))
        let storage = Wire.integer(2, 7) + Wire.integer(5, 42) + Wire.bytes(6, encrypted)
        XCTAssertEqual(FlashPage(storageBuffer: storage).classification, .suspectedEncrypted)
        // Field 13 is an EncryptedBytes message (pinned flash_page.proto:14-20). Opaque bytes there are malformed.
        let opaque = Wire.bytes(3, Wire.bytes(2, Wire.bytes(13, Data(repeating: 0xff, count: 40))))
        XCTAssertEqual(FlashPage(storageBuffer: Wire.integer(2, 7) + Wire.integer(5, 42) + Wire.bytes(6, opaque)).classification,
                       .malformed)
        XCTAssertNotEqual(FlashPage(storageBuffer: synthetic(1, packet: Data([0xb0]) + Data(repeating: 0, count: 39))).classification, .audio)
        let unknown = raw + Wire.integer(99, 1)
        XCTAssertEqual(FlashPage(storageBuffer: unknown).classification, .unverified)
        XCTAssertNotEqual(FlashPage(storageBuffer: raw + Wire.integer(4, 99)).classification, .audio)
        XCTAssertNotEqual(FlashPage(storageBuffer: raw + Wire.bytes(3, Data([1]))).classification, .audio)
    }
}

final class ArchiveTests: XCTestCase {
    func testRepeatedCalendarDayChecksStillRejectInvalidDatesAndPaths() throws {
        let r = try Rig()
        try r.capture(10)
        let entry = try XCTUnwrap(r.archive.entries.first)
        func path(_ day: String) throws -> URL {
            let name = "raw/\(day)/\(entry.scope.directoryName)/10.page"
            return try r.archive.rawURL(name, in: r.root, scope: entry.scope, index: 10)
        }
        for _ in 0..<3 {
            XCTAssertNoThrow(try path("2024-02-29"))
            XCTAssertNoThrow(try path("2024-02-29"))
            for bad in ["2023-02-29", "2024-02-30", "2024/02/29", "2024-2-029", "2024-02-29 ", "../", "2024-０2-29"] {
                XCTAssertThrowsError(try path(bad))
            }
            XCTAssertNoThrow(try path("2025-01-01"))
        }
        XCTAssertThrowsError(try r.archive.rawURL(entry.rawPath, in: r.root, scope: entry.scope, index: 11))
    }

    func testContiguousBoundaryStartsAtDeviceOldestAndSurvivesRestart() throws {
        let r = try Rig()
        try r.capture(12); try r.capture(10)
        XCTAssertEqual(r.boundary(12, oldest: 10).token?.upTo, 10)
        XCTAssertEqual(r.boundary(12, oldest: 10).blockedBy, .missing(11))
        try r.capture(11)
        XCTAssertEqual(r.boundary(12, oldest: 10).token?.upTo, 12)
        XCTAssertNil(r.boundary(12, oldest: 10).blockedBy)
        try r.reopen()
        XCTAssertEqual(r.boundary(12, oldest: 10).token?.upTo, 12)
        XCTAssertNil(r.boundary(12).token)
    }

    func testEveryUnsafePageBlocksWhileRawBytesRemain() throws {
        let malformed = Data([0xff, 0xff])
        let empty = Wire.integer(2, 7) + Wire.integer(5, 1) + Wire.bytes(6, Wire.integer(1, 500))
        let encryptedPage = Wire.integer(1, 500) + Wire.bytes(3, Wire.bytes(2, Wire.bytes(13, Data(repeating: 1, count: 40))))
        let encrypted = Wire.integer(2, 7) + Wire.integer(5, 1) + Wire.bytes(6, encryptedPage)
        let unknown = synthetic(1) + Wire.integer(90, 2)
        let highEntropy = Wire.integer(2, 7) + Wire.integer(5, 1) + Wire.bytes(6, Data((0..<1024).map { UInt8($0 % 256) }))
        for raw in [malformed, empty, encrypted, unknown, highEntropy] {
            let r = try Rig()
            try r.capture(0); try r.capture(1, raw: raw); try r.capture(2)
            XCTAssertEqual(r.boundary(2).token?.upTo, 0)
            XCTAssertNotNil(r.boundary(2).blockedBy)
            XCTAssertEqual(r.archive.entries.count, 3)
            let entry = r.archive.entries[1]
            XCTAssertTrue(entry.verified)
            XCTAssertFalse(entry.ackable)
            XCTAssertEqual(try Data(contentsOf: r.root.appendingPathComponent(entry.rawPath)), raw)
        }
    }

    func testIdenticalReplayIsIdempotentAndConflictIsPermanent() throws {
        let r = try Rig()
        try r.capture(0); try r.capture(0)
        XCTAssertEqual(r.archive.entries.count, 1)
        XCTAssertThrowsError(try r.capture(0, raw: synthetic(0, packet: Data([0xf8]) + Data(repeating: 8, count: 39))))
        XCTAssertNil(r.boundary(0).token)
        try r.reopen()
        XCTAssertNil(r.boundary(0).token)
        XCTAssertEqual(try Data(contentsOf: r.root.appendingPathComponent("raw/2026-10-30/\(r.scope.directoryName)/0.page")), synthetic(0))
    }

    func testPreservedEvidenceAllowsLaterCapturesButBlocksAckAfterReopen() throws {
        for conflictingReplay in [true, false] {
            let r = try Rig()
            try r.capture(0)
            XCTAssertNotNil(r.boundary(0).token)
            try r.archive.preserveUnverifiedCapture(Data([0xff]), index: 0, conflictingReplay: conflictingReplay)
            try r.capture(1)
            XCTAssertEqual(r.archive.entries.count, 2)
            XCTAssertNil(r.boundary(1).token)
            try r.reopen()
            XCTAssertEqual(r.archive.entries.count, 2)
            XCTAssertNil(r.boundary(1).token)
        }
    }

    func testSessionEpochAndDeviceIsolationAndWrapFailClosed() throws {
        let r = try Rig()
        let last = UInt32(Int32.max)
        try r.capture(last)
        XCTAssertEqual(r.boundary(last, oldest: last).token?.upTo, last)
        XCTAssertEqual(r.boundary(0, oldest: last).blockedBy, .wrapOrInvalidRange)
        for scope in [try PageScope(device: "other-device", session: 7, epoch: "epoch-one"),
                      try PageScope(device: "synthetic-device", session: 8, epoch: "epoch-one"),
                      try PageScope(device: "synthetic-device", session: 7, epoch: "epoch-two")] {
            XCTAssertNil(r.archive.reverifyBoundary(scope: scope, oldest: last, newest: last).token)
        }
        let nextEpoch = try PageScope(device: r.scope.device, session: 7, epoch: "epoch-two")
        try r.archive.capture(storageBuffer: synthetic(0), scope: nextEpoch, index: 0, day: "2026-10-30")
        XCTAssertEqual(r.archive.reverifyBoundary(scope: nextEpoch, oldest: 0, newest: 0).token?.upTo, 0)
        XCTAssertNil(r.boundary(0).token)
    }

    func testBoundaryArithmeticAtMaximumUnsignedIndex() throws {
        let scope = try PageScope(device: "test-device", session: 7, epoch: "one")
        let boundary = AckBoundary.evaluate(scope: scope, oldest: UInt32.max, newest: UInt32.max,
                                            checkpoint: nil, issueToken: true) { index in
            XCTAssertEqual(index, UInt32.max)
            return nil
        }
        XCTAssertEqual(boundary.token?.upTo, UInt32.max)
    }

    func testFailedLedgerWriteStaysFaultedAcrossReopen() throws {
        let r = try Rig()
        r.files.fail = { operation, _ in if operation == "append" { throw CoreError.storageFailure } }
        XCTAssertThrowsError(try r.capture(0))
        XCTAssertTrue(r.archive.entries.isEmpty)
        XCTAssertNil(r.boundary(0).token)
        r.files.fail = nil
        try r.reopen()
        XCTAssertNil(r.boundary(0).token)
        XCTAssertEqual(r.archive.state, .faulted(.io))
    }

    func testPartialLedgerLineRecoversWithoutTruncatingEvidence() throws {
        let r = try Rig()
        try r.capture(0)
        r.archive.close()
        let url = r.root.appendingPathComponent("ledger/ledger.jsonl")
        let broken = Data("{\"partial\":".utf8)
        try broken.write(to: url)
        try r.reopen()
        XCTAssertEqual(r.archive.state, .ready)
        XCTAssertEqual(r.boundary(0).token?.upTo, 0)
        XCTAssertEqual(try Data(contentsOf: url), broken)
        XCTAssertEqual(try Data(contentsOf: r.root.appendingPathComponent("recovery/ledger/ledger.jsonl.torn")), broken)
    }

    func testInjectedInterruptionsAtDurabilityStagesRecoverConservatively() throws {
        for stage in ["primary", "backup", "ledger"] {
            let r = try Rig()
            r.files.after = { operation, url in
                if (stage == "primary" && operation == "write" && url.path.hasPrefix(r.root.path)) ||
                   (stage == "backup" && operation == "write" && url.path.hasPrefix(r.backup.path)) ||
                   (stage == "ledger" && operation == "append") { throw CoreError.storageFailure }
            }
            XCTAssertThrowsError(try r.capture(0))
            XCTAssertNil(r.boundary(0).token)
            r.files.after = nil
            try r.reopen()
            XCTAssertEqual(r.archive.state, .faulted(.io))
            XCTAssertNil(r.boundary(0).token)
        }
    }

    func testScopeDirectoryNamesCannotAliasAndLegacyWriterFaultIsPreserved() throws {
        let one = try PageScope(device: "foo-7", session: 7, epoch: "one")
        let two = try PageScope(device: "foo", session: 7, epoch: "7-one")
        XCTAssertNotEqual(one.directoryName, two.directoryName)
        let r = try Rig()
        r.archive.close()
        try FileManager.default.createDirectory(at: r.root.appendingPathComponent(".writer-lock"), withIntermediateDirectories: false)
        XCTAssertEqual(try Archive(root: r.root, backupRoot: r.backup).state, .faulted(.legacyWriter))
    }

    func testConflictFaultPersistsEvenIfConflictEvidenceCannotBeWritten() throws {
        let r = try Rig()
        try r.capture(0)
        r.files.fail = { operation, url in
            if operation == "write" && url.path.contains("/quarantine/") { throw CocoaError(.fileWriteOutOfSpace) }
        }
        XCTAssertThrowsError(try r.capture(0, raw: synthetic(0, packet: Data([0xf8]) + Data(repeating: 5, count: 39))))
        r.archive.close()
        r.files.fail = nil
        XCTAssertTrue(FileManager.default.fileExists(atPath: r.root.appendingPathComponent(".fault").path))
        XCTAssertEqual(try Archive(root: r.root, backupRoot: r.backup).state, .faulted(.conflictingReplay))
    }

    func testDiskFullFaultPersistsAndCanRetryWithoutLosingEarlierEvidence() throws {
        let r = try Rig()
        try r.capture(0)
        r.files.fail = { operation, url in
            if operation == "write" && url.pathExtension == "page" { throw CocoaError(.fileWriteOutOfSpace) }
        }
        XCTAssertThrowsError(try r.capture(1))
        XCTAssertEqual(r.archive.state, .faulted(.diskFull))
        try r.reopen()
        XCTAssertEqual(r.archive.state, .faulted(.diskFull))
        r.files.fail = nil
        try r.archive.retryAfterFreeingSpace()
        XCTAssertEqual(r.archive.state, .ready)
        XCTAssertEqual(r.boundary(1).token?.upTo, 0)
        XCTAssertEqual(r.boundary(1).blockedBy, .missing(1))
        try r.capture(1)
        XCTAssertEqual(r.boundary(1).token?.upTo, 1)
    }

    func testCorruptRawBackupAndLedgerAreDetectedAtBoundary() throws {
        for target in ["primary", "backup", "ledger"] {
            let r = try Rig()
            try r.capture(0)
            let entry = r.archive.entries[0]
            let logs = try FileManager.default.contentsOfDirectory(at: r.root.appendingPathComponent("ledger"), includingPropertiesForKeys: nil)
            let url = target == "ledger" ? try XCTUnwrap(logs.first { $0.pathExtension == "jsonl" }) :
                (target == "primary" ? r.root : r.backup).appendingPathComponent(entry.rawPath)
            try Data("damaged".utf8).write(to: url)
            XCTAssertNil(r.boundary(0).token, target)
        }
    }

    func testBackupDisappearsOrWasNeverConfigured() throws {
        let r = try Rig()
        try r.capture(0)
        try FileManager.default.moveItem(at: r.backup, to: r.parent.appendingPathComponent("unmounted"))
        XCTAssertNil(r.boundary(0).token)
        XCTAssertThrowsError(try r.capture(1))
        r.archive.close()
        let withoutBackup = try Archive(root: r.parent.appendingPathComponent("no-backup"), backupRoot: nil)
        defer { withoutBackup.close() }
        try withoutBackup.capture(storageBuffer: synthetic(0), scope: r.scope, index: 0, day: "2026-10-30")
        XCTAssertEqual(withoutBackup.boundary(scope: r.scope, oldest: 0, newest: 0).blockedBy, .backupUnavailable(0))
    }

    func testFullDiskLockedFilesAndReadbackFailureNeverCommitOrAdvance() throws {
        for mode in ["disk", "locked", "readback", "backup"] {
            let r = try Rig()
            r.files.fail = { operation, url in
                if mode == "disk" && operation == "write" { throw CocoaError(.fileWriteOutOfSpace) }
                if mode == "locked" && operation == "append" { throw CocoaError(.fileWriteNoPermission) }
                if mode == "readback" && operation == "write" && url.pathExtension == "page" { throw CoreError.storageFailure }
                if mode == "backup" && operation == "write" && url.path.hasPrefix(r.backup.path) { throw CoreError.storageFailure }
            }
            XCTAssertThrowsError(try r.capture(0), mode)
            XCTAssertNil(r.boundary(0).token, mode)
            XCTAssertTrue(r.archive.entries.isEmpty, mode)
            r.files.fail = nil
        }
    }

    func testPathTraversalSymlinksIdentityMismatchAndSecondWriterFailClosed() throws {
        let r = try Rig()
        XCTAssertThrowsError(try PageScope(device: "../outside", session: 7, epoch: "one"))
        XCTAssertThrowsError(try PageScope(device: "a", session: 7, epoch: ".."))
        XCTAssertThrowsError(try Archive(root: r.root, backupRoot: r.backup))
        XCTAssertThrowsError(try Archive(root: r.parent.appendingPathComponent("nested"),
                                        backupRoot: r.parent.appendingPathComponent("nested/backup")))
        XCTAssertThrowsError(try r.archive.capture(storageBuffer: synthetic(0), scope: r.scope, index: 0, day: "2026-02-30"))
        try r.capture(0, raw: synthetic(0, session: 8))
        XCTAssertNil(r.boundary(0).token)
        let link = r.parent.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: r.root)
        XCTAssertThrowsError(try Archive(root: link, backupRoot: r.backup))
    }

    func testTenThousandPageSyntheticRunNeverCrossesUnverifiedGap() throws {
        let r = try Rig()
        let gap: UInt32 = 5_013
        // Reverse delivery exercises reordering, rather than a max(index) watermark.
        for index in (UInt32(0)..<10_000).reversed() where index != gap { try r.capture(index) }
        XCTAssertEqual(r.archive.entries.count, 9_999)
        let boundary = r.boundary(9_999)
        XCTAssertEqual(boundary.token?.upTo, gap - 1)
        XCTAssertEqual(boundary.blockedBy, .missing(gap))
        let verified = Set(r.archive.entries.filter { $0.verified && $0.ackable && $0.backupVerified }.map(\.index))
        for index in UInt32(0)...boundary.token!.upTo { XCTAssertTrue(verified.contains(index)) }
        try r.capture(gap)
        XCTAssertEqual(r.archive.entries.count, 10_000)
        XCTAssertEqual(r.boundary(9_999).token?.upTo, 9_999)
        // No ACK bytes exist in this build; boundary tokens are logical test output only.
    }
}

final class FormatAndSafetyTests: XCTestCase {
    private var packageRoot: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }

    func testSHA256PublishedVectors() {
        XCTAssertEqual(SHA256.hex(Data()), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(SHA256.hex(Data("abc".utf8)), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(SHA256.hex(Data(repeating: 97, count: 1_000_000)), "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0")
    }

    func testOggLacingChecksumsGranulesAndOfflineSilenceOutput() throws {
        let r = try Rig()
        // RFC 6716's common 20 ms comfort-noise/silence packet; entirely synthetic.
        let frames = [Data](repeating: Data([0xf8, 0xff, 0xfe]), count: 50)
        let url = try r.archive.writeAudio(frames: frames, scope: r.scope, day: "2026-10-30", time: "140000", firstIndex: 0, lastIndex: 49)
        let output = try Data(contentsOf: url)
        XCTAssertEqual(Data(output[28..<36]), Data("OpusHead".utf8))
        XCTAssertEqual(Data(output[36..<47]), Data([1, 1, 0, 0, 0x80, 0x3e, 0, 0, 0, 0, 0]))
        try validateOgg(output, frameCount: 50)
        for size in [254, 255, 256, 510, 1275] {
            let packet = Data([0xb8]) + Data(repeating: 1, count: size - 1)
            let data = try OggOpus.mux(frames: [packet])
            try validateOgg(data, frameCount: 1)
        }
        XCTAssertThrowsError(try OggOpus.mux(frames: []))
        XCTAssertThrowsError(try OggOpus.mux(frames: [Data([0xb0, 0, 0])]))
        // Optional external integration runner uses the identical deterministic mux output.
        if let destination = ProcessInfo.processInfo.environment["PENDANT_SYNTHETIC_OGG"] {
            try output.write(to: URL(fileURLWithPath: destination), options: .withoutOverwriting)
        }
    }

    private func validateOgg(_ data: Data, frameCount: Int) throws {
        var offset = 0
        var pageIndex = 0
        while offset < data.count {
            XCTAssertEqual(Data(data[offset..<offset + 4]), Data("OggS".utf8))
            let count = Int(data[offset + 26])
            let laces = Array(data[offset + 27..<offset + 27 + count])
            let length = 27 + count + laces.reduce(0) { $0 + Int($1) }
            var page = Data(data[offset..<offset + length])
            func le(_ start: Int, _ count: Int) -> UInt64 { (0..<count).reduce(0) { $0 | UInt64(page[start + $1]) << (8 * $1) } }
            XCTAssertEqual(le(18, 4), UInt64(pageIndex))
            XCTAssertEqual(le(6, 8), pageIndex < 2 ? 0 : UInt64(pageIndex - 1) * 960)
            XCTAssertEqual(page[5], pageIndex == 0 ? 2 : (pageIndex == frameCount + 1 ? 4 : 0))
            XCTAssertLessThan(laces.last!, 255)
            let saved = le(22, 4)
            page.replaceSubrange(22..<26, with: [0, 0, 0, 0])
            // Independent bitwise polynomial division, rather than calling the mux's CRC.
            var polynomial: UInt64 = 0
            for byte in page {
                polynomial ^= UInt64(byte) << 24
                for _ in 0..<8 {
                    polynomial <<= 1
                    if polynomial & 0x1_0000_0000 != 0 { polynomial ^= 0x1_04c11db7 }
                }
            }
            XCTAssertEqual(UInt64(UInt32(truncatingIfNeeded: polynomial)), saved)
            offset += length; pageIndex += 1
        }
        XCTAssertEqual(pageIndex, frameCount + 2)
    }

    func testSourcesHaveNoForbiddenCommandsNetworkingOrDependencies() throws {
        let sources = packageRoot.appendingPathComponent("Sources")
        try assertSafeSources(at: sources, imports: ["Foundation", "Darwin", "Glibc", "PendantFileProtection"], probe: false)
        let trial = packageRoot.deletingLastPathComponent().appendingPathComponent("PendantTrial/App")
        try assertSafeSources(at: trial, imports: ["Foundation", "CoreBluetooth", "Combine", "CryptoKit",
                                                  "SwiftUI", "UIKit", "PendantCore"], probe: false, trial: true)
        let keeper = packageRoot.deletingLastPathComponent().appendingPathComponent("PendantKeeper/App")
        try assertSafeSources(at: keeper, imports: ["Foundation", "CoreBluetooth", "Combine", "CryptoKit", "Observation",
                                                   "SwiftUI", "UIKit", "PendantCore", "PendantAudio", "PendantAudioUI",
                                                   "PendantTranscripts", "PendantTranscriptsUI", "PendantModels",
                                                   // Hand-offs and Shortcuts (keeper-ai-design.md 2b); no network code, by its own boundary test.
                                                   "PendantAssistant"], probe: false, keeper: true)
        let manifest = try String(contentsOf: packageRoot.appendingPathComponent("Package.swift"), encoding: .utf8)
        XCTAssertFalse(manifest.contains(".package("))
        let command = try String(contentsOf: sources.appendingPathComponent("PendantCore/CommandPolicy.swift"), encoding: .utf8)
        XCTAssertTrue(command.contains("func ack(_ token: AckBoundary.Token, scope: PageScope, connection: UUID,"))
        XCTAssertTrue(command.contains("try token.consume(scope: scope, connection: connection)"))
        XCTAssertEqual(command.components(separatedBy: "Wire.bytes(7,").count, 2)
        XCTAssertTrue(command.contains("Wire.bytes(7, Wire.integer(1, UInt64(token.upTo)))"))
    }

    func testProbeSourceScanRejectsForbiddenWritePaths() {
        let fixtures = ["peripheral.writeValue(data, for: characteristic, type: kind)",
                        "let kind: CBCharacteristicWriteType = .withResponse",
                        "characteristic.properties.contains(.write)",
                        "characteristic.properties.contains(.writeWithoutResponse)"]
        for source in fixtures {
            XCTAssertNotNil(forbiddenSource(in: source, probe: true), source)
        }
        XCTAssertNil(forbiddenSource(in: "peripheral.readValue(for: characteristic)", probe: true))
        XCTAssertNil(forbiddenSource(in: "try report.write(to: destination, options: .atomic)", probe: true))
    }

    func testTrialSourceScanRejectsDirectGATTWriteOutsideBoundary() {
        let fixture = "peripheral . writeValue(packet, for: characteristic, type: .withResponse)"
        XCTAssertNotNil(forbiddenSource(in: fixture, probe: false, trialFile: "Other.swift"))
        XCTAssertNotNil(forbiddenSource(in: fixture, probe: false, trialFile: "TrialBluetooth.swift"))
        XCTAssertNil(forbiddenSource(in: Self.trialGATTBoundary, probe: false, trialFile: "TrialBluetooth.swift"))
        XCTAssertNotNil(forbiddenSource(in: Self.trialGATTBoundary + "\n" + fixture, probe: false,
                                        trialFile: "TrialBluetooth.swift"))
        let alias = "let write = peripheral.writeValue"
        XCTAssertNotNil(forbiddenSource(in: alias, probe: false, trialFile: "Other.swift"))
    }

    func testKeeperSourceScanRejectsWritesOutsideBoundaryAndExtraCommands() {
        let fixture = "peripheral . writeValue(packet, for: characteristic, type: .withResponse)"
        XCTAssertNotNil(forbiddenSource(in: fixture, probe: false, keeperFile: "Other.swift"))
        XCTAssertNotNil(forbiddenSource(in: fixture, probe: false, keeperFile: "KeeperBluetooth.swift"))
        XCTAssertNil(forbiddenSource(in: Self.keeperGATTBoundary, probe: false, keeperFile: "KeeperBluetooth.swift"))
        XCTAssertNotNil(forbiddenSource(in: Self.keeperGATTBoundary + "\n" + fixture, probe: false,
                                        keeperFile: "KeeperBluetooth.swift"))
        for extra in ["case .x: command = .setTime(milliseconds: 1)", ".downloadPages(batch: false, realtime: true)",
                      "CommandPolicy.ack(token, messageIndex: 1, requestID: 1)"] {
            XCTAssertNotNil(forbiddenSource(in: extra, probe: false, keeperFile: "KeeperBluetooth.swift"), extra)
        }
    }

    func testProbeSourcesAreReadOnlyAndOffline() throws {
        let app = packageRoot.deletingLastPathComponent().appendingPathComponent("PendantProbe/App")
        try assertSafeSources(at: app, imports: ["Foundation", "SwiftUI", "Observation", "CoreBluetooth"], probe: true)
    }

    private func assertSafeSources(at directory: URL, imports: [String], probe: Bool, trial: Bool = false,
                                   keeper: Bool = false) throws {
        let receiptKeyStore = packageRoot.appendingPathComponent("Sources/PendantCore/ReceiptKeyStore.swift")
        var traversalError: Error?
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil,
                                                                    errorHandler: { _, error in
            traversalError = error
            return false
        }))
        var scanned = 0
        for case let file as URL in enumerator where file.pathExtension == "swift" {
            let source = try String(contentsOf: file, encoding: .utf8)
            let trialFile = trial ? file.lastPathComponent : nil
            let keeperFile = keeper ? file.lastPathComponent : nil
            if let keeperFile {
                for audited in Self.clockSites[keeperFile] ?? [] {
                    XCTAssertEqual(source.components(separatedBy: audited).count, 2, "Expected exactly one \(audited) in \(keeperFile)")
                }
            }
            if let match = forbiddenSource(in: source, probe: probe, trialFile: trialFile, keeperFile: keeperFile) {
                XCTFail("\(file.path): \(match)")
            }
            if file.lastPathComponent != "CommandPolicy.swift" {
                XCTAssertNil(source.range(of: #"Wire\s*\.\s*bytes\s*\(\s*(?:7|0[xX]0*7)\s*,"#,
                                          options: .regularExpression), file.path)
            }
            if file.lastPathComponent != "Archive.swift" {
                XCTAssertFalse(source.contains("AckBoundary.Grant("), file.path)
            }
            if !imports.contains("CoreBluetooth") {
                XCTAssertFalse(source.contains("CoreBluetooth"), file.path)
            }
            var permitted = imports
            // The charging run also writes the conversation cards (Phase 2a), from this file only. PendantConversations
            // holds no network code (PendantTranscripts' offline source test) and no path to raw pages.
            if keeperFile == "KeeperAutomation.swift" { permitted += ["BackgroundTasks", "UserNotifications", "PendantConversations"] }
            // Today's live reader uses the same on-device segmentation and writer as charging.
            if keeperFile == "RecentConversations.swift" { permitted.append("PendantConversations") }
            // Analyze the same local WAV already used by automatic transcription,
            // only after a successful save. No microphone, playback or live input.
            if keeperFile == "KeeperAutoTranscription.swift" {
                permitted += ["AVFoundation", "SoundAnalysis"]
                let check = try XCTUnwrap(source.range(of: "guard !Task.isCancelled, wav.isFileURL"))
                let read = try XCTUnwrap(source.range(of: "AVAudioFile(forReading: wav)"))
                XCTAssertLessThan(check.lowerBound, read.lowerBound)
                XCTAssertTrue(source.contains("SNClassifySoundRequest(classifierIdentifier: .version1)"))
                for api in ["AVAudioEngine", "AVAudioRecorder", "AVAudioSession", "AVCapture", "AVPlayer",
                            "AVAudioPlayer", "AVAsset", "AVURLAsset", "forWriting:", "inputNode", "MLModel"] {
                    XCTAssertFalse(source.contains(api), "\(file.path): \(api)")
                }
            }
            if keeperFile == "StorageFreeingDecoder.swift" { permitted += ["AudioToolbox", "AVFoundation"] }
            // The fast archive export and usage check use POSIX file I/O (open/read/write/readdir/lstat) in this one file only.
            // Darwin and Glibc also expose BSD sockets and resolver calls, so none may appear here.
            if keeperFile == "KeeperArchive.swift" {
                permitted += ["Dispatch", "Darwin", "Glibc"]
                for call in ["socket(", "connect(", "connectx(", "bind(", "listen(", "accept(", "send(", "sendto(",
                             "sendmsg(", "recv(", "recvfrom(", "recvmsg(", "gethostby", "getaddrinfo",
                             "getnameinfo", "res_", "dns_"] {
                    XCTAssertFalse(source.contains(call), "\(file.path): \(call)")
                }
            }
            // The AI networking module (rule 4, keeper-ai-design.md §4.1) is reached from one file only.
            if keeperFile == "AIServices.swift" { permitted.append("PendantModelsTransport") }
            // Ask's history store (phase 3b-1, Assistant Library/assistant.sqlite3) is reached from Ask's adapter only.
            // PendantAssistantStore holds no network code (PendantAssistant's BoundaryTests) and no path to raw pages.
            if keeperFile == "KeeperAsk.swift" { permitted.append("PendantAssistantStore") }
            // The to-dos (phase 4a-1) keep their state in the same store and are pulled by the charging run's to-do
            // step, from this one adapter: PendantConversations and PendantAssistantStore hold no network code (their
            // own source and boundary tests) and no path to raw pages.
            if keeperFile == "KeeperTodos.swift" { permitted += ["PendantAssistantStore", "PendantConversations"] }
            // The morning recap and scheduled prompts (phase 4b-1) keep their schedules and history in the same store
            // and are written by the charging run's recap step and the foreground catch-up, from this one adapter.
            if keeperFile == "KeeperRecaps.swift" { permitted += ["PendantAssistantStore", "PendantConversations"] }
            // The opt-in recap alerts (phase 4b-2) post one local notification after a charging run and route its tap,
            // from this one file: a fixed title and counts only, never recap text.
            if keeperFile == "KeeperRecapAlerts.swift" { permitted.append("UserNotifications") }
            // Imported Limitless history (phase 6a-2) is read through its one shared store and drawn read-only, from these
            // files only. PendantHistory holds no network code and no path to raw pages or the ledger (PendantAssistant's
            // BoundaryTests); the views use UniformTypeIdentifiers only to let the owner choose a folder in Files. Its
            // audio (phase 6a-3) plays from its own page through PendantAudio's Ogg Opus player.
            if keeperFile == "KeeperHistory.swift" { permitted.append("PendantHistory") }
            if keeperFile == "HistoryViews.swift" { permitted += ["PendantHistory", "UniformTypeIdentifiers"] }
            if keeperFile == "HistoryAudioViews.swift" { permitted.append("PendantHistory") }
            // Ask's mic (phase 3b-2) dictates on this iPhone only (requiresOnDeviceRecognition), from this one file.
            if keeperFile == "AskDictation.swift" { permitted += ["AVFoundation", "Speech"] }
            // The Shortcuts actions (keeper-ai-design.md §2.2) are the only App Intents.
            if keeperFile == "KeeperShortcuts.swift" { permitted.append("AppIntents") }
            if file.path == receiptKeyStore.path { permitted.append("Security") }
            for line in source.components(separatedBy: .newlines) {
                let declaration = line.trimmingCharacters(in: .whitespaces)
                    .replacingOccurrences(of: "@preconcurrency ", with: "")
                if declaration.hasPrefix("import ") {
                    XCTAssertTrue(permitted.contains(String(declaration.dropFirst("import ".count))), "\(file.path): \(line)")
                }
            }
            scanned += 1
        }
        if let traversalError { throw traversalError }
        XCTAssertGreaterThan(scanned, 0, directory.path)
    }

    // The only GATT sink must take its bytes directly from the packet allowlist's closure.
    private static let trialGATTBoundary = """
        enum TrialWriteBoundary {
            @MainActor
            static func send(_ packet: Data, index: UInt32, peripheral: CBPeripheral, characteristic: CBCharacteristic) throws {
                try send(packet, index: index) { allowedPacket in
                    peripheral.writeValue(allowedPacket, for: characteristic, type: .withResponse)
                }
            }
        """

    // Pendant Keeper keeps the same single sink, bound to its own packet allowlist.
    private static let clockEncoder = "try CommandPolicy.setTime(milliseconds: milliseconds).encode(messageIndex: index, requestID: UInt64(index))"

    private static let clockDeclaration = "func writeClock(milliseconds: UInt64, register: (UInt32) -> Void) throws"
    private static let clockSites = [
        "KeeperRuntime.swift": [clockEncoder, clockDeclaration,
            "static func clockPacket(milliseconds: UInt64, index: UInt32) throws -> Data",
            "guard try packet == clockPacket(milliseconds: clockMilliseconds, index: index)"],
        "KeeperBluetooth.swift": [clockDeclaration,
            "let data = try KeeperWriteBoundary.clockPacket(milliseconds: milliseconds, index: requestID)",
            "try KeeperWriteBoundary.send(data, index: requestID, clockMilliseconds: milliseconds, peripheral: p, characteristic: tx)",
            "try KeeperWriteBoundary.send(data, index: requestID, peripheral: p, characteristic: tx)",
            "try KeeperWriteBoundary.send(token, scope: scope, connection: generation, index: index,"],
        "SyncEngine.swift": ["private func updateClockOnce(then resume: @escaping () -> Void)",
            "self.updateClockOnce { [weak self] in",
            "try radio.writeClock(milliseconds: value) { clockRequest = $0 }"]
    ]

    func testClockAndForbiddenServiceGuards() {
        for (file, sites) in Self.clockSites {
            let allowed = sites.joined(separator: "\n")
            XCTAssertNil(forbiddenSource(in: allowed, probe: false, keeperFile: file))
            for site in sites {
                XCTAssertNotNil(forbiddenSource(in: allowed + "\n" + site, probe: false, keeperFile: file), site)
            }
        }
        XCTAssertNil(forbiddenSource(in: Self.clockEncoder, probe: false, keeperFile: "KeeperRuntime.swift"))
        for extra in [Self.clockEncoder, "CommandPolicy . setTime", "radio.writeClock(milliseconds: 1)",
                      "writeClock(milliseconds: 1)", "updateClockOnce()", "KeeperWriteBoundary.send(clockPacket)",
                      "KeeperWriteBoundary . send(bytes, index: 1, clockMilliseconds: 1)",
                      "6E400002", "6e400003", "da2e7828",
                      "8D53DC1D-1DB7-4CD3-868B-8A527460AA84", "6e400001-b5a3-f393-e0a9-e50e24dcca9e"] {
            XCTAssertNotNil(forbiddenSource(in: extra, probe: false, keeperFile: "Other.swift"))
            XCTAssertNotNil(forbiddenSource(in: Self.clockEncoder + "\n" + extra, probe: false, keeperFile: "KeeperRuntime.swift"))
        }
    }

    private static let keeperGATTBoundary = """
        enum KeeperWriteBoundary {
            @MainActor
            static func send(_ packet: Data, index: UInt32, clockMilliseconds: UInt64? = nil, peripheral: CBPeripheral, characteristic: CBCharacteristic) throws {
                try send(packet, index: index, clockMilliseconds: clockMilliseconds) { allowedPacket in
                    peripheral.writeValue(allowedPacket, for: characteristic, type: .withResponse)
                }
            }
        """

    private static let storageGATTBoundary = """
                try send(token, scope: scope, connection: connection, index: index) { packet in
                    guard packet.count <= peripheral.maximumWriteValueLength(for: .withResponse) else { throw CoreError.limit }
                    peripheral.writeValue(packet, for: characteristic, type: .withResponse)
                }
        """

    private func forbiddenSource(in source: String, probe: Bool, trialFile: String? = nil,
                                 keeperFile: String? = nil) -> String? {
        let forbidden = ["UnpairBluetooth", "FactoryReset", "ClearPendantStorage", "ResetDevice", "SetServerPublicKey",
                         "PerformFirmwareUpdate", "PrepareForFirmwareUpdate", "SyncFirmwareUpdateState", "SetLed", "SetLEDBrightness",
                         "AcknowledgeProcessedData", "DeleteFlashPage", "URLSession", "FoundationNetworking",
                         "Network.framework", "import Network", "AccessorySetupKit", "http://", "https://"]
        if let term = forbidden.first(where: source.contains) { return term }
        for service in ["8d53dc1d", "da2e7828", "6e400001", "6e400002", "6e400003"] where source.localizedCaseInsensitiveContains(service) {
            return "Forbidden Bluetooth service " + service
        }

        if source.contains("@_spi") && (probe || trialFile != nil || (keeperFile != nil && keeperFile != "StorageFreeing.swift")) {
            return "privileged import outside Keeper storage freeing"
        }
        if probe || trialFile != nil {
            if let match = source.range(of: #"\b(?:StorageFreeing\w*|AckBoundary|PhoneStoragePolicy)\b|\.\s*ack\s*\("#,
                                        options: .regularExpression) { return String(source[match]) }
        }
        if probe {
            let writePath = #"\b(?:writeValue|CBCharacteristicWriteType|setNotifyValue|CBPeripheralManager|PendantCore)\b|632DE002"#
                + #"|\.\s*(?:(?:writeWithoutResponse|withResponse|withoutResponse)\b|write\b(?!\s*\())"#
            if let match = source.range(of: writePath, options: [.regularExpression, .caseInsensitive]) {
                return String(source[match])
            }
        }

        let write = #"\bwriteValue\b"#
        if let trialFile, let first = source.range(of: write, options: .regularExpression) {
            guard trialFile == "TrialBluetooth.swift",
                  let boundary = source.range(of: Self.trialGATTBoundary), boundary.contains(first.lowerBound),
                  source[first.upperBound...].range(of: write, options: .regularExpression) == nil
            else { return "writeValue outside the validated TrialWriteBoundary sink" }
        }

        if let keeperFile {
            if let first = source.range(of: write, options: .regularExpression) {
                let permitted = ["KeeperBluetooth.swift": Self.keeperGATTBoundary, "StorageFreeingRadio.swift": Self.storageGATTBoundary]
                guard let exact = permitted[keeperFile],
                      let boundary = source.range(of: exact), boundary.contains(first.lowerBound),
                      source[first.upperBound...].range(of: write, options: .regularExpression) == nil
                else { return "writeValue outside the KeeperWriteBoundary sink" }
            }
            let extra = #"\bsetTime\b|realtime:\s*true|\back\s*\("#
            let auditedCall = "try CommandPolicy.ack(token, scope: scope, connection: connection, index: index, transmit: transmit)"
            var checked = source
            for site in Self.clockSites[keeperFile] ?? [] {
                if let only = checked.range(of: site) { checked.removeSubrange(only) }
            }
            let clock = #"\b(?:writeClock|clockPacket|updateClockOnce)\b|\bKeeperWriteBoundary\s*\.\s*send\b"#
            if checked.range(of: clock, options: .regularExpression) != nil {
                return "Clock write or command outside audited Keeper path"
            }
            if keeperFile == "StorageFreeing.swift", let only = checked.range(of: auditedCall) {
                checked.removeSubrange(only)
            }
            if let match = checked.range(of: extra, options: .regularExpression) { return String(checked[match]) }
        }

        let opcode = #"(?:Wire\.(?:integer|bytes)\s*\(\s*(?:15|0x0[fF])\s*[,)]|case\s+\w+\s*=\s*(?:15|0x0[fF])\b)"#
        return source.range(of: opcode, options: .regularExpression).map { String(source[$0]) }
    }
}
