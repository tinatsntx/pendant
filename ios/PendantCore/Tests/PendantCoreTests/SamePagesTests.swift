import Foundation
import XCTest
@testable import PendantCore

/// Pages held under several Bluetooth IDs, and the order of those IDs. Synthetic pages only.
final class SamePagesTests: XCTestCase {
    private var root: URL!
    private var file: URL { root.appending(path: "Assistant Library/bluetooth-ids.json") }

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

    /// As a recordings scan sorts them.
    private func find(_ entries: [LedgerEntry]) throws -> [SamePages] {
        try SamePages.find(in: entries.sorted {
            ($0.scope.device, $0.scope.session, $0.scope.epoch, $0.index) < ($1.scope.device, $1.scope.session, $1.scope.epoch, $1.index)
        })
    }

    private func order(_ entries: [LedgerEntry], _ order: BluetoothIDOrder? = nil) throws -> [String] {
        try (order ?? BluetoothIDOrder(file: file)).order(entries, root: root)
    }

    private func saved() throws -> [String] {
        struct Saved: Decodable { let ids: [String] }
        return try JSONDecoder().decode(Saved.self, from: Data(contentsOf: file)).ids
    }

    private func write(_ text: String) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    private func run(_ first: UInt32, _ last: UInt32, _ devices: String...) -> SamePages {
        SamePages(session: 3, epoch: "keeper", first: first, last: last, devices: devices)
    }

    func testOneBluetoothIDAndDifferentPagesMatchNothing() throws {
        XCTAssertEqual(try find([]), [])
        XCTAssertEqual(try find(entries("a", 1...5, saved: 0)), [])
        XCTAssertEqual(try find([entry("a", 1, saved: 0, bytes: "x"), entry("b", 1, saved: 1, bytes: "y"),
                                 entry("a", 2, saved: 0, session: 4), entry("b", 2, saved: 1, session: 5),
                                 entry("a", 3, saved: 0, epoch: "e1"), entry("b", 3, saved: 1, epoch: "e2"),
                                 entry("a", 4, saved: 0, verified: false), entry("b", 4, saved: 1)]), [])
    }

    func testPartialOverlapAtTheStartMiddleAndEnd() throws {
        let old = try entries("a", 4...6, saved: 0)
        for (pages, same) in [(UInt32(1)...5, run(4, 5, "a", "b")), (3...7, run(4, 6, "a", "b")), (6...8, run(6, 6, "a", "b"))] {
            XCTAssertEqual(try find(old + entries("b", pages, saved: 1_000)), [same])
        }
    }

    func testDifferentBytesUnderOneNumberSplitARun() throws {
        var entries = try entries("a", 1...3, saved: 0) + entries("b", 1...3, saved: 100)
        entries[4] = try entry("b", 2, saved: 102, bytes: "other bytes")
        XCTAssertEqual(try find(entries), [run(1, 1, "a", "b"), run(3, 3, "a", "b")])
    }

    /// Every ID that holds a page is named, with some copies missing and two pairs under one number.
    func testThreeIDsWithSomeCopiesMissingAreAllNamed() throws {
        XCTAssertEqual(try find(entries("c", 1...2, saved: 0) + entries("a", 2...4, saved: 1) + entries("b", 1...5, saved: 2)),
                       [run(1, 1, "b", "c"), run(2, 2, "a", "b", "c"), run(3, 4, "a", "b")])
        var pairs: [LedgerEntry] = []
        for index in UInt32(1)...3 {
            for (device, bytes) in [("a", "x"), ("b", "y"), ("c", "x"), ("d", "y")] {
                pairs.append(try entry(device, index, saved: 0, bytes: bytes))
            }
        }
        XCTAssertEqual(try find(pairs), [run(1, 3, "a", "c"), run(1, 3, "b", "d")])
    }

    /// Each pair shares different pages, and one page is in all three: no page needs a second run to reach a copy.
    func testAChainOfOverlapsNamesEveryHolderOfEachPage() throws {
        XCTAssertEqual(try find(entries("a", 1...4, saved: 0) + entries("b", 3...7, saved: 1) + entries("c", 4...4, saved: 2)
                                + entries("c", 6...9, saved: 2) + entries("a", 9...9, saved: 0)),
                       [run(3, 3, "a", "b"), run(4, 4, "a", "b", "c"), run(6, 7, "b", "c"), run(9, 9, "a", "c")])
    }

    func testABluetoothIDNeverMatchesItself() throws {
        let twice = try entries("a", 1...2, saved: 0) + entries("a", 1...2, saved: 0) + entries("b", 5...5, saved: 1)
        XCTAssertEqual(try SamePages.find(in: twice), [])
        let split = try entries("a", 1...2, saved: 0) + [entry("a", 1, saved: 0, session: 4)] + entries("a", 1...2, saved: 0)
            + entries("b", 2...2, saved: 1)
        XCTAssertEqual(try SamePages.find(in: split), [run(2, 2, "a", "b")])
    }

