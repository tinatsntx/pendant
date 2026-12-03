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
    /// was salvaged and the page passed as a boundary page. Flags are now checked before any salvage.
    func testCorruptStopRecordBesideAPacketIsMalformedNotSalvaged() {
        let packet = Data([0xb8]) + Data(repeating: 0, count: 38)
        let corrupt: [(String, Data)] = [
            ("field 9 as bytes shaped like a packet", Wire.bytes(9, packet)),
            ("flag value 2 beside a packet", Wire.integer(9, 2) + Wire.bytes(4, packet)),
            ("duplicate flag beside a packet", Wire.integer(9, 1) + Wire.integer(9, 1) + Wire.bytes(4, packet)),
            // pendant-cli flash_page.proto:32-35 never pairs a flag with packets; real pages keep them apart.
            ("stop flag beside a packet", Wire.integer(9, 1) + Wire.bytes(4, packet)),
            ("start flag beside a packet", Wire.integer(8, 1) + Wire.bytes(4, packet) + Wire.integer(11, 1)),
            ("false flag beside a packet", Wire.integer(9, 0) + Wire.bytes(4, packet)),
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
