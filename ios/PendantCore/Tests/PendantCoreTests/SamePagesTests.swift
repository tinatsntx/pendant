import Foundation
import XCTest
@testable import PendantCore

/// Which copy of a page saved under two Bluetooth IDs is shown. Synthetic pages only.
final class SamePagesTests: XCTestCase {
    private var root: URL!
    private var file: URL { root.appending(path: "Assistant Library/same-pages.json") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    /// A ledger entry with its page and lookup files, both dated `saved` seconds after a fixed start.
    private func entry(_ device: String, _ index: UInt32, saved: Double, bytes: String? = nil, session: UInt32 = 3,
                       epoch: String = "keeper", verified: Bool = true) throws -> LedgerEntry {
        let scope = try PageScope(device: device, session: session, epoch: epoch)
        let entry = LedgerEntry(scope: scope, index: index, rawPath: "raw/2026-12-09/\(scope.directoryName)/\(index).page",
                                sha256: bytes ?? "bytes of \(index)", classification: .audio, verified: verified,
                                backupVerified: false, ackable: verified)
        for path in [entry.rawPath, lookup(entry)] { try touch(path, saved) }
        return entry
    }

    private func lookup(_ entry: LedgerEntry) -> String { "ledger/index/\(entry.scope.directoryName)/\(entry.index).json" }

    private func touch(_ path: String, _ saved: Double) throws {
        let url = root.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_765_000_000 + saved)], ofItemAtPath: url.path)
    }

    private func entries(_ device: String, _ pages: ClosedRange<UInt32>, saved: Double) throws -> [LedgerEntry] {
        try pages.map { try entry(device, $0, saved: saved + Double($0)) }
    }

    private func shown(_ entries: [LedgerEntry], _ filter: SamePageFilter? = nil) throws -> [String] {
        let hidden = try (filter ?? SamePageFilter()).find(in: entries, root: root).hidden
        return entries.indices.filter { !hidden.contains($0) }.map { "\(entries[$0].scope.device)\(entries[$0].index)" }.sorted()
    }

    private func run(_ first: UInt32, _ last: UInt32, _ shown: String, _ hidden: String) -> SamePages {
        SamePages(session: 3, epoch: "keeper", first: first, last: last, shown: shown, hidden: hidden)
    }

    func testOneBluetoothIDHidesNothingAndWritesNothing() throws {
        let entries = try entries("a", 1...5, saved: 0)
        let filter = SamePageFilter(file: file)
        let result = try filter.find(in: entries, root: root)
        XCTAssertTrue(result.hidden.isEmpty)
        XCTAssertTrue(result.runs.isEmpty)
        XCTAssertTrue(try filter.decisions().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path))
    }

    func testTwoPendantsWithDifferentPagesHideNothingAndWriteNothing() throws {
        let entries = try [entry("a", 1, saved: 0, bytes: "x"), entry("b", 1, saved: 1, bytes: "y"),
                           entry("a", 2, saved: 0, session: 4), entry("b", 2, saved: 1, session: 5),
                           entry("a", 3, saved: 0, epoch: "e1"), entry("b", 3, saved: 1, epoch: "e2")]
        XCTAssertTrue(try SamePageFilter(file: file).find(in: entries, root: root).hidden.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testPartialOverlapAtTheStartMiddleAndEnd() throws {
        let old = try entries("a", 4...6, saved: 0)
        for (pages, visible, hidden) in [(UInt32(1)...5, ["b1", "b2", "b3"], run(4, 5, "a", "b")),
                                         (3...7, ["b3", "b7"], run(4, 6, "a", "b")),
                                         (6...8, ["b7", "b8"], run(6, 6, "a", "b"))] {
            // Entries come in any order.
            let entries = try (old + entries("b", pages, saved: 1_000)).shuffled()
            let filter = SamePageFilter()
            XCTAssertEqual(try shown(entries, filter), ["a4", "a5", "a6"] + visible)
            XCTAssertEqual(try filter.decisions(), [hidden])
        }
    }

    func testSameNumberWithDifferentBytesShowsBoth() throws {
        var entries = try entries("a", 1...3, saved: 0) + entries("b", 1...3, saved: 100)
        entries[4] = try entry("b", 2, saved: 102, bytes: "other bytes")
        let filter = SamePageFilter()
        XCTAssertEqual(try shown(entries, filter), ["a1", "a2", "a3", "b2"])
        XCTAssertEqual(try filter.decisions(), [run(1, 1, "a", "b"), run(3, 3, "a", "b")])
    }

    func testThreeIDsShowOneCopyAndSeparateMatchesStaySeparate() throws {
        let three = try entries("c", 1...3, saved: 0) + entries("a", 1...3, saved: 100) + entries("b", 2...4, saved: 200)
        XCTAssertEqual(try shown(three), ["b4", "c1", "c2", "c3"])
        let pairs = try [entry("a", 1, saved: 1, bytes: "x"), entry("b", 1, saved: 0, bytes: "x"),
                         entry("c", 1, saved: 3, bytes: "y"), entry("d", 1, saved: 4, bytes: "y")]
        XCTAssertEqual(try shown(pairs), ["b1", "c1"])
    }

    func testUnverifiedEntriesAreNeverMatched() throws {
        XCTAssertEqual(try shown([entry("a", 1, saved: 0, verified: false), entry("b", 1, saved: 1)]), ["a1", "b1"])
    }

    /// Pages are decided one by one: a device that came back later was not first for the pages it saved then.
    func testEachPageShowsItsOwnFirstCopy() throws {
        let entries = try entries("a", 1...2, saved: 0) + entries("b", 1...4, saved: 100) + entries("a", 3...4, saved: 200)
        XCTAssertEqual(try shown(entries), ["a1", "a2", "b3", "b4"])
    }

    func testEqualDatesFallBackToTheID() throws {
        let entries = try [entry("b", 1, saved: 5), entry("a", 1, saved: 5)]
        XCTAssertEqual(try shown(entries), ["a1"])
        XCTAssertEqual(try shown(entries.reversed()), ["a1"])
    }

    /// A repair rewrites lookup files, an offload removes page files and a restore can redate both. Any of them can make
    /// the dates say the opposite, so the first choice is kept.
    func testTheFirstChoiceStaysWhenEveryDateChanges() throws {
        var entries = try entries("b", 1...3, saved: 0) + entries("a", 1...3, saved: 100)
        XCTAssertEqual(try shown(entries, SamePageFilter(file: file)), ["b1", "b2", "b3"])
        for entry in entries where entry.scope.device == "b" {
            try FileManager.default.removeItem(at: root.appending(path: entry.rawPath))
            try touch(lookup(entry), 500)
        }
        XCTAssertEqual(try shown(entries), ["a1", "a2", "a3"], "control: the dates alone would now flip it")
        XCTAssertEqual(try shown(entries, SamePageFilter(file: file)), ["b1", "b2", "b3"])
        // Neither more pages nor a third ID, however old its files look, changes a choice already made.
        entries += try [entry("a", 4, saved: 104), entry("b", 4, saved: 600)] + self.entries("0", 1...4, saved: -900)
        XCTAssertEqual(try shown(entries, SamePageFilter(file: file)), ["04", "b1", "b2", "b3"])
        XCTAssertEqual(try shown(entries.reversed(), SamePageFilter(file: file)), ["04", "b1", "b2", "b3"])
    }

    func testADamagedChoicesFileIsMadeAgainAndAFailedSaveStillFilters() throws {
        let entries = try entries("b", 1...2, saved: 0) + entries("a", 1...2, saved: 100)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{".utf8).write(to: file)
        XCTAssertEqual(try shown(entries, SamePageFilter(file: file)), ["b1", "b2"])
        XCTAssertEqual(try SamePageFilter(file: file).decisions(), [run(1, 2, "b", "a")])
        // A folder that can't be made: nothing can be saved there.
        let folder = root.appending(path: "blocked")
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: root.appending(path: "missing/folder"))
        let blocked = SamePageFilter(file: folder.appending(path: "same-pages.json"))
        XCTAssertEqual(try shown(entries, blocked), ["b1", "b2"])
        XCTAssertEqual(try blocked.decisions(), [run(1, 2, "b", "a")])
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testAHiddenPageIsNotMissing() throws {
        let scope = try PageScope(device: "b", session: 3, epoch: "keeper")
        func missing(_ gap: ClosedRange<UInt32>, _ runs: [SamePages]) -> [ClosedRange<UInt32>] {
            SamePages.missing(gap, in: scope, hidden: runs)
        }
        XCTAssertEqual(missing(5...9, []), [5...9])
        XCTAssertEqual(missing(5...9, [run(5, 9, "a", "b")]), [])
        XCTAssertEqual(missing(5...9, [run(1, 20, "a", "b")]), [])
        XCTAssertEqual(missing(5...9, [run(8, 12, "a", "b"), run(1, 5, "c", "b")]), [6...7])
        XCTAssertEqual(missing(5...9, [run(7, 7, "a", "b")]), [5...6, 8...9])
        XCTAssertEqual(missing(5...9, [run(5, 9, "b", "a")]), [5...9], "the shown copy's own ID")
        XCTAssertEqual(missing(5...UInt32.max, [run(7, .max, "a", "b")]), [5...6])
    }

    /// A real archive, closed, its lookup files lost and rebuilt from the ledger, and opened again.
    func testRelaunchAndLedgerRebuildKeepTheSameCopy() throws {
        let archiveRoot = root.appending(path: "Archive")
        func page(_ index: UInt32) -> Data {
            let frame = Data([0xb8]) + Data(repeating: UInt8(index), count: 39)
            let audio = Wire.integer(1, 0) + Wire.bytes(2, Wire.bytes(4, frame) + Wire.integer(11, 1))
            return Wire.integer(2, 3) + Wire.integer(4, UInt64(index)) + Wire.integer(5, UInt64(index))
                + Wire.bytes(6, Wire.integer(1, 1_700_000_000_000 + UInt64(index) * 1_000) + Wire.bytes(3, audio))
        }
        func open() throws -> (hidden: Set<String>, runs: [SamePages]) {
            let archive = try Archive(root: archiveRoot, backupRoot: nil)
            defer { archive.close() }
            var entries: [LedgerEntry] = []
            try archive.forEachEntry { entries.append($0) }
            XCTAssertEqual(entries.count, 9)
            let result = try SamePageFilter(file: file).find(in: entries, root: archiveRoot)
            return (Set(result.hidden.map { "\(entries[$0].scope.device)\(entries[$0].index)" }), result.runs)
        }
        for (device, pages) in [("z-old", UInt32(1)...4), ("a-new", 1...5)] {
            let archive = try Archive(root: archiveRoot, backupRoot: nil)
            for index in pages {
                try archive.capture(storageBuffer: page(index), scope: PageScope(device: device, session: 3, epoch: "keeper"),
                                    index: index, day: "2026-12-09")
            }
            archive.close()
        }
        let before = try open()
        XCTAssertEqual(before.hidden, ["a-new1", "a-new2", "a-new3", "a-new4"])
        XCTAssertEqual(before.runs, [run(1, 4, "z-old", "a-new")])
        for _ in 0..<5 { XCTAssertEqual(try open().hidden, before.hidden) }
        try FileManager.default.removeItem(at: archiveRoot.appending(path: "ledger/index"))
        XCTAssertEqual(try open().hidden, before.hidden)
        XCTAssertEqual(try open().runs, before.runs)
    }
}
