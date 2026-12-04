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
}
