import Foundation
import XCTest
@testable import PendantCore

private struct SeededReplay: RandomNumberGenerator {
    var state: UInt64

    // SplitMix64 also gives seed zero a non-degenerate sequence.
    mutating func next() -> UInt64 {
        state &+= 0x9e3779b97f4a7c15
        var word = state
        word = (word ^ (word >> 30)) &* 0xbf58476d1ce4e5b9
        word = (word ^ (word >> 27)) &* 0x94d049bb133111eb
        return word ^ (word >> 31)
    }

    mutating func offset(_ count: Int) -> Int { Int(next() % UInt64(count)) }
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
    let evidencePaths: [String]
}

final class SyncEverythingReplayTests: XCTestCase {
    func testSeededMultiDaySyncAccountsForEverySourcePage() throws {
        let env = ProcessInfo.processInfo.environment
        let seeds: [UInt64]
        if let input = env["PENDANT_REPLAY_SEED"] {
            let hex = input.lowercased().hasPrefix("0x")
            seeds = [try XCTUnwrap(UInt64(hex ? String(input.dropFirst(2)) : input, radix: hex ? 16 : 10),
                                   "Invalid PENDANT_REPLAY_SEED: \(input)")]
        } else {
            seeds = [0x5eed_2026_1202, 7, 0xc0ffee]
        }
        for (ordinal, seed) in seeds.enumerated() {
            print("PENDANT_REPLAY_SEED=\(seed)")
            try runReplay(seed: seed, exportPath: ordinal == 0 ? env["PENDANT_REPLAY_EXPORT"] : nil)
        }
    }

