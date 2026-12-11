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

    func testLockedCaptureEntryReplaysRestoreAndRejectsSizeMismatchWithClassBSimulation() throws {
        let sandbox = try sandbox()
        let files = SimulatedClassBFiles()
        let archive = try Archive(root: sandbox, backupRoot: nil,
                                  local: LocalFiles(protection: .completeUnlessOpen),
                                  files: files)
        let (_, entry0) = try archive.captureEntry(storageBuffer: synthetic(0), scope: scope(), index: 0, day: "2026-11-17")
        let (_, entry2) = try archive.captureEntry(storageBuffer: synthetic(2), scope: scope(), index: 2, day: "2026-11-17")
        let unverified = Data([0xAA, 0xBB, 0xCC, 0xDD])
        try archive.preserveUnverifiedCapture(unverified, index: 9, conflictingReplay: false)

        // Simulate iPhone lock: Class B denies reopening existing closed files while allowing O_CREAT and open handles.
        files.locked = true
        try archive.setProtectedDataAvailable(false)
        XCTAssertEqual(archive.state, .paused)

        // New page capture returns the committed LedgerEntry without reading closed files.
        let (_, entry1) = try archive.captureEntry(storageBuffer: synthetic(1), scope: scope(), index: 1, day: "2026-11-17")
        XCTAssertEqual(entry1.index, 1)
        XCTAssertEqual(entry1.sha256, SHA256.hex(synthetic(1)))

        // Existing replay succeeds while locked after checking hash, lookup presence, regular file and size.
        try archive.verifyOrRestorePrimary(synthetic(0), for: entry0)

        // Re-preserving an existing content-addressed unverified file and saving a new one both succeed while locked.
        try archive.preserveUnverifiedCapture(unverified, index: 9, conflictingReplay: false)
        try archive.preserveUnverifiedCapture(Data([0x11, 0x22, 0x33]), index: 10, conflictingReplay: false)

        // A missing primary is durably restored even while locked.
        let missingPath = sandbox.appendingPathComponent(entry2.rawPath)
        try FileManager.default.removeItem(at: missingPath)
        try archive.verifyOrRestorePrimary(synthetic(2), for: entry2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: missingPath.path))

        // Unlock restores full byte-by-byte verification and sees all three entries.
        files.locked = false
        try archive.setProtectedDataAvailable(true)
        XCTAssertEqual(archive.state, .ready)
        XCTAssertEqual(archive.entries.map(\.index), [0, 2, 1])
        try archive.verifyOrRestorePrimary(synthetic(0), for: entry0)
        try archive.verifyOrRestorePrimary(synthetic(1), for: entry1)
        try archive.verifyOrRestorePrimary(synthetic(2), for: entry2)

        // Size mismatch while locked still faults integrity immediately.
        files.locked = true
        try archive.setProtectedDataAvailable(false)
        let primary0 = sandbox.appendingPathComponent(entry0.rawPath)
        try Data([0x01]).write(to: primary0)
        XCTAssertThrowsError(try archive.verifyOrRestorePrimary(synthetic(0), for: entry0))
        XCTAssertEqual(archive.state, .faulted(.integrity))
        archive.close()
    }

    func testMarkProtectedDataUnavailablePreventsLockRaceAndSkipsClosedFileReads() throws {
        let sandbox = try sandbox()
        let files = SimulatedClassBFiles()
        let archive = try Archive(root: sandbox, backupRoot: nil,
                                  local: LocalFiles(protection: .completeUnlessOpen),
                                  files: files)
        let (_, entry0) = try archive.captureEntry(storageBuffer: synthetic(0), scope: scope(), index: 0, day: "2026-11-17")
        let unverified = Data([0xAA, 0xBB, 0xCC, 0xDD])
        try archive.preserveUnverifiedCapture(unverified, index: 9, conflictingReplay: false)

        // Screen locks on main before the async work queue has run setProtectedDataAvailable(false).
        files.locked = true
        archive.markProtectedDataUnavailable()
        files.readCalls = 0

        try archive.verifyOrRestorePrimary(synthetic(0), for: entry0)
        XCTAssertEqual(files.readCalls, 0, "locked replay uses lookup + metadata fast path without opening closed files")
        try archive.preserveUnverifiedCapture(unverified, index: 9, conflictingReplay: false)
        XCTAssertEqual(archive.state, .ready)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sandbox.appendingPathComponent(".fault").path))

        // Full async lock + unlock restores full byte-by-byte verification.
        try archive.setProtectedDataAvailable(false)
        XCTAssertEqual(archive.state, .paused)
        files.locked = false
        try archive.setProtectedDataAvailable(true)
        XCTAssertEqual(archive.state, .ready)
        files.readCalls = 0
        try archive.verifyOrRestorePrimary(synthetic(0), for: entry0)
        XCTAssertGreaterThan(files.readCalls, 0, "unlocked replay reads and verifies the full primary bytes")

        // Size mismatch under markProtectedDataUnavailable() still faults integrity immediately.
        files.locked = true
        archive.markProtectedDataUnavailable()
        let primary0 = sandbox.appendingPathComponent(entry0.rawPath)
        try Data([0x01]).write(to: primary0)
        XCTAssertThrowsError(try archive.verifyOrRestorePrimary(synthetic(0), for: entry0))
        XCTAssertEqual(archive.state, .faulted(.integrity))
        archive.close()
    }

    func testLockedReplayFallsBackToMetadataWhenClassBAccessDeniedBeforeFlagUpdate() throws {
        let sandbox = try sandbox()
        let files = SimulatedClassBFiles()
        let archive = try Archive(root: sandbox, backupRoot: nil,
                                  local: LocalFiles(protection: .completeUnlessOpen),
                                  files: files)
        let (_, entry0) = try archive.captureEntry(storageBuffer: synthetic(0), scope: scope(), index: 0, day: "2026-11-17")
        let unverified = Data([0xAA, 0xBB, 0xCC, 0xDD])
        try archive.preserveUnverifiedCapture(unverified, index: 9, conflictingReplay: false)

        // Real iOS lock race: kernel enforces Class B (EPERM on closed file reads) BEFORE
        // protectedDataWillBecomeUnavailable updates dataAvailable / protectedDataFlag.
        files.locked = true
        try archive.verifyOrRestorePrimary(synthetic(0), for: entry0)
        XCTAssertEqual(archive.state, .ready)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sandbox.appendingPathComponent(".fault").path))
        try archive.preserveUnverifiedCapture(unverified, index: 9, conflictingReplay: false)
        XCTAssertEqual(archive.state, .ready)

        // A genuine size mismatch under the same pre-notification lock race still faults integrity immediately.
        let primary0 = sandbox.appendingPathComponent(entry0.rawPath)
        try Data([0x01]).write(to: primary0)
        XCTAssertThrowsError(try archive.verifyOrRestorePrimary(synthetic(0), for: entry0))
        XCTAssertEqual(archive.state, .faulted(.integrity))
        archive.close()
    }

    func testRetryAfterIOFaultPreservesFaultMarkerAndRecoversHealthyArchive() throws {
        let root = try sandbox()
        let initial = try Archive(root: root, backupRoot: nil)
        try capture(initial, index: 0)
        try capture(initial, index: 1)
        initial.close()

        // Simulate an archive left with a persisted `.io` fault marker on disk.
        let faultFile = root.appendingPathComponent(".fault")
        try Data("io".utf8).write(to: faultFile)

        let reopened = try Archive(root: root, backupRoot: nil)
        defer { reopened.close() }
        XCTAssertEqual(reopened.state, .faulted(.io))
        XCTAssertThrowsError(try reopened.forEachEntry { _ in }) {
            XCTAssertEqual($0 as? CoreError, .storageFailure)
        }

        try reopened.retryAfterIOFault()
        XCTAssertEqual(reopened.state, .ready)
        XCTAssertFalse(FileManager.default.fileExists(atPath: faultFile.path))
        let archivedFaults = try FileManager.default.contentsOfDirectory(
            atPath: root.appendingPathComponent("recovery/faults").path
        )
        XCTAssertEqual(archivedFaults.count, 1)
        XCTAssertEqual(reopened.entries.map(\.index), [0, 1])

        // A Class B access error during open pauses cleanly instead of faulting `.io`.
        reopened.close()
        let locked = SimulatedClassBFiles()
        locked.locked = true
        let paused = try Archive(root: root, backupRoot: nil,
                                 local: LocalFiles(protection: .completeUnlessOpen),
                                 files: locked, protectedDataAvailable: true)
        defer { paused.close() }
        XCTAssertEqual(paused.state, .paused)
        XCTAssertFalse(FileManager.default.fileExists(atPath: faultFile.path))
        XCTAssertTrue(paused.lastFaultDetail?.contains("kind=paused-access") == true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(".last-fault.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("recovery/last-fault.txt").path))
        locked.locked = false
        try paused.setProtectedDataAvailable(true)
        XCTAssertEqual(paused.state, .ready)
    }

    func testFastSealedRecoveryRebuildsMissingLookupAndMatchesSHA256Vectors() throws {
        XCTAssertEqual(archiveSHA256(Data()), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(archiveSHA256(Data("abc".utf8)), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")

        let root = try sandbox()
        let current = try scope()
        let initial = try Archive(root: root, backupRoot: nil)
        for index in UInt32(0)..<50 {
            try capture(initial, index: index)
        }
        initial.close()

        // Remove one lookup file and add a stray pending file; fast recovery must rebuild the lookup and preserve pending.
        let missingLookup = root.appendingPathComponent("ledger/index/\(current.directoryName)/25.json")
        let originalLookup = try Data(contentsOf: missingLookup)
        try FileManager.default.removeItem(at: missingLookup)
        let strayPending = root.appendingPathComponent("raw/.pending-\(UUID().uuidString)")
        try Data("stray".utf8).write(to: strayPending)

        var recoveredCount = 0
        let reopened = try Archive(root: root, backupRoot: nil, onRecoveredEntry: { _ in recoveredCount += 1 })
        defer { reopened.close() }
        XCTAssertEqual(reopened.state, .ready)
        XCTAssertEqual(recoveredCount, 50)
        XCTAssertEqual(reopened.entries.count, 50)
        XCTAssertEqual(try Data(contentsOf: missingLookup), originalLookup)
        XCTAssertFalse(FileManager.default.fileExists(atPath: strayPending.path))
        let pendingDir = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("recovery/pending").path)
        XCTAssertEqual(pendingDir.count, 1)

        // New append immediately appears in cached forEachEntry.
        try capture(reopened, index: 50)
        XCTAssertEqual(reopened.entries.count, 51)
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
        try capture(archive, index: 1)
        let committed = archive.entries
        let entry = try XCTUnwrap(committed.first)
        archive.close()
        let lookup = sandbox.appendingPathComponent("ledger/index/\(current.directoryName)/0.json")
        let originalLookup = try Data(contentsOf: lookup)
        try FileManager.default.removeItem(at: lookup)
        // The recovered index must derive from the committed segment, even when raw
        // bytes are no longer trustworthy.
        try Data("damage".utf8).write(to: sandbox.appendingPathComponent(entry.rawPath))
        var recovered: [LedgerEntry] = []
        let reopened = try Archive(root: sandbox, backupRoot: nil, onRecoveredEntry: { recovered.append($0) })
        XCTAssertEqual(recovered, committed)
        XCTAssertEqual(reopened.entries, committed)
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

    #if canImport(Darwin)
    func testRecoveryWithVarAliasPreservesPendingEvidenceAndRoutesOrphan() throws {
        let root = try sandbox()
        let varPath = root.path.hasPrefix("/private/var/") ? String(root.path.dropFirst("/private".count)) : root.path
        try XCTSkipUnless(varPath.hasPrefix("/var/"), "Requires a fixture under /var or /private/var")
        let path = "raw/2026-11-16/\(try scope().directoryName)/0.page"
        let evidence = root.appendingPathComponent("recovery/pending/.pending-saved")
        let local = LocalFiles()
        try local.writeOnce(synthetic(0), to: root.appendingPathComponent(path))
        try local.writeOnce(Data("saved".utf8), to: evidence)

        let spellings = [varPath, "/private" + varPath].map { URL(fileURLWithPath: $0, isDirectory: true) }
        let alias = try spellings.first { spelling in
            let standardized = spelling.standardizedFileURL
            guard (try? LocalFiles.checkPath(standardized)) != nil else { return false }
            let items = try XCTUnwrap(FileManager.default.enumerator(at: standardized, includingPropertiesForKeys: nil))
            let recovery = try XCTUnwrap(items.compactMap { $0 as? URL }
                .first { $0.lastPathComponent == "recovery" })
            return recovery.deletingLastPathComponent().path != standardized.path
        }
        guard let alias else { throw XCTSkip("Foundation used the same root spelling during enumeration") }

        let archive = try Archive(root: alias, backupRoot: nil)
        XCTAssertEqual(archive.state, .ready)
        XCTAssertTrue(archive.entries.isEmpty)
        try capture(archive, index: 0)
        XCTAssertEqual(archive.entries.first?.rawPath, path)
        XCTAssertEqual(try local.read(evidence), Data("saved".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: evidence.deletingLastPathComponent().path),
                       [evidence.lastPathComponent])
    }
    #endif

    func testMigrationRecoversInterruptedCaptureAndPreservesRoute() throws {
        try assertInterruptedCaptureRecovery(ownerRecovery: false)
    }

    func testOwnerMarkerRecoveryRecoversInterruptedCaptureAndPreservesRoute() throws {
        try assertInterruptedCaptureRecovery(ownerRecovery: true)
    }

    private func assertInterruptedCaptureRecovery(ownerRecovery: Bool) throws {
        let root = try sandbox()
        let scope = try scope().directoryName
        let marker = root.appendingPathComponent("ledger/.raw-layout-v2")
        let fault = root.appendingPathComponent(".fault")
        let route = root.appendingPathComponent("ledger/locations/\(scope)/0.path")
        let routeBytes = Data("raw/2026-11-16/\(scope)/0.page".utf8)
        try LocalFiles().writeOnce(routeBytes, to: route)
        if ownerRecovery { try LocalFiles().writeOnce(Data("3".utf8), to: marker) }

        let archive = try Archive(root: root, backupRoot: nil)
        if ownerRecovery {
            XCTAssertEqual(archive.state, .faulted(.integrity))
            try archive.recoverRawLayoutMarker()
        }
        XCTAssertEqual(archive.state, .ready)
        XCTAssertFalse(try LocalFiles.exists(route))
        XCTAssertFalse(try LocalFiles.exists(fault))
        XCTAssertEqual(try Data(contentsOf: marker), Data("2".utf8))
        XCTAssertTrue(archive.entries.isEmpty)

        let evidence = root.appendingPathComponent("recovery/interrupted-routes")
        let saved = try FileManager.default.contentsOfDirectory(at: evidence, includingPropertiesForKeys: nil)
        XCTAssertEqual(saved.count, 1)
        let savedRoute = try XCTUnwrap(saved.first)
        XCTAssertEqual(try Data(contentsOf: savedRoute), routeBytes)

        try capture(archive, index: 0, day: "2026-11-17")
        let replayPath = "raw/2026-11-17/\(scope)/0.page"
        XCTAssertEqual(archive.entries.first?.rawPath, replayPath)
        XCTAssertEqual(try Data(contentsOf: route), Data(replayPath.utf8))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(replayPath)), synthetic(0))
        archive.close()

        let reopened = try Archive(root: root, backupRoot: nil)
        XCTAssertEqual(reopened.state, .ready)
        XCTAssertEqual(reopened.entries.map(\.rawPath), [replayPath])
        XCTAssertEqual(try Data(contentsOf: savedRoute), routeBytes)
    }

    func testMigrationRoutesSavedOrphanAfterPreservingInterruptedRoute() throws {
        let root = try sandbox()
        let scope = try scope().directoryName
        let route = root.appendingPathComponent("ledger/locations/\(scope)/0.path")
        let interruptedPath = "raw/2026-11-16/\(scope)/0.page"
        let savedPath = "raw/2026-11-15/\(scope)/0.page"
        let savedPage = root.appendingPathComponent(savedPath)
        let local = LocalFiles()
        try local.writeOnce(Data(interruptedPath.utf8), to: route)
        try local.writeOnce(synthetic(0), to: savedPage)

        let archive = try Archive(root: root, backupRoot: nil)
        XCTAssertEqual(archive.state, .ready)
        XCTAssertTrue(archive.entries.isEmpty)
        XCTAssertEqual(try local.read(route), Data(savedPath.utf8))
        try capture(archive, index: 0)
        XCTAssertEqual(archive.entries.first?.rawPath, savedPath)
        XCTAssertEqual(try local.read(savedPage), synthetic(0))
    }

    func testMigrationRejectsUncommittedRouteWithInvalidTarget() throws {
        enum Target: CaseIterable { case directory, wrongIndex, danglingPage, danglingParent }
        for target in Target.allCases {
            let root = try sandbox()
            let scope = try scope().directoryName
            let parent = "raw/2026-11-16/\(scope)"
            let path = "\(parent)/\(target == .wrongIndex ? 1 : 0).page"
            let route = root.appendingPathComponent("ledger/locations/\(scope)/0.path")
            let routeBytes = Data(path.utf8)
            switch target {
            case .directory:
                try LocalFiles.directory(root.appendingPathComponent(path))
            case .danglingPage:
                let link = root.appendingPathComponent(path)
                try LocalFiles.directory(link.deletingLastPathComponent())
                try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root.appendingPathComponent("absent"))
            case .danglingParent:
                let link = root.appendingPathComponent(parent)
                try LocalFiles.directory(link.deletingLastPathComponent())
                try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root.appendingPathComponent("absent"))
            case .wrongIndex:
                try LocalFiles().writeOnce(synthetic(1), to: root.appendingPathComponent(path))
            }
            try LocalFiles().writeOnce(routeBytes, to: route)

            let archive = try Archive(root: root, backupRoot: nil)
            XCTAssertEqual(archive.state, .faulted(.integrity), "\(target)")
            XCTAssertEqual(try Data(contentsOf: route), routeBytes)
        }
    }

    func testMigrationRejectsCommittedRouteToMissingRawPage() throws {
        let root = try sandbox()
        let initial = try Archive(root: root, backupRoot: nil)
        try capture(initial, index: 0)
        let entry = try XCTUnwrap(initial.entries.first)
        initial.close()
        try FileManager.default.moveItem(at: root.appendingPathComponent(entry.rawPath),
                                         to: root.appendingPathComponent("saved-page"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("ledger/.raw-layout-v2"))

        let archive = try Archive(root: root, backupRoot: nil)
        let route = root.appendingPathComponent("ledger/locations/\(entry.scope.directoryName)/0.path")
        XCTAssertEqual(archive.state, .faulted(.integrity))
        XCTAssertEqual(try Data(contentsOf: route), Data(entry.rawPath.utf8))
        XCTAssertThrowsError(try capture(archive, index: 0))
    }

    func testMigrationRejectsUncommittedRouteThroughNonDirectory() throws {
        let root = try sandbox()
        let scope = try scope().directoryName
        let parent = root.appendingPathComponent("raw/2026-11-16/\(scope)")
        let route = root.appendingPathComponent("ledger/locations/\(scope)/0.path")
        let routeBytes = Data("raw/2026-11-16/\(scope)/0.page".utf8)
        let local = LocalFiles()
        try local.writeOnce(Data("saved evidence".utf8), to: parent)
        try local.writeOnce(routeBytes, to: route)

        let archive = try Archive(root: root, backupRoot: nil)
        XCTAssertEqual(archive.state, .faulted(.integrity))
        XCTAssertEqual(try local.read(route), routeBytes)
        XCTAssertEqual(try local.read(parent), Data("saved evidence".utf8))
    }

    func testMigrationRejectsDirectoryInPlaceOfRoute() throws {
        let root = try sandbox()
        let route = root.appendingPathComponent("ledger/locations/\(try scope().directoryName)/0.path")
        try LocalFiles.directory(route)

        let archive = try Archive(root: root, backupRoot: nil)
        XCTAssertEqual(archive.state, .faulted(.integrity))
        XCTAssertTrue(try route.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true)
    }

    func testMigrationRejectsUnexpectedFileInRouteScope() throws {
        let root = try sandbox()
        let extra = root.appendingPathComponent("ledger/locations/\(try scope().directoryName)/unexpected.txt")
        let bytes = Data("saved evidence".utf8)
        try LocalFiles().writeOnce(bytes, to: extra)

        let archive = try Archive(root: root, backupRoot: nil)
        XCTAssertEqual(archive.state, .faulted(.integrity))
        XCTAssertEqual(try Data(contentsOf: extra), bytes)
    }

    func testMigrationRejectsUnexpectedPendingNameInRouteScope() throws {
        let root = try sandbox()
        let extra = root.appendingPathComponent("ledger/locations/\(try scope().directoryName)/.pending-note")
        let bytes = Data("saved evidence".utf8)
        try LocalFiles().writeOnce(bytes, to: extra)

        let archive = try Archive(root: root, backupRoot: nil)
        XCTAssertEqual(archive.state, .faulted(.integrity))
        XCTAssertEqual(try Data(contentsOf: extra), bytes)
    }

    func testMigrationPreservesInterruptedRouteWriteInPendingEvidence() throws {
        let root = try sandbox()
        let scope = try scope().directoryName
        let path = "raw/2026-11-16/\(scope)/0.page"
        let route = root.appendingPathComponent("ledger/locations/\(scope)/0.path")
        let pending = route.deletingLastPathComponent().appendingPathComponent(".pending-\(UUID().uuidString)")
        let local = LocalFiles()
        try local.writeOnce(synthetic(0), to: root.appendingPathComponent(path))
        try local.writeOnce(Data(path.utf8), to: pending)

        let archive = try Archive(root: root, backupRoot: nil)
        XCTAssertEqual(archive.state, .ready)
        XCTAssertEqual(try local.read(route), Data(path.utf8))
        let evidence = try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("recovery/pending"),
                                                                    includingPropertiesForKeys: nil)
        XCTAssertEqual(try evidence.map(local.read), [Data(path.utf8)])
    }

    func testMigrationRejectsSymbolicLinkInRouteScope() throws {
        let root = try sandbox()
        let scope = try scope().directoryName
        let path = "raw/2026-11-16/\(scope)/0.page"
        let target = root.appendingPathComponent("saved-route")
        let route = root.appendingPathComponent("ledger/locations/\(scope)/0.path")
        let local = LocalFiles()
        try local.writeOnce(synthetic(0), to: root.appendingPathComponent(path))
        try local.writeOnce(Data(path.utf8), to: target)
        try LocalFiles.directory(route.deletingLastPathComponent())
        try FileManager.default.createSymbolicLink(at: route, withDestinationURL: target)

        let archive = try Archive(root: root, backupRoot: nil)
        XCTAssertEqual(archive.state, .faulted(.integrity))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: route.path), target.path)
        XCTAssertEqual(try local.read(target), Data(path.utf8))
        XCTAssertEqual(try local.read(root.appendingPathComponent(path)), synthetic(0))
    }

    func testMigrationRejectsUnexpectedScopeDirectory() throws {
        let root = try sandbox()
        let directory = root.appendingPathComponent("ledger/locations/d1-synthetic-s7-erecovery")
        try LocalFiles.directory(directory)

        let archive = try Archive(root: root, backupRoot: nil)
        XCTAssertEqual(archive.state, .faulted(.integrity))
        XCTAssertTrue(try LocalFiles.exists(directory))
    }

    func testMigrationKeepsBothIdenticalUncommittedPagesAndExistingRoute() throws {
        try assertUncommittedDuplicate(earlierBytes: synthetic(0), expected: .ready)
    }

    func testMigrationCreatesOneRouteForTwoIdenticalUncommittedPages() throws {
        try assertUncommittedDuplicate(earlierBytes: synthetic(0), expected: .ready, hasExistingRoute: false)
    }

    func testMigrationFaultsWhenUncommittedDuplicatesDiffer() throws {
        try assertUncommittedDuplicate(earlierBytes: Data("different".utf8), expected: .faulted(.conflictingReplay))
    }

    private func assertUncommittedDuplicate(earlierBytes: Data, expected: ArchiveState,
                                            hasExistingRoute: Bool = true) throws {
        let root = try sandbox()
        let scope = try scope().directoryName
        let earlierPath = "raw/2026-11-16/\(scope)/0.page"
        let earlier = root.appendingPathComponent(earlierPath)
        let laterPath = "raw/2026-11-17/\(scope)/0.page"
        let later = root.appendingPathComponent(laterPath)
        let route = root.appendingPathComponent("ledger/locations/\(scope)/0.path")
        let local = LocalFiles()
        try local.writeOnce(synthetic(0), to: later)
        try local.writeOnce(earlierBytes, to: earlier)
        if hasExistingRoute { try local.writeOnce(Data(laterPath.utf8), to: route) }

        let archive = try Archive(root: root, backupRoot: nil)
        XCTAssertEqual(archive.state, expected)
        XCTAssertTrue(archive.entries.isEmpty)
        XCTAssertEqual(try local.read(earlier), earlierBytes)
        XCTAssertEqual(try local.read(later), synthetic(0))
        let routedPath = String(decoding: try local.read(route), as: UTF8.self)
        XCTAssertEqual(routedPath, hasExistingRoute ? laterPath : earlierPath)
        if archive.state == .ready {
            try capture(archive, index: 0, day: "2026-11-18")
            XCTAssertEqual(archive.entries.first?.rawPath, routedPath)
        }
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

    func testEmptyRawLayoutMarkerBlocksConflictingReplay() throws {
        try assertInvalidRawLayoutMarkerBlocksConflictingReplay { marker in
            try LocalFiles().writeOnce(Data(), to: marker)
        }
    }

    func testDirectoryRawLayoutMarkerBlocksConflictingReplay() throws {
        try assertInvalidRawLayoutMarkerBlocksConflictingReplay { marker in
            try LocalFiles.directory(marker)
        }
    }

    func testWrongRawLayoutMarkerContentsBlockConflictingReplay() throws {
        try assertInvalidRawLayoutMarkerBlocksConflictingReplay { marker in
            try LocalFiles().writeOnce(Data("3".utf8), to: marker)
        }
    }

    func testRawLayoutMarkerAccessFailurePausesAndCanRetry() throws {
        let root = try sandbox()
        let initial = try Archive(root: root, backupRoot: nil)
        initial.close()
        let files = LockedLayoutMarker()
        let archive = try Archive(root: root, backupRoot: nil, files: files)

        XCTAssertEqual(archive.state, .paused)
        XCTAssertFalse(try LocalFiles.exists(root.appendingPathComponent(".fault")))
        XCTAssertThrowsError(try capture(archive, index: 0))
        files.locked = false
        try archive.setProtectedDataAvailable(true)
        XCTAssertEqual(archive.state, .ready)
        try capture(archive, index: 0)
    }

    func testOwnerRecoversLegacyMarkerFaultAndPreservesEvidence() throws {
        let root = try sandbox()
        let archive = try Archive(root: root, backupRoot: nil)
        try capture(archive, index: 0)
        let entry = try XCTUnwrap(archive.entries.first)
        archive.close()
        let marker = root.appendingPathComponent("ledger/.raw-layout-v2")
        let fault = root.appendingPathComponent(".fault")
        let damage = Data("3".utf8)
        try damage.write(to: marker)
        try Data("integrity".utf8).write(to: fault)

        let recovery = try Archive(root: root, backupRoot: nil)
        XCTAssertEqual(recovery.state, .faulted(.integrity))
        XCTAssertThrowsError(try capture(recovery, index: 1))
        try recovery.recoverRawLayoutMarker()
        XCTAssertEqual(recovery.state, .ready)
        XCTAssertEqual(try Data(contentsOf: marker), Data("2".utf8))
        XCTAssertFalse(try LocalFiles.exists(fault))
        let evidence = root.appendingPathComponent("recovery/raw-layout-v2")
        let incident = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: evidence,
                                                                            includingPropertiesForKeys: nil).first)
        XCTAssertEqual(try Data(contentsOf: incident.appendingPathComponent("marker")), damage)
        recovery.close()

        let reopened = try Archive(root: root, backupRoot: nil)
        var entries: [LedgerEntry] = []
        try reopened.forEachEntry { entries.append($0) }
        XCTAssertEqual(entries, [entry])
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(entry.rawPath)), synthetic(0))
        try capture(reopened, index: 1)
    }

    func testOwnerMarkerRecoveryKeepsFaultUntilEveryRouteVerifies() throws {
        let root = try sandbox()
        let current = try scope()
        let initial = try Archive(root: root, backupRoot: nil)
        try capture(initial, index: 0)
        initial.close()
        let marker = root.appendingPathComponent("ledger/.raw-layout-v2")
        let damage = Data("3".utf8)
        try damage.write(to: marker)
        let badRoute = root.appendingPathComponent("ledger/locations/\(current.directoryName)/0.path")
        try Data("raw/2026-11-19/\(current.directoryName)/0.page".utf8).write(to: badRoute)

        let archive = try Archive(root: root, backupRoot: nil)
        XCTAssertThrowsError(try archive.recoverRawLayoutMarker())
        XCTAssertEqual(archive.state, .faulted(.integrity))
        XCTAssertThrowsError(try archive.forEachEntry { _ in XCTFail("Faulted archive exposed the ledger") })
        XCTAssertThrowsError(try capture(archive, index: 1))
        let evidence = root.appendingPathComponent("recovery/raw-layout-v2")
        let incident = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: evidence,
                                                                            includingPropertiesForKeys: nil).first)
        XCTAssertEqual(try Data(contentsOf: incident.appendingPathComponent("marker")), damage)
        archive.close()
        let reopened = try Archive(root: root, backupRoot: nil)
        XCTAssertEqual(reopened.state, .faulted(.integrity))
        XCTAssertThrowsError(try reopened.recoverRawLayoutMarker())
    }

    func testOwnerMarkerRecoveryRejectsCorruptBackupPageAndKeepsFault() throws {
        let base = try sandbox()
        let root = base.appendingPathComponent("primary")
        let backup = base.appendingPathComponent("backup")
        try LocalFiles.directory(backup)
        let initial = try Archive(root: root, backupRoot: backup)
        try capture(initial, index: 0)
        let entry = try XCTUnwrap(initial.entries.first)
        initial.close()
        let page = backup.appendingPathComponent(entry.rawPath)
        let damage = Data("damaged backup bytes".utf8)
        XCTAssertEqual(try Data(contentsOf: page), synthetic(0))
        try damage.write(to: page)

        try assertOwnerRecoveryKeepsFault(root: root, backup: backup)
        XCTAssertEqual(try Data(contentsOf: page), damage)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(entry.rawPath)), synthetic(0))
    }

    func testOwnerMarkerRecoveryCanRetryAfterRestoringMissingCommittedPage() throws {
        let root = try sandbox()
        let initial = try Archive(root: root, backupRoot: nil)
        try capture(initial, index: 0)
        let entry = try XCTUnwrap(initial.entries.first)
        initial.close()
        let page = root.appendingPathComponent(entry.rawPath)
        let savedPage = root.appendingPathComponent("saved-page")
        try FileManager.default.moveItem(at: page, to: savedPage)
        try Data("3".utf8).write(to: root.appendingPathComponent("ledger/.raw-layout-v2"))

        let archive = try Archive(root: root, backupRoot: nil)
        XCTAssertThrowsError(try archive.recoverRawLayoutMarker()) {
            XCTAssertEqual($0 as? CoreError, .corruptLedger)
        }
        XCTAssertEqual(archive.state, .faulted(.integrity))
        XCTAssertTrue(try LocalFiles.exists(root.appendingPathComponent(".fault")))
        XCTAssertThrowsError(try capture(archive, index: 0))
        archive.close()

        try FileManager.default.moveItem(at: savedPage, to: page)
        let resumed = try Archive(root: root, backupRoot: nil)
        try resumed.recoverRawLayoutMarker()
        XCTAssertEqual(resumed.state, .ready)
        try capture(resumed, index: 0)
        XCTAssertEqual(resumed.entries, [entry])
        XCTAssertEqual(try Data(contentsOf: page), synthetic(0))
    }

    func testOwnerMarkerRecoveryRejectsCorruptReceiptProofAndKeepsFault() throws {
        let root = try sandbox()
        let current = try scope()
        let initial = try Archive(root: root, backupRoot: nil)
        try capture(initial, index: 0)
        let entry = try XCTUnwrap(initial.entries.first)
        let seed = ExportReceipt.start(current, first: 0, last: 0)
        let rangeHash = ExportReceipt.extend(seed, index: 0, sha256: entry.sha256)
        let legacy = ExportReceipt(version: 1, scope: current, firstIndex: 0, lastIndex: 0, rangeHash: rangeHash)
        XCTAssertThrowsError(try initial.importReceipt(legacy))
        initial.close()
        // Recreate the receipt and per-page hash left on disk by an M3 import.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let receiptBytes = try encoder.encode(legacy)
        let receiptURL = root.appendingPathComponent("receipts/\(rangeHash).json")
        try LocalFiles().writeOnce(receiptBytes, to: receiptURL)
        let proof = root.appendingPathComponent("receipts/pages/\(current.directoryName)/0.hash")
        try LocalFiles().writeOnce(Data(entry.sha256.utf8), to: proof)
        XCTAssertEqual(try Data(contentsOf: proof), Data(entry.sha256.utf8))
        let damage = Data(repeating: 48, count: 64)
        try damage.write(to: proof)

        try assertOwnerRecoveryKeepsFault(root: root, backup: nil)
        XCTAssertEqual(try Data(contentsOf: proof), damage)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(entry.rawPath)), synthetic(0))
        try Data(entry.sha256.utf8).write(to: proof)
        let recovered = try Archive(root: root, backupRoot: nil, decodeVerified: { _, _ in true })
        try recovered.recoverRawLayoutMarker()
        XCTAssertEqual(recovered.state, .ready)
        XCTAssertEqual(try Data(contentsOf: receiptURL), receiptBytes)
        let boundary = recovered.reverifyBoundary(scope: current, oldest: 0, newest: 0)
        XCTAssertEqual(boundary.blockedBy, .backupUnavailable(0))
        XCTAssertNil(boundary.token)
    }

    private func assertOwnerRecoveryKeepsFault(root: URL, backup: URL?,
                                               file: StaticString = #filePath, line: UInt = #line) throws {
        try Data("3".utf8).write(to: root.appendingPathComponent("ledger/.raw-layout-v2"))
        let archive = try Archive(root: root, backupRoot: backup)
        let fault = root.appendingPathComponent(".fault")
        let originalFault = try Data(contentsOf: fault)
        XCTAssertEqual(archive.state, .faulted(.integrity), file: file, line: line)
        XCTAssertThrowsError(try archive.recoverRawLayoutMarker(), file: file, line: line) {
            XCTAssertEqual($0 as? CoreError, .corruptLedger, file: file, line: line)
        }
        XCTAssertEqual(archive.state, .faulted(.integrity), file: file, line: line)
        XCTAssertEqual(try Data(contentsOf: fault), originalFault, file: file, line: line)
        archive.close()
        XCTAssertEqual(try Archive(root: root, backupRoot: backup).state, .faulted(.integrity), file: file, line: line)
    }

    func testInterruptedMarkerRecoveryResumesWithPreservedEvidence() throws {
        let root = try sandbox()
        let initial = try Archive(root: root, backupRoot: nil)
        try capture(initial, index: 0)
        initial.close()
        let marker = root.appendingPathComponent("ledger/.raw-layout-v2")
        let damage = Data("3".utf8)
        try damage.write(to: marker)
        let files = LockedLayoutMarker()
        files.failMarkerWrite = true
        let archive = try Archive(root: root, backupRoot: nil, files: files)
        files.locked = false
        try archive.setProtectedDataAvailable(true)
        XCTAssertThrowsError(try archive.recoverRawLayoutMarker())
        XCTAssertEqual(archive.state, .faulted(.integrity))
        XCTAssertFalse(try LocalFiles.exists(marker))
        XCTAssertTrue(try LocalFiles.exists(root.appendingPathComponent(".fault")))
        archive.close()

        let resumed = try Archive(root: root, backupRoot: nil)
        XCTAssertEqual(resumed.state, .faulted(.integrity))
        try resumed.recoverRawLayoutMarker()
        XCTAssertEqual(resumed.state, .ready)
        let evidence = root.appendingPathComponent("recovery/raw-layout-v2")
        let incidents = try FileManager.default.contentsOfDirectory(at: evidence, includingPropertiesForKeys: nil)
        XCTAssertEqual(incidents.count, 1)
        let incident = try XCTUnwrap(incidents.first)
        XCTAssertEqual(try Data(contentsOf: incident.appendingPathComponent("marker")), damage)
        XCTAssertEqual(resumed.entries.map(\.index), [0])
    }

    func testMarkerRecoveryDoesNotClearUnrelatedIntegrityFault() throws {
        let root = try sandbox()
        let initial = try Archive(root: root, backupRoot: nil)
        initial.close()
        let fault = root.appendingPathComponent(".fault")
        try Data("integrity".utf8).write(to: fault)
        let archive = try Archive(root: root, backupRoot: nil)

        XCTAssertThrowsError(try archive.recoverRawLayoutMarker())
        XCTAssertEqual(archive.state, .faulted(.integrity))
        XCTAssertTrue(try LocalFiles.exists(fault))
    }

    func testMigrationKeepsCommittedRouteAndBothIdenticalCopies() throws {
        try assertLegacyDuplicate(earlierBytes: synthetic(0), expected: .ready)
    }

    func testMigrationFaultsWhenDuplicateDiffersFromCommittedDigest() throws {
        try assertLegacyDuplicate(earlierBytes: Data("different".utf8), expected: .faulted(.conflictingReplay))
    }

    private func assertLegacyDuplicate(earlierBytes: Data, expected: ArchiveState) throws {
        let root = try sandbox()
        let current = try scope()
        let initial = try Archive(root: root, backupRoot: nil)
        try capture(initial, index: 0)
        let entry = try XCTUnwrap(initial.entries.first)
        initial.close()
        let earlier = root.appendingPathComponent("raw/2026-11-16/\(current.directoryName)/0.page")
        try LocalFiles().writeOnce(earlierBytes, to: earlier)
        try FileManager.default.removeItem(at: root.appendingPathComponent("ledger/.raw-layout-v2"))
        let route = root.appendingPathComponent("ledger/locations/\(current.directoryName)/0.path")

        let reopened = try Archive(root: root, backupRoot: nil)
        XCTAssertEqual(reopened.state, expected)
        XCTAssertEqual(try Data(contentsOf: earlier), earlierBytes)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(entry.rawPath)), synthetic(0))
        XCTAssertEqual(try Data(contentsOf: route), Data(entry.rawPath.utf8))
        if expected == .ready {
            try capture(reopened, index: 0, day: "2026-11-18")
            XCTAssertEqual(reopened.entries, [entry])
            XCTAssertFalse(try LocalFiles.exists(root.appendingPathComponent("raw/2026-11-18")))
        }
    }

    private func assertInvalidRawLayoutMarkerBlocksConflictingReplay(
        makeMarker: (URL) throws -> Void
    ) throws {
        let root = try sandbox()
        let current = try scope()
        let original = root.appendingPathComponent("raw/2026-11-16/\(current.directoryName)/0.page")
        let replay = root.appendingPathComponent("raw/2026-11-17/\(current.directoryName)/0.page")
        let route = root.appendingPathComponent("ledger/locations/\(current.directoryName)/0.path")
        try LocalFiles().writeOnce(synthetic(0), to: original)
        try makeMarker(root.appendingPathComponent("ledger/.raw-layout-v2"))

        let archive = try Archive(root: root, backupRoot: nil)
        XCTAssertEqual(archive.state, .faulted(.integrity))
        XCTAssertThrowsError(try archive.capture(storageBuffer: Data("different bytes".utf8), scope: current,
                                                 index: 0, day: "2026-11-17")) {
            XCTAssertEqual($0 as? CoreError, .storageFailure)
        }
        XCTAssertTrue(archive.entries.isEmpty)
        XCTAssertFalse(try LocalFiles.exists(replay))
        XCTAssertFalse(try LocalFiles.exists(route))
        XCTAssertEqual(try LocalFiles().read(original), synthetic(0))
        archive.close()
        XCTAssertEqual(try Archive(root: root, backupRoot: nil).state, .faulted(.integrity))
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

    /// Fails each publication a capture makes after its bytes were synced and read back: the route, the primary page,
    /// the backup page, conflict evidence and an unverified capture. Every failure keeps an exact staged copy of what it
    /// was publishing. Relaunch keeps it: in place under the capture's fault, in quarantine for a conflict, or as
    /// pending-write evidence when nothing faulted.
    func testFailedPublicationKeepsAnExactStagedCopyForRecovery() throws {
        enum Write: String, CaseIterable { case route, primary, backup, conflict, unverified }
        for write in Write.allCases {
            let sandbox = try sandbox()
            let root = sandbox.appendingPathComponent("primary")
            let backup = sandbox.appendingPathComponent("backup")
            try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
            let initial = try Archive(root: root, backupRoot: backup)
            try capture(initial, index: 0)
            initial.close()

            let blocker = PublicationBlocker()
            blocker.matches = { url in
                switch write {
                case .route: return url.pathExtension == "path"
                case .primary: return url.pathExtension == "page" && url.path.hasPrefix(root.path + "/raw/")
                case .backup: return url.path.hasPrefix(backup.path + "/")
                case .conflict: return url.path.hasPrefix(root.path + "/quarantine/")
                case .unverified: return url.path.hasPrefix(root.path + "/unverified/")
                }
            }
            let archive = try Archive(root: root, backupRoot: backup, local: LocalFiles(beforePublish: blocker.block))
            switch write {
            case .conflict:
                XCTAssertThrowsError(try archive.capture(storageBuffer: synthetic(9), scope: scope(), index: 0,
                                                         day: "2026-11-17"), write.rawValue)
            case .unverified:
                XCTAssertThrowsError(try archive.preserveUnverifiedCapture(synthetic(1), index: 1, conflictingReplay: false),
                                     write.rawValue)
            default:
                XCTAssertThrowsError(try capture(archive, index: 1), write.rawValue)
            }
            let target = try XCTUnwrap(blocker.blocked, write.rawValue)
            let staged = try XCTUnwrap(blocker.staged, write.rawValue)
            let parent = target.deletingLastPathComponent()
            let kept = try FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix(".pending-") }
            XCTAssertEqual(try kept.map { try Data(contentsOf: $0) }, [staged], "\(write): an exact staged copy is kept")
            archive.close()
            try FileManager.default.removeItem(at: target)

            let reopened = try Archive(root: root, backupRoot: backup, decodeVerified: { _, _ in true })
            defer { reopened.close() }
            switch write {
            case .conflict:
                XCTAssertEqual(reopened.state, .faulted(.conflictingReplay), "the conflict evidence stays in quarantine")
                XCTAssertEqual(try kept.map { try Data(contentsOf: $0) }, [staged])
            case .unverified:
                // No fault: the next open preserves the staged copy as pending-write evidence.
                XCTAssertEqual(reopened.state, .ready)
                let saved = try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("recovery/pending"),
                                                                        includingPropertiesForKeys: nil)
                XCTAssertEqual(try saved.map { try Data(contentsOf: $0) }, [staged], "\(write): preserved on relaunch")
            default:
                // The failed capture faulted the archive, and the fault holds across relaunch with the staged copy
                // untouched where it was written, for the owner's recovery.
                XCTAssertEqual(reopened.state, .faulted(.io), write.rawValue)
                XCTAssertEqual(try kept.map { try Data(contentsOf: $0) }, [staged], "\(write): kept across relaunch")
            }
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("raw/2026-11-17/\(scope().directoryName)/0.page")),
                           synthetic(0))
        }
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
        let count = ProcessInfo.processInfo.environment["PENDANT_CRASH_ITERATIONS"].flatMap(Int.init) ?? 1_000
        try assertSIGKILLRecovery(count: count, migrateM1Layout: false)
    }

    func testMigrationAfterSIGKILLAtDurabilityBoundaries() throws {
        try assertSIGKILLRecovery(count: LocalFiles.Stage.allCases.count + 1, migrateM1Layout: true)
    }

    private func assertSIGKILLRecovery(count: Int, migrateM1Layout: Bool) throws {
        let base = try sandbox()
        let current = try scope()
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

            if migrateM1Layout {
                // Leave the interrupted files in the same layout as a pre-marker writer.
                try FileManager.default.moveItem(at: root.appendingPathComponent("ledger/.raw-layout-v2"),
                                                 to: sandbox.appendingPathComponent("marker"))
            }
            let reopened = try Archive(root: root, backupRoot: backup, decodeVerified: { _, _ in true })
            let shouldHaveEntry = stage == 2 || stage == 3
            XCTAssertEqual(reopened.state, .ready, "Trial \(trial)")
            XCTAssertEqual(reopened.reverifyBoundary(scope: current, oldest: 0, newest: 1).token?.upTo,
                           shouldHaveEntry ? 1 : 0, "Trial \(trial), stage \(stage)")
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("raw/2026-11-17/\(current.directoryName)/0.page")),
                           synthetic(0))
            // Only migration of a route with no final page should choose a fresh path.
            try capture(reopened, index: 1, day: "2026-11-18")
            let originalPath = "raw/2026-11-17/\(current.directoryName)/1.page"
            let retiredRoute = migrateM1Layout && stage == 0
            let replayPath = retiredRoute ? "raw/2026-11-18/\(current.directoryName)/1.page" : originalPath
            XCTAssertEqual(reopened.entries.first(where: { $0.index == 1 })?.rawPath, replayPath)
            if retiredRoute {
                let recovery = root.appendingPathComponent("recovery/interrupted-routes")
                let routes = try FileManager.default.contentsOfDirectory(at: recovery, includingPropertiesForKeys: nil)
                XCTAssertEqual(routes.count, 1)
                XCTAssertEqual(try Data(contentsOf: XCTUnwrap(routes.first)), Data(originalPath.utf8))
            }
            XCTAssertEqual(reopened.reverifyBoundary(scope: current, oldest: 0, newest: 1).token?.upTo, 1)
            if stage == 0 || stage == stageCount - 1 {
                let evidence = root.appendingPathComponent(stage == 0 ? "recovery/pending" : "recovery/ledger")
                let saved = try FileManager.default.contentsOfDirectory(at: evidence, includingPropertiesForKeys: nil)
                XCTAssertEqual(saved.count, 1)
                if retiredRoute {
                    XCTAssertEqual(try Data(contentsOf: XCTUnwrap(saved.first)), synthetic(1))
                }
            }
            reopened.close()
            try FileManager.default.removeItem(at: sandbox)
        }
    }
    #endif
}

