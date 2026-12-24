import Foundation
import XCTest
@_spi(KeeperStorageFreeing) @testable import PendantCore

/// Characterization tests: what the archive does today when one Pendant appears under a second Bluetooth ID, as it does
/// on a new iPhone. They record current behavior, including the double storage, and are not a statement of what it
/// should be. The storage-freeing ones must keep holding whatever is changed later. Synthetic pages only.
final class NewPhoneIDCharacterizationTests: XCTestCase {
    private let oldID = "id-on-the-old-phone"
    private let newID = "id-on-the-new-phone"
    private let day = "2026-12-09"
    private let connection = UUID()

    private var directory: URL!
    private var archive: Archive!
    private var root: URL { directory.appending(path: "archive") }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        archive = try Archive(root: root, backupRoot: nil)
    }

    override func tearDown() {
        archive.close()
        try? FileManager.default.removeItem(at: directory)
    }

    private func scope(_ device: String) throws -> PageScope {
        try PageScope(device: device, session: 3, epoch: "keeper")
    }

    /// The bytes one Pendant sends for a page. They name the session and page but not the Pendant or its Bluetooth ID.
    private func page(_ index: UInt32, stamp: UInt64 = 1_700_000_000_000) -> Data {
        let frame = Data([0xb8]) + Data(repeating: UInt8(index % 200), count: 39)
        let audio = Wire.integer(1, 0) + Wire.bytes(2, Wire.bytes(4, frame) + Wire.integer(11, 1))
        return Wire.integer(2, 3) + Wire.integer(4, UInt64(index)) + Wire.integer(5, UInt64(index))
            + Wire.bytes(6, Wire.integer(1, stamp + UInt64(index) * 1_000) + Wire.bytes(3, audio))
    }

    private func capture(_ indices: ClosedRange<UInt32>, under device: String) throws {
        for index in indices { try archive.capture(storageBuffer: page(index), scope: scope(device), index: index, day: day) }
    }

    /// Pages 1000 to 1099 stored on the Pendant, seen on a connection to `device`.
    private func status(_ device: String) throws -> StorageFreeingStatus {
        let storage = Wire.integer(1, 1000) + Wire.integer(2, 1100) + Wire.integer(3, 3)
            + Wire.integer(4, 100) + Wire.integer(5, 200)
        let payload = Wire.bytes(5, Wire.bytes(5, storage) + Wire.integer(6, 0)) + Wire.bytes(6, Wire.integer(1, 42))
        return try StorageFreeingStatus(backlogPayload: payload, scope: scope(device), connection: connection, requestID: 42)
    }

    private func plan(_ device: String) throws -> Archive.BacklogFreeingPlan {
        try archive.prepareBacklogFreeing(device: device, epoch: "keeper", sessionLimit: 3, range: 1000...1035)
    }

    private func assertRefused(_ device: String, _ plan: Archive.BacklogFreeingPlan, _ message: String,
                               file: StaticString = #filePath, line: UInt = #line) throws {
        let status = try status(device)
        XCTAssertThrowsError(try archive.authorizeBacklogAck(status: status, plan: plan, through: 1031) { _ in
            XCTFail("reached the write: \(message)", file: file, line: line)
        }, message, file: file, line: line)
    }

    func testCharacterizationIdenticalPagesUnderANewBluetoothIDAreStoredTwice() throws {
        try capture(1000...1009, under: oldID)
        try capture(1000...1009, under: newID)
        for index in UInt32(1000)...1009 {
            let old = try XCTUnwrap(archive.committedEntry(scope: scope(oldID), index: index))
            let new = try XCTUnwrap(archive.committedEntry(scope: scope(newID), index: index))
            XCTAssertEqual(old.sha256, new.sha256, "the content is the same")
            XCTAssertNotEqual(old.rawPath, new.rawPath, "but it is a second file")
            for entry in [old, new] {
                XCTAssertTrue(FileManager.default.fileExists(atPath: root.appending(path: entry.rawPath).path))
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "conflicts").path),
                       "nothing marks the second set as a repeat")
    }

    func testCharacterizationACopyUnderOneIDNeverPlansFreeingUnderTheOther() throws {
        try capture(1000...1099, under: oldID)
        XCTAssertEqual(try plan(oldID).eligibleUpTo, 1035)
        XCTAssertNil(try plan(newID).eligibleUpTo, "the old ID's copies do not count for the new ID")

        // Once some pages are saved again, only those count.
        try capture(1000...1004, under: newID)
        XCTAssertEqual(try plan(newID).eligibleUpTo, 1004)
        try capture(1100...1110, under: newID)
        XCTAssertNil(try archive.prepareBacklogFreeing(device: oldID, epoch: "keeper", sessionLimit: 3,
                                                       range: 1100...1110).eligibleUpTo, "and the reverse")
    }

    func testCharacterizationAPlanForOneIDIsRefusedOnAConnectionToTheOther() throws {
        try capture(1000...1099, under: oldID)
        try capture(1000...1099, under: newID)
        let old = try plan(oldID), new = try plan(newID)
        try assertRefused(newID, old, "old ID's plan, new ID's connection")
        try assertRefused(oldID, new, "new ID's plan, old ID's connection")
        // Control: with the plan and connection for the same ID, the same call does reach the write.
        var wrote = false
        try archive.authorizeBacklogAck(status: status(newID), plan: new, through: 1031) { token in
            XCTAssertEqual(token.upTo, 1031)
            wrote = true
        }
        XCTAssertTrue(wrote)
    }

    func testCharacterizationADamagedOrMissingCopyIsNotReplacedByTheOtherIDsGoodCopy() throws {
        try capture(1000...1099, under: oldID)
        try capture(1000...1099, under: newID)
        let ready = try plan(newID)
        let entry = try XCTUnwrap(archive.committedEntry(scope: scope(newID), index: 1010))
        let file = root.appending(path: entry.rawPath)
        var damaged = try Data(contentsOf: file)
        damaged[damaged.count - 1] ^= 1
        try damaged.write(to: file)
        try assertRefused(newID, ready, "damaged copy under the live ID")
        try FileManager.default.removeItem(at: file)
        try assertRefused(newID, ready, "missing copy under the live ID")
    }

    /// The supervised trial and automatic freeing look each page up under the connected ID.
    func testCharacterizationTheSupervisedCheckIgnoresTheOtherIDsCopies() throws {
        try capture(1000...1003, under: oldID)
        let hashes = try Dictionary(uniqueKeysWithValues: (UInt32(1000)...1003).map { index in
            (index, try XCTUnwrap(archive.committedEntry(scope: scope(oldID), index: index)).sha256)
        })
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        func check(_ device: String) throws -> UInt32? {
            try archive.verifyPhoneSlice(1000...1003, status: status(device), hashes: hashes, policy: PhoneStoragePolicy(),
                                         date: { now }, uptime: { now.timeIntervalSince1970 }, decode: { _ in true })
        }
        XCTAssertEqual(try check(oldID), 1000, "the 24-hour wait starts")
        now += 86_401
        XCTAssertNil(try check(oldID), "and ends for the old ID")
        XCTAssertThrowsError(try check(newID)) { XCTAssertEqual($0 as? StorageFreeingError, .missingPage(1000)) }

        try capture(1000...1003, under: newID)
        XCTAssertEqual(try check(newID), 1000, "the new ID's copies start their own 24-hour wait")
    }

    func testCharacterizationUnresolvedEvidenceFromOneIDBlocksFreeingUnderBoth() throws {
        try capture(1000...1099, under: oldID)
        try capture(1000...1099, under: newID)
        let ready = try plan(newID)
        // Evidence files carry a page number but no Pendant.
        try archive.preserveUnverifiedCapture(Data([0xDE, 0xAD]), index: 5, conflictingReplay: true)
        XCTAssertThrowsError(try plan(oldID))
        XCTAssertThrowsError(try plan(newID))
        try assertRefused(newID, ready, "conflict evidence present")
    }

    /// A page dated too far ahead when the old phone saved it has no trusted date. Saved again later under the new ID,
    /// the same wrong date is no longer ahead of the clock, so it is trusted.
    func testCharacterizationADateTheOldPhoneRefusedCanBeTrustedOnTheNewOne() throws {
        let stamp = Date(timeIntervalSince1970: 1_800_000_000)
        let bytes = page(0, stamp: 1_800_000_000_000)
        try archive.captureEntry(storageBuffer: bytes, scope: scope(oldID), index: 0, day: day,
                                 receivedAt: stamp.addingTimeInterval(-10 * 86_400))
        try archive.captureEntry(storageBuffer: bytes, scope: scope(newID), index: 0, day: day,
                                 receivedAt: stamp.addingTimeInterval(86_400))
        XCTAssertNil(RecordingTime.trustedDate(in: root, scope: try scope(oldID), index: 0))
        XCTAssertEqual(RecordingTime.trustedDate(in: root, scope: try scope(newID), index: 0), stamp)
    }
}
