import Foundation
import XCTest
@testable import PendantCore

/// Which copy of a page saved under two Bluetooth IDs is shown. Synthetic pages only.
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

    /// Each shown page, after the sort a recordings scan makes. A new order each time, unless one is given.
    private func shown(_ entries: [LedgerEntry], _ order: BluetoothIDOrder? = nil) throws -> [String] {
        try hide(entries, order).shown
    }

    private func hide(_ entries: [LedgerEntry], _ order: BluetoothIDOrder? = nil,
                      in folder: URL? = nil) throws -> (shown: [String], runs: [SamePages]) {
        var entries = entries.sorted {
            ($0.scope.device, $0.scope.session, $0.scope.epoch, $0.index) < ($1.scope.device, $1.scope.session, $1.scope.epoch, $1.index)
        }
        let runs = try SamePages.hideCopies(in: &entries, order: order ?? BluetoothIDOrder(), root: folder ?? root)
        return (entries.map { "\($0.scope.device)\($0.index)" }, runs)
    }

    private func saved() throws -> [String] {
        struct Saved: Decodable { let ids: [String] }
        return try JSONDecoder().decode(Saved.self, from: Data(contentsOf: file)).ids
    }

    private func write(_ text: String) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    private func run(_ first: UInt32, _ last: UInt32, _ shown: String, _ hidden: String) -> SamePages {
        SamePages(session: 3, epoch: "keeper", first: first, last: last, shown: shown, hidden: hidden)
    }

    func testOneBluetoothIDHidesNothingAndWritesNothing() throws {
        let entries = try entries("a", 1...5, saved: 0)
        let order = BluetoothIDOrder(file: file)
        let result = try hide(entries, order)
        XCTAssertEqual(result.shown, ["a1", "a2", "a3", "a4", "a5"])
        XCTAssertTrue(result.runs.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path))
    }

    func testTwoPendantsWithDifferentPagesHideNothing() throws {
        let entries = try [entry("a", 1, saved: 0, bytes: "x"), entry("b", 1, saved: 1, bytes: "y"),
                           entry("a", 2, saved: 0, session: 4), entry("b", 2, saved: 1, session: 5),
                           entry("a", 3, saved: 0, epoch: "e1"), entry("b", 3, saved: 1, epoch: "e2")]
        let result = try hide(entries)
        XCTAssertEqual(result.shown.count, 6)
        XCTAssertTrue(result.runs.isEmpty)
    }

    func testPartialOverlapAtTheStartMiddleAndEnd() throws {
        let old = try entries("a", 4...6, saved: 0)
        for (pages, visible, hidden) in [(UInt32(1)...5, ["b1", "b2", "b3"], run(4, 5, "a", "b")),
                                         (3...7, ["b3", "b7"], run(4, 6, "a", "b")),
                                         (6...8, ["b7", "b8"], run(6, 6, "a", "b"))] {
            let result = try hide(old + entries("b", pages, saved: 1_000))
            XCTAssertEqual(result.shown, ["a4", "a5", "a6"] + visible)
            XCTAssertEqual(result.runs, [hidden])
        }
    }

    func testSameNumberWithDifferentBytesShowsBoth() throws {
        var entries = try entries("a", 1...3, saved: 0) + entries("b", 1...3, saved: 100)
        entries[4] = try entry("b", 2, saved: 102, bytes: "other bytes")
        let result = try hide(entries)
        XCTAssertEqual(result.shown, ["a1", "a2", "a3", "b2"])
        XCTAssertEqual(result.runs, [run(1, 1, "a", "b"), run(3, 3, "a", "b")])
    }

    func testUnverifiedEntriesAreNeverMatched() throws {
        XCTAssertEqual(try shown([entry("a", 1, saved: 0, verified: false), entry("b", 1, saved: 1)]), ["a1", "b1"])
    }

    /// One order for the whole archive: with any copies missing, the first ID that holds a page shows it, and every
    /// other holder is named, so a Private mark reaches all of them.
    func testThreeIDsWithSomeCopiesMissingFollowOneOrder() throws {
        // c is first, then a, then b.
        let c = try entries("c", 1...2, saved: 0), a = try entries("a", 2...4, saved: 100), b = try entries("b", 1...5, saved: 200)
        let order = BluetoothIDOrder(file: file)
        let all = try hide(c + a + b, order)
        XCTAssertEqual(all.shown, ["a3", "a4", "b5", "c1", "c2"])
        XCTAssertEqual(Set(all.runs), [run(2, 2, "c", "a"), run(1, 2, "c", "b"), run(3, 4, "a", "b")])
        XCTAssertEqual(try saved(), ["c", "a", "b"])
        XCTAssertEqual(try shown(a + b, order), ["a2", "a3", "a4", "b1", "b5"], "without c, a still comes before b")
        XCTAssertEqual(try shown(c + b, order), ["b3", "b4", "b5", "c1", "c2"])
        // Two pairs with different bytes under one number.
        let pairs = try [entry("a", 1, saved: 1, bytes: "x"), entry("b", 1, saved: 0, bytes: "x"),
                         entry("c", 1, saved: 3, bytes: "y"), entry("d", 1, saved: 4, bytes: "y")]
        XCTAssertEqual(try shown(pairs), ["b1", "c1"])
    }

    /// The IDs arrive one at a time, in every order. An ID only ever joins the end, whatever its files' dates say.
    func testIDsJoinTheEndInTheOrderTheyAppear() throws {
        for ids in [["a", "b", "c"], ["a", "c", "b"], ["b", "a", "c"], ["b", "c", "a"], ["c", "a", "b"], ["c", "b", "a"]] {
            try? FileManager.default.removeItem(at: file)
            var all = try entries(ids[0], 1...2, saved: 0)
            XCTAssertEqual(try shown(all, BluetoothIDOrder(file: file)).count, 2)
            for (id, date) in zip(ids.dropFirst(), [100.0, -900]) {
                all += try entries(id, 1...2, saved: date)
                XCTAssertEqual(try shown(all, BluetoothIDOrder(file: file)), ["\(ids[0])1", "\(ids[0])2"])
            }
            XCTAssertEqual(try saved(), ids)
        }
    }

    func testEqualDatesFallBackToTheID() throws {
        XCTAssertEqual(try shown([entry("b", 1, saved: 5), entry("a", 1, saved: 5)]), ["a1"])
    }

    /// A repair rewrites lookup files, an offload removes page files and a restore can redate both. Any of them can make
    /// the dates say the opposite.
    func testTheOrderStaysWhenEveryDateChanges() throws {
        let entries = try entries("b", 1...3, saved: 0) + entries("a", 1...3, saved: 100)
        XCTAssertEqual(try shown(entries, BluetoothIDOrder(file: file)), ["b1", "b2", "b3"])
        for entry in entries where entry.scope.device == "b" {
            try FileManager.default.removeItem(at: root.appending(path: entry.rawPath))
            try touch(lookup(entry), 500)
        }
        XCTAssertEqual(try shown(entries), ["a1", "a2", "a3"], "control: the dates alone would now flip it")
        XCTAssertEqual(try shown(entries, BluetoothIDOrder(file: file)), ["b1", "b2", "b3"])
    }

    func testAMissingOrDamagedFileIsMadeAgain() throws {
        let entries = try entries("b", 1...2, saved: 0) + entries("a", 1...2, saved: 100)
        for text in [nil, "", "{", #"{"schema":9,"ids":["a","b"]}"#] {
            try? FileManager.default.removeItem(at: file)
            if let text { try write(text) }
            let order = BluetoothIDOrder(file: file)
            XCTAssertEqual(order.current(["a", "b"]).ids, ["a", "b"], "provisional")
            XCTAssertFalse(order.current(["a", "b"]).settled)
            XCTAssertEqual(try shown(entries, order), ["b1", "b2"])
            XCTAssertEqual(try saved(), ["b", "a"])
            XCTAssertEqual(order.current(["a", "b"]).ids, ["b", "a"])
            XCTAssertTrue(order.current(["a", "b"]).settled)
            XCTAssertFalse(order.current(["a", "b", "c"]).settled, "c isn't listed yet")
        }
    }

    /// While the file can't be read, as on a locked iPhone, the dates decide and the file is left alone. Once it can be
    /// read it decides, and an ID found meanwhile joins its end.
    func testAnUnreadableFileIsLeftAloneAndUsedLater() throws {
        let entries = try entries("b", 1...2, saved: 0) + entries("a", 1...2, saved: 100) + entries("c", 1...2, saved: 200)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true) // A folder can't be read as a file.
        let order = BluetoothIDOrder(file: file)
        XCTAssertEqual(try shown(entries, order), ["b1", "b2"])
        XCTAssertFalse(order.current(["a", "b", "c"]).settled)
        try FileManager.default.removeItem(at: file)
        try write(#"{"schema":1,"ids":["a","b"]}"#)
        XCTAssertEqual(try shown(entries, order), ["a1", "a2"])
        XCTAssertEqual(try saved(), ["a", "b", "c"])
        XCTAssertTrue(order.current(["a", "b", "c"]).settled)
    }

    func testAFailedSaveStillFiltersAndIsTriedAgain() throws {
        let entries = try entries("b", 1...2, saved: 0) + entries("a", 1...2, saved: 100)
        // The folder can't be made while its name is a link to nowhere.
        let folder = file.deletingLastPathComponent()
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: root.appending(path: "missing/folder"))
        let order = BluetoothIDOrder(file: file)
        XCTAssertEqual(try shown(entries, order), ["b1", "b2"])
        XCTAssertFalse(order.current(["a", "b"]).settled)
        try FileManager.default.removeItem(at: folder)
        XCTAssertEqual(try shown(entries, order), ["b1", "b2"])
        XCTAssertTrue(order.current(["a", "b"]).settled)
        XCTAssertEqual(try saved(), ["b", "a"])
    }

    func testAHiddenPageIsNotMissing() throws {
        let scope = try PageScope(device: "b", session: 3, epoch: "keeper")
        func missing(_ gap: ClosedRange<UInt32>, _ runs: [SamePages]) -> [ClosedRange<UInt32>] {
            SamePages.missing(gap, in: scope, hidden: runs)
        }
        XCTAssertEqual(missing(5...9, []), [5...9])
        XCTAssertEqual(missing(5...9, [run(5, 9, "a", "b")]), [])
        XCTAssertEqual(missing(5...9, [run(1, 20, "a", "b")]), [])
        XCTAssertEqual(missing(5...9, [run(1, 5, "c", "b"), run(8, 12, "a", "b")]), [6...7])
        XCTAssertEqual(missing(5...9, [run(7, 7, "a", "b")]), [5...6, 8...9])
        XCTAssertEqual(missing(5...9, [run(5, 9, "b", "a")]), [5...9], "the shown copy's own ID")
        XCTAssertEqual(missing(5...UInt32.max, [run(7, .max, "a", "b")]), [5...6])
        // Other scopes' runs on either side, as in a whole archive's list.
        let others = [SamePages(session: 2, epoch: "keeper", first: 5, last: 9, shown: "a", hidden: "b"), run(5, 9, "b", "a"),
                      run(1, 2, "a", "b"), run(6, 6, "a", "b"), run(8, 8, "a", "b"), run(5, 9, "a", "c"),
                      SamePages(session: 4, epoch: "keeper", first: 5, last: 9, shown: "a", hidden: "b")]
        XCTAssertEqual(missing(5...9, others), [5...5, 7...7, 9...9])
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
            let result = try hide(entries, BluetoothIDOrder(file: file), in: archiveRoot)
            return (Set(entries.map { "\($0.scope.device)\($0.index)" }).subtracting(result.shown), result.runs)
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
