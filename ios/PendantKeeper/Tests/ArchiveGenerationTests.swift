import Foundation
import XCTest
import PendantCore
@testable import PendantKeeper

/// Round 5, Codex 3 and Gemini 6: the archive's privacy generation moves synchronously when the archive
/// changes, at the commit itself, and not when nothing changed. Synthetic data only.
final class ArchiveGenerationTests: XCTestCase {
    private struct Policy: KeeperFilePolicy {
        var journalProtection: Data.WritingOptions { [] }
        func excludeFromBackup(_ directory: URL) throws {}
    }

    private func sandbox() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    func testStoringAPageMovesTheGenerationAndAReplayDoesNot() throws {
        let keeper = try KeeperArchive(root: try sandbox().appending(path: "Archive"), protectedDataAvailable: true, policy: Policy())
        let device = UUID()
        // StorageBuffer session 3, index 1.
        let bytes = Data([16, 3, 40, 1, 50, 2, 8, 1])
        let before = KeeperArchive.privacyGeneration
        XCTAssertEqual(try keeper.ingest(bytes, device: device), .stored(1, audioSeconds: 0))
        let stored = KeeperArchive.privacyGeneration
        XCTAssertNotEqual(stored, before, "the commit itself moves the generation, before any consumer is told")
        XCTAssertEqual(try keeper.ingest(bytes, device: device), .replay(1))
        XCTAssertEqual(KeeperArchive.privacyGeneration, stored, "a replay changes nothing")
        // Telling consumers does not move it, so a scan started after the commit stays current.
        let notified = expectation(description: "consumers told")
        Task { @MainActor in
            keeper.notifyConsumers()
            notified.fulfill()
        }
        wait(for: [notified], timeout: 10)
        XCTAssertEqual(KeeperArchive.privacyGeneration, stored)
        // The iPhone unlocking does: pages an earlier scan could not read become readable.
        try keeper.setProtectedDataAvailable(true)
        XCTAssertNotEqual(KeeperArchive.privacyGeneration, stored)
    }

    /// Round 6, Codex 5: the privacy epoch is told at the commit itself, synchronously, before
    /// `ingest` returns; a replay commits nothing and tells it nothing; a lock or unlock tells it too.
    func testTheCommitTellsThePrivacyEpochSynchronously() throws {
        final class Count: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            var value: Int { lock.withLock { count } }
            func add() { lock.withLock { count += 1 } }
        }
        let told = Count()
        KeeperArchive.observePrivacyChanges { told.add() }
        addTeardownBlock { KeeperArchive.observePrivacyChanges(nil) }
        let keeper = try KeeperArchive(root: try sandbox().appending(path: "Archive"), protectedDataAvailable: true, policy: Policy())
        let device = UUID()
        let bytes = Data([16, 3, 40, 1, 50, 2, 8, 1])
        let before = told.value
        XCTAssertEqual(try keeper.ingest(bytes, device: device), .stored(1, audioSeconds: 0))
        let stored = told.value
        XCTAssertGreaterThan(stored, before)
        XCTAssertEqual(try keeper.ingest(bytes, device: device), .replay(1))
        XCTAssertEqual(told.value, stored)
        try keeper.setProtectedDataAvailable(false)
        XCTAssertGreaterThan(told.value, stored)
    }

    /// Review at c61f5d4, Gemini 2: a stored page moves the generation before the commit as well as
    /// after it, so a scan running while the page lands is never taken as current; a replay moves nothing.
    func testAStoredPageMovesTheGenerationBeforeAndAfterItsCommit() throws {
        let keeper = try KeeperArchive(root: try sandbox().appending(path: "Archive"), protectedDataAvailable: true, policy: Policy())
        let device = UUID()
        let bytes = Data([16, 3, 40, 1, 50, 2, 8, 1])
        let before = KeeperArchive.privacyGeneration
        XCTAssertEqual(try keeper.ingest(bytes, device: device), .stored(1, audioSeconds: 0))
        let stored = KeeperArchive.privacyGeneration
        XCTAssertGreaterThanOrEqual(stored &- before, 3, "before the capture, at the commit and on return")
        XCTAssertEqual(try keeper.ingest(bytes, device: device), .replay(1))
        XCTAssertEqual(KeeperArchive.privacyGeneration, stored)
    }
}
