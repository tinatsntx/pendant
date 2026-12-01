import Foundation
import PendantCore
import XCTest
@testable import PendantKeeper

final class SyntheticArchiveTests: XCTestCase {
    private struct TestManifest: Decodable {
        struct File: Decodable {
            let path: String
            let sha256: String
        }
        let files: [File]
    }

    func testSyntheticPageMatchesTheAuditedEnvelope() {
        let page = FlashPage(storageBuffer: SyntheticArchive.page(130))
        XCTAssertEqual(page.index, 130)
        XCTAssertEqual(page.session, 7)
        XCTAssertEqual(page.classification, .noAudio)
        XCTAssertTrue(page.frames.isEmpty)
    }

    func testWriteSyntheticDayForVerifier() throws {
        guard let output = ProcessInfo.processInfo.environment["PENDANT_USB_TEST_EXPORT"] else {
            throw XCTSkip("Set PENDANT_USB_TEST_EXPORT to a new export folder to generate the synthetic day.")
        }
        let destination = URL(fileURLWithPath: output, isDirectory: true)
        let root = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = StorageProfile.unlessOpen
        let archive = try SyntheticArchive(root: root, profile: profile, protectedDataAvailable: true)
        defer { archive.archive.close() }
        for index: UInt32 in 0..<3 { try archive.append(index) }
        let report = TrialReport(schemaVersion: 2, profile: profile, osVersion: "synthetic",
                                 backgroundModes: [], snapshot: try archive.inspect(), events: [])
        try archive.export(to: destination, report: report.encoded())
    }

    func testRestartAndExportHaveTheSameCommittedPages() throws {
        let sandbox = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let root = sandbox.appendingPathComponent("archive")
        let first = try SyntheticArchive(root: root, profile: .afterFirstUnlock, protectedDataAvailable: true)
        try first.append(0)
        try first.append(1)
        first.archive.close()
        let reopened = try SyntheticArchive(root: root, profile: .afterFirstUnlock, protectedDataAvailable: true)
        XCTAssertEqual(try reopened.inspect().committedPages, 2)
        XCTAssertEqual(reopened.readClosedPage(), .readable)
        let destination = sandbox.appendingPathComponent("export")
        let report = Data("{}".utf8)
        try reopened.export(to: destination, report: report)
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("report.json")), report)
        let raw = destination.appendingPathComponent("raw")
        let manifest = try JSONDecoder().decode(
            TestManifest.self,
            from: Data(contentsOf: destination.appendingPathComponent("raw-manifest.json"))
        )
        var expectedDigests: [String: String] = [:]
        try reopened.archive.forEachEntry { entry in
            expectedDigests[String(entry.rawPath.dropFirst(4))] = entry.sha256
        }
        XCTAssertEqual(manifest.files.count, 2)
        for file in manifest.files {
            XCTAssertEqual(file.sha256, expectedDigests[file.path])
            XCTAssertTrue(FileManager.default.fileExists(atPath: raw.appendingPathComponent(file.path).path))
        }
        let files = try XCTUnwrap(FileManager.default.enumerator(at: raw, includingPropertiesForKeys: nil))
        let pages = try files.compactMap { item -> Data? in
            guard let url = item as? URL, url.pathExtension == "page" else { return nil }
            return try Data(contentsOf: url)
        }
        XCTAssertEqual(Set(pages), [SyntheticArchive.page(0), SyntheticArchive.page(1)])
    }

    func testExportRejectsEmptyOrDamagedArchiveWithoutPublishingFolder() throws {
        let sandbox = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let root = sandbox.appendingPathComponent("archive")
        let archive = try SyntheticArchive(root: root, profile: .unlessOpen, protectedDataAvailable: true)
        let destination = sandbox.appendingPathComponent("export")
        XCTAssertThrowsError(try archive.export(to: destination, report: Data("{}".utf8)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        try archive.append(0)
        try archive.append(1)
        let entry = try XCTUnwrap(archive.archive.entries.last)
        try Data("damaged".utf8).write(to: root.appendingPathComponent(entry.rawPath))
        XCTAssertThrowsError(try archive.export(to: destination, report: Data("{}".utf8)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: sandbox.path).contains { $0.hasPrefix(".m1-export-") })
    }
}