/// Makes one matching publication fail after its temporary file was synced and read back, by occupying the target.
private final class PublicationBlocker: @unchecked Sendable {
    var matches: (URL) -> Bool = { _ in false }
    private(set) var blocked: URL?
    private(set) var staged: Data?

    func block(_ target: URL) {
        guard blocked == nil, matches(target) else { return }
        let parent = target.deletingLastPathComponent()
        let pending = (try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)) ?? []
        staged = pending.first { $0.lastPathComponent.hasPrefix(".pending-") }.flatMap { try? Data(contentsOf: $0) }
        blocked = target
        FileManager.default.createFile(atPath: target.path, contents: Data("occupied".utf8))
    }
}

private final class NoReopenFiles: DurableFiles {
    private let base = LocalFiles(protection: .completeUnlessOpen)

    func read(_ url: URL) throws -> Data { throw CocoaError(.fileReadNoPermission) }
    func writeOnce(_ bytes: Data, to url: URL) throws { try base.writeOnce(bytes, to: url) }
    func append(_ bytes: Data, through handle: FileHandle, at url: URL) throws {
        try base.append(bytes, through: handle, at: url)
    }
}

private final class SimulatedClassBFiles: DurableFiles {
    private let base = LocalFiles(protection: .completeUnlessOpen)
    var locked = false
    var readCalls = 0

    func read(_ url: URL) throws -> Data {
        readCalls += 1
        if locked { throw CocoaError(.fileReadNoPermission) }
        return try base.read(url)
    }

    func writeOnce(_ bytes: Data, to url: URL) throws {
        if locked && FileManager.default.fileExists(atPath: url.path) {
            throw CocoaError(.fileWriteNoPermission)
        }
        try base.writeOnce(bytes, to: url)
    }

    func append(_ bytes: Data, through handle: FileHandle, at url: URL) throws {
        try base.append(bytes, through: handle, at: url)
    }
}

private final class LockedLayoutMarker: DurableFiles {
    private let base = LocalFiles()
    var locked = true
    var failMarkerWrite = false

    func read(_ url: URL) throws -> Data {
        if locked && url.lastPathComponent == ".raw-layout-v2" { throw CocoaError(.fileReadNoPermission) }
        return try base.read(url)
    }

    func writeOnce(_ bytes: Data, to url: URL) throws {
        if failMarkerWrite && url.lastPathComponent == ".raw-layout-v2" { throw CocoaError(.fileWriteOutOfSpace) }
        try base.writeOnce(bytes, to: url)
    }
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
