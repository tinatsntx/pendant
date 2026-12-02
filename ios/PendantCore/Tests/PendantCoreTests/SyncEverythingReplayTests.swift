#if os(Linux)
import Foundation
import XCTest
@testable import PendantCore

private struct SeededReplay {
    var state: UInt64 = 0x5eed_2026_1202

    mutating func offset(_ count: Int) -> Int {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return Int(state % UInt64(count))
    }
}

private struct SourcePage {
    let scope: PageScope
    let index: UInt32
    let day: String
    let timestamp: UInt64
    let bytes: Data

    var rawPath: String { "raw/\(day)/\(scope.directoryName)/\(index).page" }
}

private struct AccountedLoss: Encodable {
    let rawPath: String
    let reason: String
    let sourceSHA256: String
    let evidencePath: String?

    init(_ page: SourcePage, reason: String, evidencePath: String? = nil) {
        rawPath = page.rawPath
        self.reason = reason
        sourceSHA256 = SHA256.hex(page.bytes)
        self.evidencePath = evidencePath
    }
}

private struct SessionReport: Encodable {
    let pagesPerSession: Int
    let scopeDirectories: [String]
    let missing: [AccountedLoss]
    let conflictOriginal: String
    let conflictEvidence: String
}

final class SyncEverythingReplayTests: XCTestCase {
    func testSeededMultiDaySyncAccountsForEverySourcePage() throws {
        // PENDANT_REPLAY_SOAK=1 runs 32,768 source pages with the same fault families.
        let count = ProcessInfo.processInfo.environment["PENDANT_REPLAY_SOAK"] == "1" ? 16_384 : 1_536
        var random = SeededReplay()
        let scopes = try [7, 8].map { try PageScope(device: "synthetic-pendant", session: $0, epoch: "trial") }
        let days = ["2026-01-01", "2026-01-02", "2026-01-03"]
        let source: [SourcePage] = scopes.enumerated().flatMap { session, scope in
            (0..<count).map { n in
                let day = session + (n < count / 2 ? 0 : 1)
                let timestamp = 1_767_225_600_000 + UInt64(day) * 86_400_000 + UInt64(n) * 1_000
                return SourcePage(scope: scope, index: UInt32(n), day: days[day], timestamp: timestamp,
                                  bytes: synthetic(UInt32(n), session: scope.session, timestamp: timestamp))
            }
        }
        // The default Linux replay measures process death, not power loss. Keep its
        // thousands of small durable-file operations off Docker's overlay when possible.
        let shared = URL(fileURLWithPath: "/dev/shm", isDirectory: true)
        let free = try? shared.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
        let fast = count == 1_536 && (free ?? 0) >= 56 * 1024 * 1024 && FileManager.default.isWritableFile(atPath: shared.path)
        let sandbox = try makeReplaySandbox(in: fast ? shared : FileManager.default.temporaryDirectory)
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let files = TestFiles(base: LocalFiles(protection: .completeUnlessOpen))
        func open() throws -> Archive { try openReplayArchive(in: sandbox, local: files.base, files: files) }
        var replay = NotificationReplay(archive: try open(), device: scopes[0].device, day: days[0],
                                        expected: Set(0..<UInt32(count)))
        defer { replay.archive.close() }
        var missing: [AccountedLoss] = []
        let gaps = [5 + random.offset(12), count + 5 + random.offset(12)]
        let diskFull = 32 + random.offset(count / 4)
        let locked = count + 32 + random.offset(count / 4)
        let kills: [Int: ReplayFault] = [
            count / 2 + random.offset(count / 3): .primary(.pageWritten),
            count + count / 2 + random.offset(count / 3): .ledger(.ledgerSynced),
        ]
        let truncated = source.count - 1 - random.offset(12)
        let newest = UInt32(count - 1)
        for (ordinal, page) in source.enumerated() {
            replay.day = page.day
            let bytes = ordinal == truncated ? page.bytes.dropLast() : page.bytes
            // Keep the *whole* synthetic BLE notification at or below 20 bytes.
            var packets = notifications(bytes, message: UInt64(ordinal + 1), count: 9)
            XCTAssertTrue(packets.allSatisfy { $0.count <= 20 })
            if random.offset(3) == 0 { packets.reverse() }
            if random.offset(4) == 0 { packets.insert(packets[0], at: 1) }

            if let fault = kills[ordinal] {
                replay.archive.close()
                try killReplayWriter(in: sandbox, at: fault, index: page.index, session: page.scope.session,
                                     day: page.day, timestamp: page.timestamp)
                replay.archive = try open()
                replay.assembler = FragmentReassembler()
                XCTAssertEqual(replay.archive.state, .ready)
                let recovered = replay.archive.reverifyBoundary(scope: page.scope, oldest: page.index, newest: page.index)
                XCTAssertEqual(recovered.token?.upTo, fault.recoversLedgerRow ? page.index : nil)
                XCTAssertEqual(recovered.blockedBy, fault.recoversLedgerRow ? nil : .missing(page.index))
            }

            if ordinal == diskFull || ordinal == locked {
                try interruptCapture(page, packets: packets, replay: &replay, files: files, diskFull: ordinal == diskFull)
            }

            if gaps.contains(ordinal) {
                // Drop the final distinct fragment (duplicates only occur at the front).
                packets.removeLast()
                XCTAssertTrue(try deliver(packets, to: &replay).isEmpty)
                missing.append(AccountedLoss(page, reason: "incomplete fragments"))
            } else if ordinal == truncated {
                for (session, scope) in scopes.enumerated() {
                    let boundary = replay.archive.reverifyBoundary(scope: scope, oldest: 0, newest: newest)
                    let gap = UInt32(gaps[session] % count)
                    XCTAssertEqual(boundary.verifiedThrough, gap - 1)
                    XCTAssertEqual(boundary.token?.upTo, gap - 1)
                    XCTAssertEqual(boundary.blockedBy, .missing(gap))
                }
                XCTAssertEqual(try deliver(packets, to: &replay), [.evidence(page.index)])
                let evidence = "unverified/\(page.index)-\(SHA256.hex(bytes)).page"
                XCTAssertEqual(try Data(contentsOf: replay.archive.root.appendingPathComponent(evidence)), bytes)
                missing.append(AccountedLoss(page, reason: "truncated storage buffer", evidencePath: evidence))
                assertEvidenceBlocks(replay.archive, scopes: scopes, newest: newest)
            } else {
                XCTAssertEqual(try deliver(packets, to: &replay), [.store(page.scope, page.index)])
            }
            let progress = replay.archive.boundary(scope: page.scope, oldest: 0, newest: page.index)
            let gap = UInt32(gaps[ordinal / count] % count)
            if ordinal >= truncated {
                XCTAssertNil(progress.verifiedThrough)
                XCTAssertEqual(progress.blockedBy, .storageFailure)
            } else {
                XCTAssertEqual(progress.verifiedThrough, min(page.index, gap - 1))
                XCTAssertEqual(progress.blockedBy, page.index < gap ? nil : .missing(gap))
            }
        }
        let absent = Set(missing.map(\.rawPath))
        XCTAssertEqual(absent.count, 3)
        let originals = Dictionary(uniqueKeysWithValues: source.map { ($0.rawPath, $0) })
        let before = try audit(replay.archive, originals: originals, absent: absent)
        for _ in 0..<2 {
            replay.archive.close()
            replay.archive = try open()
            XCTAssertEqual(replay.archive.state, .ready)
            XCTAssertEqual(try audit(replay.archive, originals: originals, absent: absent), before)
            assertEvidenceBlocks(replay.archive, scopes: scopes, newest: newest)
        }

        // Replay a committed identity on a later day with a different synthetic payload.
        let prior = source[32 + random.offset(count / 4)]
        let different = synthetic(prior.index, session: prior.scope.session, timestamp: prior.timestamp + 1)
        replay.day = days[2]
        XCTAssertThrowsError(try deliver(notifications(different, message: 1, count: 9), to: &replay)) {
            XCTAssertEqual($0 as? CoreError, .conflict)
        }
        XCTAssertEqual(replay.archive.state, .faulted(.conflictingReplay))
        let directory = replay.archive.root.appendingPathComponent("quarantine")
        let quarantined = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(quarantined.count, 1)
        let evidence = "quarantine/" + (try XCTUnwrap(quarantined.first))
        XCTAssertEqual(try Data(contentsOf: replay.archive.root.appendingPathComponent(evidence)), different)
        XCTAssertEqual(try audit(replay.archive, originals: originals, absent: absent), before)
        let report = SessionReport(pagesPerSession: count, scopeDirectories: scopes.map(\.directoryName),
                                   missing: missing, conflictOriginal: prior.rawPath, conflictEvidence: evidence)
        let exportParent = try makeReplaySandbox()
        defer { try? FileManager.default.removeItem(at: exportParent) }
        let export = exportParent.appendingPathComponent("export")
        try exportReplay(replay.archive, to: export, report: JSONEncoder().encode(report))
        for _ in 0..<2 {
            replay.archive.close()
            replay.archive = try open()
            XCTAssertEqual(replay.archive.state, .faulted(.conflictingReplay))
            assertEvidenceBlocks(replay.archive, scopes: scopes, newest: newest)
            XCTAssertEqual(try Data(contentsOf: replay.archive.root.appendingPathComponent(prior.rawPath)), prior.bytes)
            XCTAssertEqual(try Data(contentsOf: replay.archive.root.appendingPathComponent(evidence)), different)
        }
        try publishForPython(export)
    }

