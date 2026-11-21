import Foundation
import XCTest
@testable import PendantCore

final class DownloadReplayTests: XCTestCase {
    func testInterruptedSecondPassRecoversTheSameThreeRawPages() throws {
        let packetGroups = try ["single_fragment_audio_page", "three_fragments_out_of_order",
                                "diagnostic_page_no_audio"].map { name in
            try XCTUnwrap(fixture(name)["packets"] as? [String]).map(hex)
        }
        let firstPage = packetGroups[0]
        let incompletePage = try XCTUnwrap(packetGroups[1].first)
        let allPackets = packetGroups.flatMap { $0 }
        let scope = try PageScope(device: "synthetic-pendant", session: 7, epoch: "m3-replay")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let firstPass = directory.appendingPathComponent("first")
        let secondPass = directory.appendingPathComponent("second")

        // SHA-256 of each complete StorageBuffer in the pinned fixtures, including its headers.
        let expected: [UInt32: String] = [
            100: "a8f25d88819fe9ca4f4ca59c7ad9c071654dbae455dd475469adaaf35240f8ce",
            101: "55989dd77771a6297fabfc24ed281fff4296fcde452b3eaa99498198cb0a3a70",
            102: "35c2da042439d832434ce223e62f30b225385472b9c502f813690ff2f3839a9d",
        ]
        try receive(allPackets, into: firstPass, scope: scope)
        let firstHashes = try readBack(firstPass, scope: scope)
        XCTAssertEqual(firstHashes, expected)

        // Drop the connection with a fragment outstanding. The second archive must
        // show a gap even though the first archive already has the whole range.
        try receive(firstPage + [incompletePage], into: secondPass, scope: scope)
        XCTAssertEqual(try readBack(secondPass, scope: scope), [100: try XCTUnwrap(expected[100])])

        try receive(allPackets, into: secondPass, scope: scope)
        XCTAssertEqual(try readBack(secondPass, scope: scope), firstHashes)
    }

    private func receive(_ packets: [Data], into root: URL, scope: PageScope) throws {
        let archive = try Archive(root: root, backupRoot: nil)
        defer { archive.close() }
        var assembler = FragmentReassembler()
        for packet in packets {
            guard let message = try assembler.receive(packet) else { continue }
            for buffer in try FlashPage.storageBuffers(in: message) {
                let page = FlashPage(storageBuffer: buffer)
                XCTAssertEqual(page.session, scope.session)
                try archive.capture(storageBuffer: buffer, scope: scope, index: XCTUnwrap(page.index),
                                    day: "2026-11-20")
            }
        }
    }

    private func readBack(_ root: URL, scope: PageScope) throws -> [UInt32: String] {
        let archive = try Archive(root: root, backupRoot: nil)
        defer { archive.close() }
        var hashes: [UInt32: String] = [:]
        try archive.forEachEntry { entry in
            XCTAssertEqual(entry.scope, scope)
            let bytes = try Data(contentsOf: root.appendingPathComponent(entry.rawPath))
            let digest = SHA256.hex(bytes)
            XCTAssertEqual(digest, entry.sha256)
            XCTAssertNil(hashes.updateValue(digest, forKey: entry.index), "Duplicate ledger entry")
        }
        return hashes
    }
}