    /// The IDs arrive one at a time, in every order. An ID only ever joins the end, whatever its files' dates say.
    func testIDsJoinTheEndInTheOrderTheyAppear() throws {
        for ids in [["a", "b", "c"], ["a", "c", "b"], ["b", "a", "c"], ["b", "c", "a"], ["c", "a", "b"], ["c", "b", "a"]] {
            try? FileManager.default.removeItem(at: file)
            var all = try entries(ids[0], 1...2, saved: 0) + entries(ids[1], 1...2, saved: 100)
            XCTAssertEqual(try order(all), Array(ids.prefix(2)))
            all += try entries(ids[2], 1...2, saved: -900)
            XCTAssertEqual(try order(all), ids)
            XCTAssertEqual(try saved(), ids)
            XCTAssertEqual(try order(entries(ids[2], 1...2, saved: -900)), ids, "an ID with no pages now keeps its place")
        }
    }

    func testEqualDatesFallBackToTheID() throws {
        XCTAssertEqual(try order([entry("b", 1, saved: 5), entry("a", 1, saved: 5)]), ["a", "b"])
    }

    /// A repair rewrites lookup files, an offload removes page files and a restore can redate both. Any of them can make
    /// the dates say the opposite.
    func testTheOrderStaysWhenEveryDateChanges() throws {
        let entries = try entries("b", 1...3, saved: 0) + entries("a", 1...3, saved: 100)
        XCTAssertEqual(try order(entries), ["b", "a"])
        for entry in entries where entry.scope.device == "b" {
            try FileManager.default.removeItem(at: root.appending(path: entry.rawPath))
            try touch(lookup(entry), 500)
        }
        XCTAssertEqual(try order(entries, BluetoothIDOrder()), ["a", "b"], "control: the dates alone would now flip it")
        XCTAssertEqual(try order(entries), ["b", "a"])
    }

    func testAMissingOrDamagedFileIsMadeAgain() throws {
        let entries = try entries("b", 1...2, saved: 0) + entries("a", 1...2, saved: 100)
        for text in [nil, "", "{", #"{"schema":9,"ids":["a","b"]}"#] {
            try? FileManager.default.removeItem(at: file)
            if let text { try write(text) }
            XCTAssertEqual(try order(entries), ["b", "a"])
            XCTAssertEqual(try saved(), ["b", "a"])
        }
    }

    /// While the file can't be read, as on a locked iPhone, the dates decide and the file is left alone. Once it can be
    /// read it decides, and an ID found meanwhile joins its end.
    func testAnUnreadableFileIsLeftAloneAndUsedLater() throws {
        let entries = try entries("b", 1...2, saved: 0) + entries("a", 1...2, saved: 100) + entries("c", 1...2, saved: 200)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true) // A folder can't be read as a file.
        let ids = BluetoothIDOrder(file: file)
        XCTAssertEqual(try order(entries, ids), ["b", "a", "c"])
        try FileManager.default.removeItem(at: file)
        try write(#"{"schema":1,"ids":["a","b"]}"#)
        XCTAssertEqual(try order(entries, ids), ["a", "b", "c"])
        XCTAssertEqual(try saved(), ["a", "b", "c"])
    }

    func testAFailedSaveKeepsTheOrderAndIsTriedAgain() throws {
        let entries = try entries("b", 1...2, saved: 0) + entries("a", 1...2, saved: 100)
        // The folder can't be made while its name is a link to nowhere.
        let folder = file.deletingLastPathComponent()
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: root.appending(path: "missing/folder"))
        let ids = BluetoothIDOrder(file: file)
        XCTAssertEqual(try order(entries, ids), ["b", "a"])
        try FileManager.default.removeItem(at: folder)
        XCTAssertEqual(try order(entries, ids), ["b", "a"])
        XCTAssertEqual(try saved(), ["b", "a"])
    }

    /// Two objects on one file, as when an archive is opened again while a scan of the old one still runs.
    func testTwoObjectsOnOneFileAddToEachOthersList() throws {
        let one = BluetoothIDOrder(file: file), two = BluetoothIDOrder(file: file)
        let a = try entries("a", 1...1, saved: 0), b = try entries("b", 1...1, saved: 1)
        let c = try entries("c", 1...1, saved: 2), d = try entries("d", 1...1, saved: 3)
        XCTAssertEqual(try order(a + b, one), ["a", "b"])
        XCTAssertEqual(try order(a + b + d, two), ["a", "b", "d"])
        XCTAssertEqual(try order(a + b + c, one), ["a", "b", "d", "c"])
        XCTAssertEqual(try order(a + b, two), ["a", "b", "d", "c"])
        XCTAssertEqual(try saved(), ["a", "b", "d", "c"])
    }
}