    private func runReplay(seed: UInt64, exportPath: String?) throws {
        // PENDANT_REPLAY_SOAK=1 runs 32,768 source pages with the same fault families.
        let count = ProcessInfo.processInfo.environment["PENDANT_REPLAY_SOAK"] == "1" ? 16_384 : 1_536
        var random = SeededReplay(state: seed)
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
        // Foundation honors TMPDIR. If it points into shared memory, leave room
        // for both sessions, backup, lookup files and the staged export.
        var scratch = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        if scratch.path == "/dev/shm" || scratch.path.hasPrefix("/dev/shm/") {
            let capacity = try scratch.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
            if (capacity ?? 0) < count * 96 * 1024 { scratch = URL(fileURLWithPath: "/tmp", isDirectory: true) }
        }
        let sandbox = try makeReplaySandbox(in: scratch)
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let files = TestFiles(base: LocalFiles(protection: .completeUnlessOpen))
        func open() throws -> Archive { try openReplayArchive(in: sandbox, local: files.base, files: files) }
        var replay = NotificationReplay(archive: try open(), device: scopes[0].device, day: days[0],
                                        expected: Set(0..<UInt32(count)))
        defer { replay.archive.close() }
        var missing: [AccountedLoss] = []
        var inventory: [ReplayEvidence] = []
        let gaps = [3 * count / 4 + random.offset(count / 8), count + 5 + random.offset(12)]
        let diskFull = 32 + random.offset(count / 4)
        let locked = count + 32 + random.offset(count / 4)
        #if os(Linux)
        let kills: [Int: ReplayFault] = [
            count / 2 + random.offset(32): .primary(.pageWritten),
            count / 2 + 32 + random.offset(32): .primary(.pageRenamed),
            count / 2 + 64 + random.offset(32): .backup(.pageWritten),
            count / 2 + 96 + random.offset(32): .backup(.pageRenamed),
            count + count / 2 + random.offset(32): .ledger(.ledgerWritten),
            count + count / 2 + 32 + random.offset(32): .ledger(.ledgerSynced),
        ]
        #endif
        let truncated = source.count - 1 - random.offset(12)
        let newest = UInt32(count - 1)
        for (ordinal, page) in source.enumerated() {
            replay.day = page.day
            let bytes = ordinal == truncated ? page.bytes.dropLast() : page.bytes
            // Keep the *whole* synthetic BLE notification at or below 20 bytes.
            var packets = notifications(bytes, message: UInt64(ordinal + 1), count: 9)
            XCTAssertTrue(packets.allSatisfy { $0.count <= 20 })
            packets.shuffle(using: &random)
            // Drop a distinct fragment before introducing duplicates.
            if gaps.contains(ordinal) { packets.removeLast() }
            if random.offset(4) == 0 {
                let slot = random.offset(packets.count - 1)
                packets.insert(packets[slot], at: slot + 1)
            }

            #if os(Linux)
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
            #endif

            if ordinal == diskFull || ordinal == locked {
                try interruptCapture(page, packets: packets, replay: &replay, files: files, diskFull: ordinal == diskFull)
            }

            if gaps.contains(ordinal) {
                XCTAssertTrue(try deliver(packets, to: &replay).isEmpty)
                missing.append(AccountedLoss(page, reason: "incomplete fragments"))
            } else if ordinal == truncated {
                for (session, scope) in scopes.enumerated() {
                    let boundary = replay.archive.reverifyBoundary(scope: scope, oldest: 0, newest: newest)
                    let gap = UInt32(gaps[session] % count)
                    if session == 0 { XCTAssertGreaterThan(gap, 1_024) }
                    XCTAssertEqual(boundary.verifiedThrough, gap - 1)
                    XCTAssertEqual(boundary.token?.upTo, gap - 1)
                    XCTAssertEqual(boundary.blockedBy, .missing(gap))
                }
                XCTAssertEqual(try deliver(packets, to: &replay), [.evidence(page.index)])
                let evidence = ReplayEvidence(folder: "unverified", index: page.index, captured: bytes)
                inventory.append(evidence)
                XCTAssertEqual(try Data(contentsOf: replay.archive.root.appendingPathComponent(evidence.source)), bytes)
                missing.append(AccountedLoss(page, reason: "truncated storage buffer", evidencePath: evidence.path))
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
        let conflicting = ReplayEvidence(folder: "conflicts", index: prior.index, captured: different)
        try replay.archive.preserveUnverifiedCapture(different, index: prior.index, conflictingReplay: true)
        inventory.append(conflicting)
        replay.day = days[2]
        XCTAssertThrowsError(try deliver(notifications(different, message: 1, count: 9), to: &replay)) {
            XCTAssertEqual($0 as? CoreError, .conflict)
        }
        XCTAssertEqual(replay.archive.state, .faulted(.conflictingReplay))
        let directory = replay.archive.root.appendingPathComponent("quarantine")
        let quarantined = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(quarantined.count, 1)
        let quarantine = ReplayEvidence(folder: "quarantine", index: prior.index, captured: different,
                                        sourceName: try XCTUnwrap(quarantined.first))
        inventory.append(quarantine)
        XCTAssertEqual(try Data(contentsOf: replay.archive.root.appendingPathComponent(quarantine.source)), different)
        XCTAssertEqual(try audit(replay.archive, originals: originals, absent: absent), before)
        let report = SessionReport(pagesPerSession: count, scopeDirectories: scopes.map(\.directoryName),
                                   missing: missing, conflictOriginal: prior.rawPath, conflictEvidence: quarantine.path,
                                   evidencePaths: inventory.map(\.path).sorted())
        let exportParent = try makeReplaySandbox(in: scratch)
        defer { try? FileManager.default.removeItem(at: exportParent) }
        let export = exportParent.appendingPathComponent("export")
        try exportReplay(replay.archive, to: export, report: JSONEncoder().encode(report), evidence: inventory)
        for _ in 0..<2 {
            replay.archive.close()
            replay.archive = try open()
            XCTAssertEqual(replay.archive.state, .faulted(.conflictingReplay))
            assertEvidenceBlocks(replay.archive, scopes: scopes, newest: newest)
            XCTAssertEqual(try Data(contentsOf: replay.archive.root.appendingPathComponent(prior.rawPath)), prior.bytes)
            XCTAssertEqual(try Data(contentsOf: replay.archive.root.appendingPathComponent(quarantine.source)), different)
        }
        if let exportPath { try publishForPython(export, to: URL(fileURLWithPath: exportPath)) }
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
    private func publishForPython(_ export: URL, to destination: URL) throws {
        #if os(macOS) || os(Linux)
        let temporary = destination.deletingLastPathComponent().appendingPathComponent("\(UUID()).tar")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-cf", temporary.path, "-C", export.path, "."]
        try tar.run()
        tar.waitUntilExit()
        guard tar.terminationStatus == 0 else { throw CoreError.storageFailure }
        try FileManager.default.moveItem(at: temporary, to: destination)
        #else
        throw XCTSkip("Publishing a tar for Python requires a desktop test host")
        #endif
    }
}
