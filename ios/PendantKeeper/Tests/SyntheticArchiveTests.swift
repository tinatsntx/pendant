import Foundation
import PendantCore
import XCTest
@testable import PendantKeeper

final class SyntheticArchiveTests: XCTestCase {
    func testSyntheticPageMatchesTheAuditedEnvelope() {
        let page = FlashPage(storageBuffer: SyntheticArchive.page(130))
        XCTAssertEqual(page.index, 130)
        XCTAssertEqual(page.session, 7)
        XCTAssertEqual(page.classification, .noAudio)
        XCTAssertTrue(page.frames.isEmpty)
    }

    func testRestartAndExportHaveTheSameCommittedPages() throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let root = sandbox.appendingPathComponent("archive")
        let first = try SyntheticArchive(root: root, profile: .afterFirstUnlock, protectedDataAvailable: true)
        try first.append(0)
        try first.append(1)
        first.archive.close()
        let reopened = try SyntheticArchive(root: root, profile: .afterFirstUnlock, protectedDataAvailable: true)
        XCTAssertEqual(try reopened.inspect().committedPages, 2)
        let destination = sandbox.appendingPathComponent("export")
        try reopened.copyRawPages(to: destination)
        let files = try XCTUnwrap(FileManager.default.enumerator(at: destination, includingPropertiesForKeys: nil))
        let pages = try files.compactMap { item -> Data? in
            guard let url = item as? URL, url.pathExtension == "page" else { return nil }
            return try Data(contentsOf: url)
        }
        XCTAssertEqual(Set(pages), [SyntheticArchive.page(0), SyntheticArchive.page(1)])
    }
}
