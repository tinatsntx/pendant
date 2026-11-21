import Foundation
import XCTest
import PendantCore
@testable import PendantTrial

final class TrialTests: XCTestCase {
    func testOnlyStatusAndBatchCommandsHaveWireEncodings() throws {
        // Full single-fragment BLE writes. The only command tags are 21 and 8.
        let status = [UInt8]([0xaa, 1, 0])
        for command in TrialCommand.allCases {
            let body: [UInt8]
            switch command {
            case .status: body = status
            case .startBatch: body = [0x42, 4, 8, 1, 16, 0]
            case .stopBatch: body = [0x42, 4, 8, 0, 16, 0]
            }
            let request: [UInt8] = [0xf2, 1, 4, 8, 1, 16, 0]
            let expected = [UInt8]([8, 1, 16, 0, 24, 1, 34, UInt8(body.count + request.count)]) + body + request
            XCTAssertEqual(try command.packet(index: 1), Data(expected))
        }
    }

    func testEmptyStorageAndPendingPages() throws {
        let minusOne = [UInt8](repeating: 255, count: 9) + [1]
        func status(newest: [UInt8]) throws -> TrialStorageSnapshot {
            let fields: [UInt8] = [8, 0, 16] + newest + [24, 3, 32, 9, 40, 10]
            return try TrialStorageSnapshot(payload: Data([42, UInt8(fields.count + 2), 42, UInt8(fields.count)] + fields))
        }
        XCTAssertTrue(try status(newest: minusOne).isEmpty)
        XCTAssertFalse(try status(newest: [0]).isEmpty)
        XCTAssertFalse(try status(newest: [3]).isEmpty)
    }

    func testInterruptedReportCanRestoreOnlyAnEstablishedRecordingWindow() throws {
        var report = TrialReport()
        let files = try TrialFiles(id: report.trial)
        defer { try? FileManager.default.removeItem(at: files.folder) }
        report.peripheral = UUID().uuidString
        func snapshot(newest: UInt8) throws -> TrialStorageSnapshot {
            try TrialStorageSnapshot(payload: Data([42, 12, 42, 10, 8, 10, 16, newest, 24, 3, 32, 8, 40, 20]))
        }
        report.snapshots = try [snapshot(newest: 9), snapshot(newest: 12)]
        report.expected = [10, 11, 12]
        report.commands = ["pass 1 status"]
        try files.save(report)
        XCTAssertThrowsError(try PreviousWindow(id: report.trial))
        report.commands.append("pass 1 startBatch")
        try files.save(report)
        let prior = try PreviousWindow(id: report.trial)
        XCTAssertTrue(prior.interrupted)
        XCTAssertEqual(prior.expected, report.expected)
        report.expected = [10, 12]
        try files.save(report)
        XCTAssertThrowsError(try PreviousWindow(id: report.trial))
        report.expected = [10, 11, 12]
        report.finished = Date()
        try files.save(report)
        XCTAssertFalse(try PreviousWindow(id: report.trial).interrupted)
        report.flashHashesMatch = true
        try files.save(report)
        XCTAssertThrowsError(try PreviousWindow(id: report.trial))
    }

    func testCompleteIndependentArchivesAndChangedEnvelope() throws {
        let files = try TrialFiles(id: UUID())
        defer { try? FileManager.default.removeItem(at: files.folder) }
        let device = UUID()
        func capture(pass: Int, seq: UInt8) throws -> [Fingerprint] {
            try files.start(pass: pass, device: device)
            let raw = Data([16, 3, 32, seq, 40, 9, 50, 2, 8, 42])
            XCTAssertThrowsError(try files.capture(raw, expected: [8]))
            let historical = Data([16, 3, 40, 8, 50, 2, 255, 255])
            XCTAssertEqual(try files.capture(historical, expected: [9], excluded: [8]), .discarded(8))
            XCTAssertThrowsError(try files.capture(historical, expected: [8], excluded: [8]))
            XCTAssertEqual(try files.capture(raw, expected: [9]), .stored(complete: true))
            return try files.finish()
        }
        let a = try capture(pass: 1, seq: 1)
        let b = try capture(pass: 2, seq: 2)
        let result = try TrialFiles.compare(first: a, second: b, expected: [9])
        XCTAssertTrue(result.flash)
        XCTAssertFalse(result.buffer)
        XCTAssertTrue(try TrialFiles.compare(first: a, second: a, expected: [9]).buffer)
        let different = try TrialFiles.fingerprint(Data([16, 3, 32, 1, 40, 9, 50, 2, 8, 41]))
        XCTAssertFalse(try TrialFiles.compare(first: a, second: [different], expected: [9]).flash)
        XCTAssertThrowsError(try TrialFiles.compare(first: a, second: [], expected: [9]))
        XCTAssertThrowsError(try TrialFiles.compare(first: [], second: [], expected: []))
    }
}