    private func deliver(_ packets: [Data], to replay: inout NotificationReplay) throws -> [ReplayRoute] {
        try packets.flatMap { try replay.receive($0) }
    }

    private func interruptCapture(_ page: SourcePage, packets: [Data], replay: inout NotificationReplay,
                                  files: TestFiles, diskFull: Bool) throws {
        let archive = replay.archive
        let primary = archive.root.appendingPathComponent(page.rawPath)
        let backup = try XCTUnwrap(archive.backupRoot).appendingPathComponent(page.rawPath)
        if !diskFull {
            files.after = { operation, path in
                if operation == "write" && path == primary { try archive.setProtectedDataAvailable(false) }
            }
        }
        files.fail = { operation, path in
            if operation == "write" && path == backup {
                throw CocoaError(diskFull ? .fileWriteOutOfSpace : .fileWriteNoPermission)
            }
        }
        defer { files.fail = nil; files.after = nil }
        XCTAssertThrowsError(try deliver(packets, to: &replay)) {
            XCTAssertEqual(($0 as NSError).code, diskFull ? NSFileWriteOutOfSpaceError : NSFileWriteNoPermissionError)
        }
        files.fail = nil
        files.after = nil
        XCTAssertEqual(archive.state, diskFull ? .faulted(.diskFull) : .paused)
        let blocked = archive.reverifyBoundary(scope: page.scope, oldest: page.index, newest: page.index)
        XCTAssertNil(blocked.token)
        XCTAssertEqual(blocked.blockedBy, diskFull ? .storageFailure : .protectedData)
        XCTAssertEqual(try Data(contentsOf: primary), page.bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
        if diskFull { try archive.retryAfterFreeingSpace() }
        else { try archive.setProtectedDataAvailable(true) }
        XCTAssertEqual(archive.state, .ready)
        XCTAssertEqual(archive.reverifyBoundary(scope: page.scope, oldest: page.index, newest: page.index).blockedBy,
                       .missing(page.index))
    }

    private func assertEvidenceBlocks(_ archive: Archive, scopes: [PageScope], newest: UInt32) {
        for scope in scopes {
            for result in [archive.boundary(scope: scope, oldest: 0, newest: newest),
                           archive.reverifyBoundary(scope: scope, oldest: 0, newest: newest)] {
                XCTAssertNil(result.verifiedThrough)
                XCTAssertNil(result.token)
                XCTAssertEqual(result.blockedBy, .storageFailure)
            }
        }
    }

    private func audit(_ archive: Archive, originals: [String: SourcePage],
                       absent: Set<String>) throws -> [String: LedgerEntry] {
        let backup = try XCTUnwrap(archive.backupRoot)
        var rows: [String: LedgerEntry] = [:]
        try archive.forEachEntry { row in
            let source = try XCTUnwrap(originals[row.rawPath], row.rawPath)
            XCTAssertEqual(row.scope, source.scope)
            XCTAssertEqual(row.index, source.index)
            XCTAssertTrue(row.verified && row.backupVerified)
            XCTAssertEqual(row.classification, .audio)
            XCTAssertEqual(row.sha256, SHA256.hex(source.bytes))
            XCTAssertEqual(try Data(contentsOf: archive.root.appendingPathComponent(row.rawPath)), source.bytes)
            XCTAssertEqual(try Data(contentsOf: backup.appendingPathComponent(row.rawPath)), source.bytes)
            XCTAssertNil(rows.updateValue(row, forKey: row.rawPath))
        }
        XCTAssertEqual(Set(rows.keys), Set(originals.keys).subtracting(absent))
        return rows
    }

    /// Swift's offline Linux image has no Python. Carry the captured export across the
    /// container boundary in one file for tests/test_pendant_usb_export.py.
    private func publishForPython(_ export: URL) throws {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let destination = package.appendingPathComponent(".build/sync-everything-export.tar")
        let temporary = destination.deletingLastPathComponent().appendingPathComponent("\(UUID()).tar")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-cf", temporary.path, "-C", export.path, "."]
        try tar.run()
        tar.waitUntilExit()
        guard tar.terminationStatus == 0 else { throw CoreError.storageFailure }
        guard rename(temporary.path, destination.path) == 0 else { throw LocalFiles.posixError() }
    }
}
#endif
