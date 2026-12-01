import Foundation
import XCTest
@testable import PendantCore
#if os(Linux)
import Glibc
#endif

final class RecoveryTests: XCTestCase {
    private func sandbox() throws -> URL {
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("pendant-recovery-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    private func scope() throws -> PageScope {
        try PageScope(device: "synthetic-device", session: 7, epoch: "recovery")
    }

    private func capture(_ archive: Archive, index: UInt32, day: String = "2026-11-17") throws {
        try archive.capture(storageBuffer: synthetic(index), scope: scope(), index: index, day: day)
    }

    func testProtectedDataPausesClosedFileReadsButAllowsNewCapture() throws {
        let sandbox = try sandbox()
        let archive = try Archive(root: sandbox, backupRoot: nil,
                                  local: LocalFiles(protection: .completeUnlessOpen),
                                  files: NoReopenFiles())
        try capture(archive, index: 0)
        try archive.setProtectedDataAvailable(false)
        XCTAssertEqual(archive.state, .paused)
        XCTAssertEqual(try archive.boundary(scope: scope(), oldest: 0, newest: 0).blockedBy, .protectedData)
        try capture(archive, index: 1)
        XCTAssertThrowsError(try capture(archive, index: 0))
        XCTAssertEqual(archive.state, .paused)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sandbox.appendingPathComponent(".fault").path))
        archive.close()
        let reopen = try Archive(root: sandbox, backupRoot: nil, protection: .completeUnlessOpen,
                                 protectedDataAvailable: false)
        XCTAssertEqual(reopen.state, .paused)
        try reopen.setProtectedDataAvailable(true)
        XCTAssertEqual(reopen.state, .ready)
        XCTAssertEqual(reopen.entries.map(\.index), [0, 1])
    }

    func testPrimaryOnlyReceiptCannotQualifyAsBackup() throws {
        let sandbox = try sandbox()
        let current = try scope()
        let archive = try Archive(root: sandbox, backupRoot: nil, decodeVerified: { _, _ in true })
        try capture(archive, index: 0)
        let entry = try XCTUnwrap(archive.entries.first)
        let seed = ExportReceipt.start(current, first: 0, last: 0)
        let hash = ExportReceipt.extend(seed, index: 0, sha256: entry.sha256)
        let receipt = ExportReceipt(scope: current, firstIndex: 0, lastIndex: 0, rangeHash: hash)
        XCTAssertThrowsError(try archive.importReceipt(receipt))
        let boundary = archive.reverifyBoundary(scope: current, oldest: 0, newest: 0)
        XCTAssertEqual(boundary.blockedBy, .backupUnavailable(0))
        XCTAssertNil(boundary.token)
    }

    func testReceiptMustCoverEveryRawPageAndProductionDecodeRemainsBlocked() throws {
        let sandbox = try sandbox()
        let current = try scope()
        let (root, backup, id) = try receiptDirectories(in: sandbox)
        let archive = try Archive(root: root, backupRoot: backup)
        try capture(archive, index: 0)
        try capture(archive, index: 2)
        let first = try XCTUnwrap(archive.entries.first)
        let firstCopy = backup.appendingPathComponent(first.rawPath)
        try FileManager.default.removeItem(at: firstCopy)
        XCTAssertEqual(archive.boundary(scope: current, oldest: 0, newest: 2).blockedBy, .backupUnavailable(0))
        try FileManager.default.copyItem(at: root.appendingPathComponent(first.rawPath), to: firstCopy)
        let hashes = Dictionary(uniqueKeysWithValues: (UInt32(0)...2).map { (String($0), SHA256.hex(synthetic($0))) })
        XCTAssertThrowsError(try archive.importReceipt(makeReceipt(current, id: id, for: 0...2, hashes: hashes)))
        XCTAssertEqual(archive.state, .ready)
        try capture(archive, index: 1)
        let receipt = try receiptReadBack(current, archive: archive, backup: backup, id: id, for: 0...2)
        XCTAssertThrowsError(try archive.importReceipt(.init(version: 2, scope: current, firstIndex: 0, lastIndex: 2,
                                                            rangeHash: "bad", destination: receipt.destination)))
        XCTAssertEqual(archive.state, .ready)
        try archive.importReceipt(receipt)
        try archive.importReceipt(receipt)
        XCTAssertEqual(archive.reverifyBoundary(scope: current, oldest: 0, newest: 2).blockedBy, .decodeUnverified(0))
        XCTAssertNil(archive.reverifyBoundary(scope: current, oldest: 0, newest: 2).token)
        archive.close()
        let reopened = try Archive(root: root, backupRoot: backup, decodeVerified: { _, _ in true })
        let preview = reopened.boundary(scope: current, oldest: 0, newest: 2)
        XCTAssertEqual(preview.verifiedThrough, 2)
        XCTAssertNil(preview.token)
        XCTAssertEqual(reopened.reverifyBoundary(scope: current, oldest: 0, newest: 2).token?.upTo, 2)
    }

    func testExportReceiptCannotReplaceFreshIndependentReadBack() throws {
        let sandbox = try sandbox()
        let current = try scope()
        let (root, backup, id) = try receiptDirectories(in: sandbox)
        let archive = try Archive(root: root, backupRoot: backup, decodeVerified: { _, _ in true })
        try capture(archive, index: 0)
        let receipt = try receiptReadBack(current, archive: archive, backup: backup, id: id, for: 0...0)
        let hashes = try XCTUnwrap(receipt.destination?.pageHashes)
        XCTAssertThrowsError(try archive.importReceipt(makeReceipt(current, id: UUID(), for: 0...0, hashes: hashes)))
        XCTAssertThrowsError(try archive.importReceipt(makeReceipt(current, id: id, for: 0...0, hashes: hashes,
                                                                   time: Date().addingTimeInterval(-301))))
        XCTAssertThrowsError(try archive.importReceipt(makeReceipt(current, id: id, for: 0...0, hashes: hashes,
                                                                   time: Date().addingTimeInterval(60))))
        try archive.importReceipt(receipt)
        XCTAssertNotNil(archive.reverifyBoundary(scope: current, oldest: 0, newest: 0).token)
        let entry = try XCTUnwrap(archive.entries.first)
        let copy = backup.appendingPathComponent(entry.rawPath)
        try FileManager.default.removeItem(at: copy)
        XCTAssertThrowsError(try archive.importReceipt(receipt))
        XCTAssertEqual(archive.reverifyBoundary(scope: current, oldest: 0, newest: 0).blockedBy, .backupUnavailable(0))
        try FileManager.default.linkItem(at: root.appendingPathComponent(entry.rawPath), to: copy)
        XCTAssertThrowsError(try archive.importReceipt(receipt))
        XCTAssertEqual(archive.reverifyBoundary(scope: current, oldest: 0, newest: 0).blockedBy, .backupUnavailable(0))
    }

    func testReceiptImportFaultsTheArchiveWhenCommittedRawBytesAreDamaged() throws {
        let sandbox = try sandbox()
        let current = try scope()
        let (root, backup, id) = try receiptDirectories(in: sandbox)
        let archive = try Archive(root: root, backupRoot: backup)
        try capture(archive, index: 0)
        let entry = try XCTUnwrap(archive.entries.first)
        let receipt = try receiptReadBack(current, archive: archive, backup: backup, id: id, for: 0...0)
        try Data("damage".utf8).write(to: root.appendingPathComponent(entry.rawPath))
        XCTAssertThrowsError(try archive.importReceipt(receipt))
        XCTAssertEqual(archive.state, .faulted(.integrity))
        XCTAssertThrowsError(try capture(archive, index: 1))
        archive.close()
        XCTAssertEqual(try Archive(root: root, backupRoot: backup).state, .faulted(.integrity))
    }

    private func receiptDirectories(in sandbox: URL) throws -> (root: URL, backup: URL, id: UUID) {
        let root = sandbox.appendingPathComponent("primary")
        let backup = sandbox.appendingPathComponent("backup")
        let id = UUID()
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        try Data(id.uuidString.utf8).write(to: backup.appendingPathComponent(".pendant-destination-id"))
        return (root, backup, id)
    }

    private func receiptReadBack(_ scope: PageScope, archive: Archive, backup: URL, id: UUID,
                                 for indices: ClosedRange<UInt32>) throws -> ExportReceipt {
        var hashes: [String: String] = [:]
        for entry in archive.entries where indices.contains(entry.index) {
            hashes[String(entry.index)] = SHA256.hex(try Data(contentsOf: backup.appendingPathComponent(entry.rawPath)))
        }
        return makeReceipt(scope, id: id, for: indices, hashes: hashes)
    }

    private func makeReceipt(_ scope: PageScope, id: UUID, for indices: ClosedRange<UInt32>,
                             hashes: [String: String], time: Date = Date()) -> ExportReceipt {
        var digest = ExportReceipt.start(scope, first: indices.lowerBound, last: indices.upperBound)
        for index in indices {
            digest = ExportReceipt.extend(digest, index: index, sha256: hashes[String(index)] ?? "")
        }
        return .init(version: 2, scope: scope, firstIndex: indices.lowerBound, lastIndex: indices.upperBound,
                     rangeHash: digest, destination: .init(id: id, verifiedAt: Int64(time.timeIntervalSince1970),
                                                          pageHashes: hashes))
    }

    func testSealedLedgerRebuildsMissingLookupFromCommittedDigest() throws {
        let sandbox = try sandbox()
        let current = try scope()
        let archive = try Archive(root: sandbox, backupRoot: nil)
        try capture(archive, index: 0)
        let entry = try XCTUnwrap(archive.entries.first)
        archive.close()
        let lookup = sandbox.appendingPathComponent("ledger/index/\(current.directoryName)/0.json")
        let originalLookup = try Data(contentsOf: lookup)
        try FileManager.default.removeItem(at: lookup)
        // The recovered index must derive from the committed segment, even when raw
        // bytes are no longer trustworthy.
        try Data("damage".utf8).write(to: sandbox.appendingPathComponent(entry.rawPath))
        let reopened = try Archive(root: sandbox, backupRoot: nil)
        XCTAssertEqual(reopened.entries, [entry])
        XCTAssertEqual(try Data(contentsOf: lookup), originalLookup)
        XCTAssertNil(reopened.reverifyBoundary(scope: current, oldest: 0, newest: 0).token)
        XCTAssertEqual(reopened.state, .faulted(.integrity))
    }

    func testLegacyOrphansKeepTheirOriginalPathAndRequireMatchingReplay() throws {
        let sandbox = try sandbox()
        let current = try scope()
        let path = "raw/2026-11-16/\(current.directoryName)/0.page"
        let raw = sandbox.appendingPathComponent(path)
        try LocalFiles().writeOnce(synthetic(0), to: raw)
        let archive = try Archive(root: sandbox, backupRoot: nil)
        XCTAssertEqual(archive.boundary(scope: current, oldest: 0, newest: 0).blockedBy, .missing(0))
        try capture(archive, index: 0)
        let entry = try XCTUnwrap(archive.entries.first)
        XCTAssertEqual(entry.rawPath, path)
        XCTAssertEqual(try Data(contentsOf: raw), synthetic(0))
        XCTAssertEqual(archive.boundary(scope: current, oldest: 0, newest: 0).blockedBy, .backupUnavailable(0))
    }

    func testRecoveryAfterOldMigrationMarkerFindsOrphanAndPreservesPendingEvidence() throws {
        let root = try sandbox()
        let current = try scope()
        let path = "raw/2026-11-16/\(current.directoryName)/0.page"
        let local = LocalFiles()
        try local.writeOnce(synthetic(0), to: root.appendingPathComponent(path))
        try local.writeOnce(Data("1".utf8), to: root.appendingPathComponent("ledger/.raw-layout"))
        let evidence = root.appendingPathComponent("recovery/pending/.pending-saved")
        try local.writeOnce(Data("saved".utf8), to: evidence)

        let archive = try Archive(root: root, backupRoot: nil)
        XCTAssertEqual(archive.state, .ready)
        XCTAssertTrue(archive.entries.isEmpty)
        archive.close()
        let reopened = try Archive(root: root, backupRoot: nil)
        let replay = Data("different bytes".utf8)
        XCTAssertThrowsError(try reopened.capture(storageBuffer: replay, scope: current, index: 0, day: "2026-11-17")) {
            XCTAssertEqual($0 as? CoreError, .conflict)
        }
        XCTAssertEqual(reopened.state, .faulted(.conflictingReplay))
        XCTAssertTrue(reopened.entries.isEmpty)
        XCTAssertEqual(try local.read(root.appendingPathComponent(path)), synthetic(0))
        XCTAssertEqual(try local.read(evidence), Data("saved".utf8))
        let quarantine = try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("quarantine"),
                                                                     includingPropertiesForKeys: nil)
        XCTAssertEqual(try quarantine.map(local.read), [replay])
    }

    func testRecoveryPreservesBothCopiesWhenOldMigrationRecordedADifferentDay() throws {
        let root = try sandbox()
        let current = try scope()
        let original = "raw/2026-11-16/\(current.directoryName)/0.page"
        let later = "raw/2026-11-17/\(current.directoryName)/0.page"
        let local = LocalFiles()
        try local.writeOnce(synthetic(0), to: root.appendingPathComponent(original))
        try local.writeOnce(Data("later".utf8), to: root.appendingPathComponent(later))
        let route = root.appendingPathComponent("ledger/locations/\(current.directoryName)/0.path")
        try local.writeOnce(Data(later.utf8), to: route)
        try local.writeOnce(Data("1".utf8), to: root.appendingPathComponent("ledger/.raw-layout"))

        let archive = try Archive(root: root, backupRoot: nil)
        XCTAssertEqual(archive.state, .faulted(.conflictingReplay))
        XCTAssertEqual(try local.read(root.appendingPathComponent(original)), synthetic(0))
        XCTAssertEqual(try local.read(root.appendingPathComponent(later)), Data("later".utf8))
        XCTAssertEqual(try local.read(route), Data(later.utf8))
    }

    func testMillionLedgerRowsStreamWithoutKeepingAHistoryInMemory() throws {
        let url = try sandbox().appendingPathComponent("million.jsonl")
        let log = try LocalFiles().create(url)
        let row = Data(("{\"synthetic\": \"" + String(repeating: "x", count: 220) + "\"}\n").utf8)
        let batch = (0..<1_000).reduce(into: Data()) { data, _ in data.append(row) }
        for _ in 0..<1_000 { try log.write(contentsOf: batch) }
        try log.close()
        var count = 0
        #if os(Linux)
        let baseline = try residentMemoryKB()
        var peak = baseline
        #endif
        let tail = try Ledger.readRecords(url) { record, position in
            guard record == row, position == UInt64(count * row.count) else { throw CoreError.corruptLedger }
            count += 1
            #if os(Linux)
            if count % 8192 == 0 { peak = max(peak, try residentMemoryKB()) }
            #endif
        }
        XCTAssertTrue(tail.isEmpty)
        XCTAssertEqual(count, 1_000_000)
        #if os(Linux)
        XCTAssertLessThan(peak - baseline, 24 * 1024, "Streaming 237 MB of JSONL should use less than 24 MiB additional RSS")
        #endif
    }

    #if os(Linux)
    private func residentMemoryKB() throws -> Int {
        let raw = try String(contentsOfFile: "/proc/self/status", encoding: .utf8)
        let row = try XCTUnwrap(raw.split(separator: "\n").first { $0.hasPrefix("VmRSS:") })
        return try XCTUnwrap(row.split(whereSeparator: \.isWhitespace).dropFirst().first.flatMap { Int($0) })
    }

    func testSIGKILLChild() throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["PENDANT_CRASH_ARCHIVE"],
              let stage = env["PENDANT_CRASH_STAGE"].flatMap(Int.init) else { return }
        let sandbox = URL(fileURLWithPath: path, isDirectory: true)
        let local = LocalFiles(stage: { event in
            if LocalFiles.Stage.allCases.firstIndex(of: event) == stage { _ = kill(getpid(), SIGKILL) }
        })
        let files = stage == LocalFiles.Stage.allCases.count ? InterruptedAppend() : nil
        let archive = try Archive(root: sandbox.appendingPathComponent("primary"),
                                  backupRoot: sandbox.appendingPathComponent("backup"), local: local, files: files)
        try capture(archive, index: 1)
        XCTFail("The crash hook did not fire")
    }

    func testSIGKILLAtDurabilityBoundaries() throws {
        let base = try sandbox()
        let current = try scope()
        let count = ProcessInfo.processInfo.environment["PENDANT_CRASH_ITERATIONS"].flatMap(Int.init) ?? 1_000
        let stageCount = LocalFiles.Stage.allCases.count + 1
        let testCase = "PendantCoreTests.RecoveryTests/testSIGKILLChild"
        var random: UInt64 = 0xa879_e921_27cb_21ef
        for trial in 0..<count {
            random ^= random << 13
            random ^= random >> 7
            random ^= random << 17
            let stage = trial < stageCount ? trial : Int(random % UInt64(stageCount))
            let sandbox = base.appendingPathComponent(String(trial))
            let root = sandbox.appendingPathComponent("primary")
            let backup = sandbox.appendingPathComponent("backup")
            try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
            let initial = try Archive(root: root, backupRoot: backup)
            try capture(initial, index: 0)
            initial.close()

            let process = Process()
            process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            process.arguments = [testCase]
            process.environment = ["PENDANT_CRASH_ARCHIVE": sandbox.path, "PENDANT_CRASH_STAGE": String(stage)]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            guard process.terminationReason == .uncaughtSignal, process.terminationStatus == SIGKILL else {
                XCTFail("Trial \(trial), stage \(stage): expected SIGKILL, got \(process.terminationStatus)")
                return
            }

            let reopened = try Archive(root: root, backupRoot: backup, decodeVerified: { _, _ in true })
            let shouldHaveEntry = stage == 2 || stage == 3
            XCTAssertEqual(reopened.state, .ready, "Trial \(trial)")
            XCTAssertEqual(reopened.reverifyBoundary(scope: current, oldest: 0, newest: 1).token?.upTo,
                           shouldHaveEntry ? 1 : 0, "Trial \(trial), stage \(stage)")
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("raw/2026-11-17/\(current.directoryName)/0.page")),
                           synthetic(0))
            // Replay on a different day and keep using the original raw page path.
            try capture(reopened, index: 1, day: "2026-11-18")
            XCTAssertEqual(reopened.reverifyBoundary(scope: current, oldest: 0, newest: 1).token?.upTo, 1)
            if stage == 0 || stage == stageCount - 1 {
                let evidence = root.appendingPathComponent(stage == 0 ? "recovery/pending" : "recovery/ledger")
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: evidence.path).count, 1)
            }
            reopened.close()
            try FileManager.default.removeItem(at: sandbox)
        }
    }
    #endif
}

private final class NoReopenFiles: DurableFiles {
    private let base = LocalFiles(protection: .completeUnlessOpen)

    func read(_ url: URL) throws -> Data { throw CocoaError(.fileReadNoPermission) }
    func writeOnce(_ bytes: Data, to url: URL) throws { try base.writeOnce(bytes, to: url) }
    func append(_ bytes: Data, through handle: FileHandle, at url: URL) throws {
        try base.append(bytes, through: handle, at: url)
    }
}

#if os(Linux)
private final class InterruptedAppend: DurableFiles {
    private let base = LocalFiles()
    func read(_ url: URL) throws -> Data { try base.read(url) }
    func writeOnce(_ bytes: Data, to url: URL) throws { try base.writeOnce(bytes, to: url) }
    func append(_ bytes: Data, through handle: FileHandle, at url: URL) throws {
        try handle.write(contentsOf: bytes.prefix(bytes.count / 2))
        _ = kill(getpid(), SIGKILL)
    }
}
#endif
