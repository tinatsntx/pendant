import Foundation
import XCTest
@_spi(KeeperStorageFreeing) @testable import PendantCore
#if os(Linux)
import Glibc
#endif

/// Releases any reader blocked on the FIFO at `path` after `seconds`, by opening it for writing and writing 4 KiB, more
/// than any record, so a read waiting for a record's length returns too.
/// Only a FIFO is touched, so a regular file published under the same name meanwhile is left as it is.
private func releaseFIFOReaders(at path: String, after seconds: Double) {
    DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
        let fd = open(path, O_WRONLY | O_NONBLOCK)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFIFO else { return }
        let bytes = [UInt8](repeating: 0x7b, count: 4096)
        _ = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    }
}

private func assertNilValue<T>(_ value: T?, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertNil(value, file: file, line: line)
}

private func requiredPlan(_ value: StorageFreeingCoordinator.Plan?, file: StaticString = #filePath,
                          line: UInt = #line) throws -> StorageFreeingCoordinator.Plan {
    try XCTUnwrap(value, file: file, line: line)
}

private final class PhoneRig {
    let directory: URL
    let archive: Archive
    let backup: URL?
    let scope: PageScope
    let connection = UUID()
    let newest: UInt32
    let policy: PhoneStoragePolicy
    let pageTime: UInt64
    var elapsed: TimeInterval = 0
    var wallJump: TimeInterval = 0
    var request: UInt32 = 100
    var writes = 0
    var notices: [String] = []
    var backupAllowed = true
    var decodeAllowed = true
    var coordinator: StorageFreeingCoordinator!
    var root: URL { archive.root }
    let ownsDirectory: Bool

    @MainActor init(directory explicit: URL? = nil, newest: UInt32 = 13, margin: UInt32 = 2, secondCopy: Bool = false,
         omit: UInt32? = nil, load: Bool = false, pageTime: UInt64 = 1_750_000_000_000) throws {
        self.pageTime = pageTime
        directory = explicit ?? FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        ownsDirectory = explicit == nil
        scope = try PageScope(device: "synthetic", session: 7, epoch: "keeper")
        self.newest = newest
        policy = PhoneStoragePolicy(margin: margin)
        backup = secondCopy ? directory.appending(path: "backup") : nil
        if let backup { try LocalFiles.directory(backup) }
        archive = try Archive(root: directory.appending(path: "archive"), backupRoot: backup)
        coordinator = try StorageFreeingCoordinator(archive: archive, policy: policy, verifyAudio: { [unowned self] _ in decodeAllowed },
            prepareBackup: { [unowned self] in if !backupAllowed { throw CoreError.storageFailure } },
            notify: { [unowned self] in notices.append($0) },
            date: { [unowned self] in Date(timeIntervalSince1970: 1_700_000_000 + elapsed + wallJump) },
            uptime: { [unowned self] in 1_000 + elapsed })
        if !load {
            for index in 10...newest where index != omit {
                try archive.capture(storageBuffer: synthetic(index, timestamp: pageTime), scope: scope, index: index, day: "2026-12-02")
            }
        }
    }

    deinit {
        archive.close()
        if ownsDirectory { try? FileManager.default.removeItem(at: directory) }
    }

    func status(oldest: UInt32 = 10, newest upper: UInt32? = nil, scope other: PageScope? = nil,
                connection id: UUID? = nil, freeDelta: UInt64 = 0) throws -> StorageFreeingStatus {
        request += 1
        let high = upper ?? newest
        let free = 1_024 - UInt64(high - oldest + 1) + freeDelta
        let storage = Wire.integer(1, UInt64(oldest)) + Wire.integer(2, UInt64(high)) + Wire.integer(3, 7)
            + Wire.integer(4, free) + Wire.integer(5, 1_024)
        let reply = Wire.bytes(5, Wire.bytes(5, storage) + Wire.integer(6, 0)) + Wire.bytes(6, Wire.integer(1, UInt64(request)))
        return try StorageFreeingStatus(payload: reply, scope: other ?? scope, connection: id ?? connection, requestID: request)
    }

    func batch(oldest: UInt32 = 10, pages: [UInt32]? = nil) throws -> StorageFreeingBatch {
        var batch = StorageFreeingBatch(scope: scope, connection: connection)
        for index in pages ?? Array(oldest...newest) { batch.receive(Wire.bytes(2, synthetic(index, timestamp: pageTime))) }
        try batch.finish(status(oldest: oldest))
        return batch
    }

    @MainActor func plan() async throws -> StorageFreeingCoordinator.Plan {
        elapsed = 0
        assertNilValue(try await coordinator.planAfterSync(batch(), supervisedTrial: true))
        elapsed = 86_400
        return try requiredPlan(try await coordinator.planAfterSync(batch(), supervisedTrial: true))
    }

    @MainActor func submit(_ token: AckBoundary.Token, _ status: StorageFreeingStatus) throws {
        try CommandPolicy.ack(token, scope: scope, connection: connection, index: 1) { bytes in
            let command = Wire.bytes(7, Wire.integer(1, UInt64(token.upTo))) + Wire.bytes(30, Wire.integer(1, 1) + Wire.integer(2, 0))
            let expected = Wire.integer(1, 1) + Wire.integer(2, 0) + Wire.integer(3, 1) + Wire.bytes(4, command)
            XCTAssertEqual(bytes, expected)
            if token.upTo == 11 { XCTAssertEqual(bytes, hex("080110001801220b3a02080bf2010408011000")) }
            try localFloor(token.upTo + 1)
            writes += 1
        }
    }

    func localFloor(_ floor: UInt32) throws {
        try LocalFiles().writeOnce(Data(String(floor).utf8), to: directory.appending(path: "flash-oldest-\(floor)"))
    }

    @MainActor func finish(_ plan: StorageFreeingCoordinator.Plan,
                observe: StorageFreeingCoordinator.ObserveBatch? = nil) async throws {
        try await coordinator.perform(plan, readStatus: { [self] in try status(oldest: writes == 0 ? 10 : plan.upTo + 1) },
            write: { [self] in try submit($0, $1) }, observeBatch: observe ?? { [self] after in try batch(oldest: after.state.oldest) })
    }
}

/// The phone's two clocks, moved by hand.
private final class AgingClock: @unchecked Sendable {
    var wall = Date(timeIntervalSince1970: 1_800_000_000)
    var uptime: TimeInterval = 500_000
    var phone: PhoneClock { PhoneClock(date: { self.wall }, uptime: { self.uptime }) }
    func pass(hours: Double) { wall += hours * 3_600; uptime += hours * 3_600 }
}

/// An archived backlog of sealed pages starting at 1, with no real recorder behind it.
private final class BacklogRig {
    let directory: URL
    let archive: Archive
    let clock: AgingClock
    let scope: PageScope
    let connection = UUID()
    let newest: UInt32
    private let ownsDirectory: Bool

    init(newest: UInt32 = 110, directory explicit: URL? = nil, clock: AgingClock = AgingClock(), secondCopy: Bool = false) throws {
        directory = explicit ?? FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        ownsDirectory = explicit == nil
        self.newest = newest
        self.clock = clock
        scope = try PageScope(device: "synthetic", session: 7, epoch: "keeper")
        let backup = secondCopy ? directory.appending(path: "backup") : nil
        if let backup { try LocalFiles.directory(backup) }
        archive = try Archive(root: directory.appending(path: "archive"), backupRoot: backup)
        archive.phoneClock = clock.phone
    }

    deinit {
        archive.close()
        if ownsDirectory { try? FileManager.default.removeItem(at: directory) }
    }

    func capture(_ pages: ClosedRange<UInt32>) throws {
        for index in pages { try archive.capture(storageBuffer: synthetic(index), scope: scope, index: index, day: "2026-12-02") }
    }

    func plan() throws -> Archive.BacklogFreeingPlan {
        try archive.prepareBacklogFreeing(device: scope.device, epoch: scope.epoch, sessionLimit: 7, range: 1...(newest - 64))
    }

    /// As the app does it: find the ready run, then start every wait behind it, a few per call.
    @discardableResult func check() throws -> Archive.BacklogAgeCheck {
        let plan = try plan()
        let last = try XCTUnwrap(plan.eligibleUpTo)
        let check = try archive.checkBacklogAges(plan: plan, in: 1...last)
        guard case .tooYoung(let first, _) = check.hold else { return check }
        var next = first
        while next <= last {
            let progress = try archive.startBacklogWaits(plan: plan, in: next...last)
            if progress.problem != nil, progress.checkedThrough == first {
                return .init(readyThrough: check.readyThrough, hold: progress.problem)
            }
            if progress.problem != nil { break }
            next = progress.checkedThrough + 1
        }
        return check
    }

    func status(oldest: UInt32 = 1) throws -> StorageFreeingStatus {
        let storage = Wire.integer(1, UInt64(oldest)) + Wire.integer(2, UInt64(newest)) + Wire.integer(3, 7)
            + Wire.integer(4, 1_024 - UInt64(newest - oldest + 1)) + Wire.integer(5, 1_024)
        let reply = Wire.bytes(5, Wire.bytes(5, storage) + Wire.integer(6, 0)) + Wire.bytes(6, Wire.integer(1, 42))
        return try StorageFreeingStatus(backlogPayload: reply, scope: scope, connection: connection, requestID: 42)
    }

    func age(_ index: UInt32) throws -> PhoneAge { try JSONDecoder().decode(PhoneAge.self, from: Data(contentsOf: stamp(index))) }

    /// Submits to a closure only. Returns what the encoded request would free through.
    @discardableResult func submit(through: UInt32) throws -> UInt32 {
        var freed: UInt32?
        try archive.authorizeBacklogAck(status: status(), plan: plan(), through: through) { token in
            try CommandPolicy.ack(token, scope: scope, connection: connection, index: 1) { _ in freed = token.upTo }
        }
        return try XCTUnwrap(freed)
    }

    func raw(_ index: UInt32) throws -> URL {
        archive.root.appending(path: try XCTUnwrap(archive.committedEntry(scope: scope, index: index)).rawPath)
    }

    func stamp(_ index: UInt32) -> URL {
        archive.root.appending(path: "storage-freeing/ages/\(scope.directoryName)/\(index).json")
    }

    func assertRefused(through: UInt32, _ expected: StorageFreeingError? = .noLongerEligible, message: String = "",
                       file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try submit(through: through), message, file: file, line: line) { error in
            if let expected { XCTAssertEqual(error as? StorageFreeingError, expected, message, file: file, line: line) }
        }
    }
}

@MainActor
final class PhoneStorageTests: XCTestCase, @unchecked Sendable {
    func testBacklogCopyMustBeADayOldBeforeAnyWrite() async throws {
        let r = try BacklogRig()
        try r.capture(1...r.newest)
        r.assertRefused(through: 32, message: "a copy without a recorded age is never eligible")
        XCTAssertFalse(FileManager.default.fileExists(atPath: r.stamp(1).path), "authorizing must not start a wait")
        XCTAssertEqual(try r.check(), .init(readyThrough: nil, hold: .tooYoung(1, wait: 86_400)))

        r.clock.pass(hours: 23)
        XCTAssertEqual(try r.check(), .init(readyThrough: nil, hold: .tooYoung(1, wait: 3_600)))
        r.assertRefused(through: 1)
        r.assertRefused(through: 32)

        r.clock.pass(hours: 2)
        XCTAssertEqual(try r.check(), .init(readyThrough: 46, hold: nil))
        XCTAssertEqual(try r.submit(through: 46), 46)
        r.assertRefused(through: 47, .changedWindow, message: "the newest 64 pages stay")
    }

    func testClockChangesAndRebootsNeverShortenTheBacklogWait() async throws {
        let cases: [(wall: TimeInterval, rebooted: Bool)] = [(172_800, false), (-172_800, false), (172_800, true),
                                                             (0, true), (-172_800, true)]
        let r = try BacklogRig()
        try r.capture(1...r.newest)
        let ages = r.archive.root.appending(path: "storage-freeing/ages")
        for (wall, rebooted) in cases {
            try? FileManager.default.removeItem(at: ages)
            r.clock.uptime = 500_000
            try r.check()
            r.clock.pass(hours: 1)
            r.clock.wall += wall
            if rebooted { r.clock.uptime = 60 }
            let name = "wall \(wall), rebooted \(rebooted)"
            r.assertRefused(through: 32, message: name)
            XCTAssertNil(try r.check().readyThrough, name)
            r.clock.pass(hours: 22)
            r.assertRefused(through: 32, message: "\(name), 23 hours on")
            // Whatever the clocks did, the wait ends once both have shown a full day.
            r.clock.pass(hours: 50)
            XCTAssertEqual(try r.check().readyThrough, 46, name)
            XCTAssertEqual(try r.submit(through: 32), 32, name)
        }
        // An unreadable uptime proves nothing.
        try FileManager.default.removeItem(at: ages)
        try r.check()
        r.clock.pass(hours: 30)
        r.clock.uptime = 0
        r.assertRefused(through: 32)
    }

    func testDamagedBacklogCopyBlocksItsPageAndEverythingAfter() async throws {
        enum Damage: CaseIterable { case hash, truncated, missing, directory, symlink, unnoticed }
        let manager = FileManager.default
        let r = try BacklogRig()
        try r.capture(1...r.newest)
        try r.check()
        r.clock.pass(hours: 25)
        for damage in Damage.allCases {
            XCTAssertEqual(try r.submit(through: 32), 32)
            let file = try r.raw(20)
            let original = try Data(contentsOf: file)
            var flipped = original
            flipped[flipped.count - 1] ^= 1
            switch damage {
            case .hash: try flipped.write(to: file)
            case .truncated: try original.dropLast().write(to: file)
            case .missing: try manager.removeItem(at: file)
            case .directory:
                try manager.removeItem(at: file)
                try manager.createDirectory(at: file, withIntermediateDirectories: false)
            case .symlink:
                let moved = r.directory.appending(path: "moved.page")
                try manager.moveItem(at: file, to: moved)
                try manager.createSymbolicLink(at: file, withDestinationURL: moved)
            case .unnoticed:
                // Damage no file date reveals: give the changed file a mature age record of its own.
                try flipped.write(to: file)
                let old = try JSONDecoder().decode(PhoneAge.self, from: Data(contentsOf: r.stamp(20)))
                let forged = try PhoneAge(primary: .init(file), backup: nil, hash: old.hash, verified: old.verified, uptime: old.uptime)
                try JSONEncoder().encode(forged).write(to: r.stamp(20))
            }
            if damage != .unnoticed {
                XCTAssertEqual(try r.check(), .init(readyThrough: 19, hold: .damaged(20)), "\(damage)")
            }
            for through in [UInt32(20), 21, 46] { r.assertRefused(through: through, nil, message: "\(damage) through \(through)") }
            XCTAssertEqual(try r.submit(through: 19), 19, "\(damage)")

            // A good copy put back starts its own day.
            try? manager.removeItem(at: file)
            try original.write(to: file)
            XCTAssertEqual(try r.check(), .init(readyThrough: 19, hold: .tooYoung(20, wait: 86_400)), "\(damage)")
            r.assertRefused(through: 20)
            r.clock.pass(hours: 24)
            XCTAssertEqual(try r.submit(through: 46), 46, "\(damage)")
        }
    }

    func testOffloadedPageWithoutLocalCopyBlocksBacklogFreeing() async throws {
        let r = try BacklogRig()
        try r.capture(1...r.newest)
        try r.check()
        r.clock.pass(hours: 25)
        let entry = try XCTUnwrap(r.archive.committedEntry(scope: r.scope, index: 20))
        let bytes = try Data(contentsOf: r.raw(20))
        let receipt = OffloadedPage(entry: entry, byteCount: bytes.count, classification: .audio, strictClassification: .audio,
                                    decodeVerified: true, timestampMilliseconds: nil, packetCount: 1, packetTOCs: [])
        try LocalFiles().writeOnce(JSONEncoder().encode(receipt),
                                   to: r.archive.root.appending(path: "offload-index/" + entry.rawPath + ".json"))
        try FileManager.default.removeItem(at: r.raw(20))
        XCTAssertEqual(try r.check(), .init(readyThrough: 19, hold: .offloaded(20)))
        XCTAssertThrowsError(try r.submit(through: 20)) { XCTAssertEqual($0 as? ArchiveOffloadError, .phoneCopyRequired(20)) }
        XCTAssertEqual(try r.submit(through: 19), 19)
    }

    func testYoungPageInAnOldBacklogStopsTheWriteBeforeIt() async throws {
        let r = try BacklogRig(newest: 200)
        try r.capture(1...r.newest)
        try r.check()
        r.clock.pass(hours: 25)
        // Page 41's copy is replaced by an identical one, so its day starts now. Its neighbours stay old.
        let file = try r.raw(41)
        let bytes = try Data(contentsOf: file)
        try FileManager.default.removeItem(at: file)
        try bytes.write(to: file)
        XCTAssertEqual(try r.check(), .init(readyThrough: 40, hold: .tooYoung(41, wait: 86_400)))
        for through in [UInt32(41), 42, 136] { r.assertRefused(through: through) }
        XCTAssertEqual(try r.submit(through: 40), 40)

        // With fewer stored pages the 64-page margin ends the run first.
        let small = try BacklogRig(newest: 100)
        try small.capture(1...100)
        try small.check()
        small.clock.pass(hours: 25)
        XCTAssertEqual(try small.check().readyThrough, 36)
        small.assertRefused(through: 40, .changedWindow)
    }

    func testPagesArchivedLaterWaitTheirOwnDay() async throws {
        let r = try BacklogRig(newest: 200)
        try r.capture(1...40)
        try r.check()
        r.clock.pass(hours: 20)
        try r.capture(41...r.newest)
        // The first young page is reported, but every page behind it starts its wait now too.
        XCTAssertEqual(try r.check(), .init(readyThrough: nil, hold: .tooYoung(1, wait: 4 * 3_600)))
        XCTAssertTrue(FileManager.default.fileExists(atPath: r.stamp(136).path))
        r.clock.pass(hours: 5)
        XCTAssertEqual(try r.check(), .init(readyThrough: 40, hold: .tooYoung(41, wait: 19 * 3_600)))
        XCTAssertEqual(try r.submit(through: 40), 40)
        r.assertRefused(through: 41)
        r.clock.pass(hours: 19)
        XCTAssertEqual(try r.submit(through: 136), 136)
    }

    func testBacklogAgeSurvivesRelaunchButNotRestoreOrADamagedRecord() async throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appending(path: UUID().uuidString)
        let restored = manager.temporaryDirectory.appending(path: UUID().uuidString)
        defer { for folder in [directory, restored] { try? manager.removeItem(at: folder) } }
        let clock = AgingClock()
        do {
            let r = try BacklogRig(directory: directory, clock: clock)
            try r.capture(1...r.newest)
            try r.check()
        }
        clock.pass(hours: 25)
        do {
            let r = try BacklogRig(directory: directory, clock: clock)
            XCTAssertEqual(try r.submit(through: 32), 32, "a relaunch keeps the age")
        }
        // Even a restore that brings the age records along makes new files, which start a new day.
        try manager.copyItem(at: directory, to: restored)
        do {
            let r = try BacklogRig(directory: restored, clock: clock)
            XCTAssertTrue(manager.fileExists(atPath: r.stamp(1).path))
            r.assertRefused(through: 1)
            XCTAssertEqual(try r.check(), .init(readyThrough: nil, hold: .tooYoung(1, wait: 86_400)))
            clock.pass(hours: 23)
            r.assertRefused(through: 1)
            clock.pass(hours: 1)
            // Every outdated record was replaced by that one check, not only the first.
            XCTAssertEqual(try r.submit(through: 46), 46)
        }
        let r = try BacklogRig(directory: directory, clock: clock)
        for bytes in [Data(), Data("{".utf8), Data("{}".utf8)] {
            try bytes.write(to: r.stamp(5))
            r.assertRefused(through: 5)
            XCTAssertEqual(try r.submit(through: 4), 4)
            XCTAssertEqual(try r.check(), .init(readyThrough: 4, hold: .tooYoung(5, wait: 86_400)))
            clock.pass(hours: 24)
            XCTAssertEqual(try r.submit(through: 5), 5)
        }
    }

    func testBacklogWaitThatCouldNeverEndStartsAgain() async throws {
        enum Fault: CaseIterable { case noUptime, negativeUptime, futureDate, unreadable, tooLong }
        let manager = FileManager.default
        let r = try BacklogRig()
        try r.capture(1...r.newest)
        try r.check()
        r.clock.pass(hours: 25)
        for fault in Fault.allCases {
            XCTAssertEqual(try r.submit(through: 46), 46, "\(fault)")
            let healthy = try Data(contentsOf: r.stamp(21))
            let old = try r.age(20)
            func rewrite(verified: Date, uptime: TimeInterval) throws {
                let changed = PhoneAge(primary: old.primary, backup: nil, hash: old.hash, verified: verified, uptime: uptime)
                try JSONEncoder().encode(changed).write(to: r.stamp(20))
            }
            switch fault {
            case .noUptime: try rewrite(verified: old.verified, uptime: 0)
            case .negativeUptime: try rewrite(verified: old.verified, uptime: -1)
            case .futureDate: try rewrite(verified: r.clock.wall + 365 * 86_400, uptime: old.uptime)
            case .unreadable: try Data("{".utf8).write(to: r.stamp(20))
            // Valid as far as Keeper reads, but longer than any record.
            case .tooLong: try (Data(contentsOf: r.stamp(20)) + Data(repeating: 0x20, count: 4_096)).write(to: r.stamp(20))
            }
            // Authorizing refuses the record and leaves it exactly as it is.
            let before = try? Data(contentsOf: r.stamp(20))
            r.assertRefused(through: 20, message: "\(fault)")
            XCTAssertEqual(try? Data(contentsOf: r.stamp(20)), before, "\(fault)")

            XCTAssertEqual(try r.check(), .init(readyThrough: 19, hold: .tooYoung(20, wait: 86_400)), "\(fault)")
            XCTAssertEqual(try r.age(20).verified, r.clock.wall, "\(fault)")
            XCTAssertEqual(try r.age(20).uptime, r.clock.uptime, "\(fault)")
            XCTAssertEqual(try Data(contentsOf: r.stamp(21)), healthy, "a healthy record is left alone: \(fault)")
            r.clock.pass(hours: 23)
            r.assertRefused(through: 20, message: "\(fault)")
            r.clock.pass(hours: 1)
        }
        XCTAssertEqual(try r.submit(through: 46), 46)

        // A damaged copy gets no new record, whatever happened to the old one.
        let file = try r.raw(20)
        try FileManager.default.removeItem(at: r.stamp(20))
        try Data(contentsOf: file).dropLast().write(to: file)
        XCTAssertEqual(try r.check().hold, .damaged(20))
        XCTAssertFalse(manager.fileExists(atPath: r.stamp(20).path))
    }

    func testNoWaitStartsWithoutAWorkingUptime() async throws {
        let r = try BacklogRig()
        try r.capture(1...r.newest)
        try r.check()
        r.clock.pass(hours: 25)
        // With no working uptime a record would be worthless, so none is written.
        try FileManager.default.removeItem(at: r.stamp(20))
        r.clock.uptime = 0
        _ = try r.check()
        XCTAssertFalse(FileManager.default.fileExists(atPath: r.stamp(20).path))
    }

    func testUnreadableBacklogRecordOnALockedPhoneIsKept() async throws {
        #if os(Linux)
        try XCTSkipIf(geteuid() == 0, "File permissions do not bind the root user")
        #endif
        let r = try BacklogRig()
        try r.capture(1...r.newest)
        try r.check()
        r.clock.pass(hours: 25)
        let saved = try Data(contentsOf: r.stamp(20))
        XCTAssertEqual(chmod(r.stamp(20).path, 0), 0)
        let plan = try r.plan()
        XCTAssertThrowsError(try r.archive.checkBacklogAges(plan: plan, in: 1...46))
        XCTAssertThrowsError(try r.archive.startBacklogWaits(plan: plan, in: 1...46))
        r.assertRefused(through: 46, nil)
        XCTAssertEqual(chmod(r.stamp(20).path, 0o600), 0)
        XCTAssertEqual(try Data(contentsOf: r.stamp(20)), saved)
        XCTAssertEqual(try r.submit(through: 46), 46)
    }

    /// Each path with its type, and a file's bytes or a link's target. Never follows a link or opens a pipe.
    private func contents(of folder: URL) throws -> [String: String] {
        var result: [String: String] = [:]
        for name in try FileManager.default.subpathsOfDirectory(atPath: folder.path) {
            let path = folder.appending(path: name).path
            let type = try FileManager.default.attributesOfItem(atPath: path)[.type] as? FileAttributeType
            result[name] = switch type {
            case .typeRegular?: try "file " + Data(contentsOf: URL(filePath: path)).base64EncodedString()
            case .typeSymbolicLink?: try "link " + FileManager.default.destinationOfSymbolicLink(atPath: path)
            default: type?.rawValue ?? "other"
            }
        }
        return result
    }

    func testAnythingButAFileAtARecordsPathHoldsThePageAndStays() async throws {
        enum Kind: CaseIterable { case pipe, link, emptyDirectory, directory }
        let manager = FileManager.default
        for kind in Kind.allCases {
            let directory = manager.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
            defer { try? manager.removeItem(at: directory) }
            func block(_ stamp: URL) throws {
                let moved = directory.appending(path: "moved-\(stamp.lastPathComponent)")
                try manager.moveItem(at: stamp, to: moved)
                switch kind {
                case .pipe:
                    XCTAssertEqual(mkfifo(stamp.path, 0o600), 0)
                    releaseFIFOReaders(at: stamp.path, after: 30)
                case .link: try manager.createSymbolicLink(at: stamp, withDestinationURL: moved)
                case .emptyDirectory: try manager.createDirectory(at: stamp, withIntermediateDirectories: false)
                case .directory: try LocalFiles().writeOnce(Data([1]), to: stamp.appending(path: "kept"))
                }
            }
            let started = Date()
            let clock = AgingClock()
            do {
                let r = try BacklogRig(directory: directory, clock: clock)
                try r.capture(1...r.newest)
                try r.check()
                clock.pass(hours: 25)
                try block(r.stamp(20))
                let ages = r.archive.root.appending(path: "storage-freeing/ages")
                let before = try contents(of: ages)
                r.assertRefused(through: 20, message: "\(kind)")
                XCTAssertEqual(try r.check(), .init(readyThrough: 19, hold: .unrecorded(20)), "\(kind)")
                XCTAssertEqual(try r.submit(through: 19), 19, "\(kind)")
                XCTAssertEqual(try contents(of: ages), before, "\(kind)")
            }
            do {
                let r = try BacklogRig(directory: directory, clock: clock)
                XCTAssertEqual(r.archive.state, .ready, "\(kind)")
                XCTAssertEqual(try r.check(), .init(readyThrough: 19, hold: .unrecorded(20)), "\(kind)")
                // Pruning passes it by.
                let ages = r.archive.root.appending(path: "storage-freeing/ages")
                let before = try contents(of: ages).filter { $0.key.contains("/20.json") }
                XCTAssertEqual(try r.archive.pruneBacklogAges(plan: r.plan(), from: 1, confirmedBy: r.status(oldest: 30)), 30, "\(kind)")
                XCTAssertEqual(try contents(of: ages).filter { $0.key.contains("/20.json") }, before, "\(kind)")
                XCTAssertFalse(manager.fileExists(atPath: r.stamp(21).path), "\(kind)")
            }

            // The supervised path refuses the page.
            let phone = try PhoneRig(directory: directory.appending(path: "phone"))
            _ = try await phone.plan()
            let ages = phone.root.appending(path: "storage-freeing/ages")
            try block(ages.appending(path: "\(phone.scope.directoryName)/11.json"))
            let before = try contents(of: ages)
            do {
                _ = try await phone.coordinator.planAfterSync(phone.batch(), supervisedTrial: true)
                XCTFail("page without a usable record accepted: \(kind)")
            } catch { XCTAssertEqual(error as? StorageFreeingError, .unsafePage(11), "\(kind)") }
            XCTAssertEqual(try contents(of: ages), before, "\(kind)")
            XCTAssertEqual(phone.archive.state, .ready, "\(kind)")
            XCTAssertLessThan(Date().timeIntervalSince(started), 25, "never waited on it: \(kind)")
        }
    }

    func testLinkedRecordsFolderChangesNothingOutsideTheArchive() async throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        defer { try? manager.removeItem(at: directory) }
        /// Moves the records outside and links to them. There, one is missing and one is itself a link.
        func moveOutside(_ root: URL, _ scope: PageScope, first: UInt32) throws -> URL {
            let ages = root.appending(path: "storage-freeing/ages")
            let outside = directory.appending(path: "outside-\(first)")
            try manager.moveItem(at: ages, to: outside)
            try manager.createSymbolicLink(at: ages, withDestinationURL: outside)
            let records = outside.appending(path: scope.directoryName)
            try manager.removeItem(at: records.appending(path: "\(first).json"))
            try manager.removeItem(at: records.appending(path: "\(first + 1).json"))
            try manager.createSymbolicLink(at: records.appending(path: "\(first + 1).json"),
                                           withDestinationURL: records.appending(path: "\(first + 2).json"))
            return outside
        }
        let r = try BacklogRig(directory: directory.appending(path: "backlog"))
        try r.capture(1...r.newest)
        try r.check()
        r.clock.pass(hours: 25)
        var outside = try moveOutside(r.archive.root, r.scope, first: 1)
        var before = try contents(of: outside)
        for index in UInt32(1)...3 {
            XCTAssertEqual(try r.archive.startBacklogWaits(plan: r.plan(), in: index...index).problem, .unrecorded(index))
        }
        XCTAssertEqual(try r.check(), .init(readyThrough: nil, hold: .unrecorded(1)))
        r.assertRefused(through: 1)
        XCTAssertThrowsError(try r.archive.pruneBacklogAges(plan: r.plan(), from: 1, confirmedBy: r.status(oldest: 30)))
        XCTAssertEqual(try contents(of: outside), before)

        let phone = try PhoneRig(directory: directory.appending(path: "phone"))
        _ = try await phone.plan()
        outside = try moveOutside(phone.root, phone.scope, first: 10)
        before = try contents(of: outside)
        do {
            _ = try await phone.coordinator.planAfterSync(phone.batch(), supervisedTrial: true)
            XCTFail("records outside the archive accepted")
        } catch { XCTAssertEqual(error as? CoreError, .unsafePath) }
        XCTAssertEqual(try contents(of: outside), before)
    }

    func testRecordFromBacklogFreeingNeverReplacesTheAudioCheck() async throws {
        func rig() throws -> (PhoneRig, AgingClock, (UInt32) throws -> PhoneAge) {
            let r = try PhoneRig()
            let clock = AgingClock()
            clock.wall = Date(timeIntervalSince1970: 1_700_000_000)
            clock.uptime = 1_000
            r.archive.phoneClock = clock.phone
            return (r, clock, { index in
                let stamp = r.root.appending(path: "storage-freeing/ages/\(r.scope.directoryName)/\(index).json")
                return try JSONDecoder().decode(PhoneAge.self, from: Data(contentsOf: stamp))
            })
        }
        func backlog(_ r: PhoneRig) throws -> Archive.BacklogFreeingPlan {
            try r.archive.prepareBacklogFreeing(device: r.scope.device, epoch: r.scope.epoch, sessionLimit: 7, range: 10...13)
        }
        // The backlog path starts the day without decoding, and says so.
        let (bad, _, badAge) = try rig()
        XCTAssertEqual(try bad.archive.startBacklogWaits(plan: backlog(bad), in: 10...13), .init(checkedThrough: 13, problem: nil))
        XCTAssertEqual(try badAge(10).decoded, false)
        bad.elapsed = 86_400
        bad.decodeAllowed = false
        do {
            _ = try await bad.coordinator.planAfterSync(bad.batch(), supervisedTrial: true)
            XCTFail("audio that does not decode was accepted")
        } catch { XCTAssertEqual(error as? StorageFreeingError, .unsafePage(10)) }
        XCTAssertEqual(try badAge(10).decoded, false)

        // Audio that decodes passes and keeps the day already served.
        let (good, clock, age) = try rig()
        _ = try good.archive.startBacklogWaits(plan: backlog(good), in: 10...13)
        let before = try age(10)
        good.elapsed = 86_400
        let plan = try requiredPlan(try await good.coordinator.planAfterSync(good.batch(), supervisedTrial: true))
        XCTAssertEqual(try age(10).decoded, true)
        XCTAssertEqual(try age(10).verified, before.verified)
        XCTAssertEqual(try age(10).uptime, before.uptime)
        try await good.finish(plan)
        XCTAssertEqual(good.writes, 1)

        // A backlog restart (here the clock went back) keeps what the decode proved.
        clock.wall -= 3_600
        _ = try good.archive.startBacklogWaits(plan: backlog(good), in: 13...13)
        XCTAssertEqual(try age(13).verified, clock.wall)
        XCTAssertEqual(try age(13).decoded, true)

        // Records from before the field were only written after decoding, so both paths accept them as they are.
        let (legacy, legacyClock, legacyAge) = try rig()
        assertNilValue(try await legacy.coordinator.planAfterSync(legacy.batch(), supervisedTrial: true))
        for index in UInt32(10)...13 {
            var old = try legacyAge(index)
            XCTAssertEqual(old.decoded, true)
            old.decoded = nil
            let bytes = try JSONEncoder().encode(old)
            XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("decoded"))
            try bytes.write(to: legacy.root.appending(path: "storage-freeing/ages/\(legacy.scope.directoryName)/\(index).json"))
        }
        legacy.elapsed = 86_400
        legacyClock.pass(hours: 24)
        legacy.decodeAllowed = false
        XCTAssertEqual(try legacy.archive.checkBacklogAges(plan: backlog(legacy), in: 10...13), .init(readyThrough: 13, hold: nil))
        _ = try requiredPlan(try await legacy.coordinator.planAfterSync(legacy.batch(), supervisedTrial: true))
    }

    func testPruningKeepsRecordsOfThePlansEarlierSessions() async throws {
        let r = try BacklogRig()
        let earlier = try PageScope(device: r.scope.device, session: 6, epoch: r.scope.epoch)
        try r.archive.capture(storageBuffer: synthetic(1, session: 6), scope: earlier, index: 1, day: "2026-12-02")
        try r.capture(2...r.newest)
        XCTAssertEqual(try r.check(), .init(readyThrough: nil, hold: .tooYoung(1, wait: 86_400)))
        let kept = r.archive.root.appending(path: "storage-freeing/ages/\(earlier.directoryName)/1.json")
        XCTAssertEqual(try r.archive.pruneBacklogAges(plan: r.plan(), from: 1, confirmedBy: r.status(oldest: 4)), 4)
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path))
        XCTAssertEqual((UInt32(2)...4).map { FileManager.default.fileExists(atPath: r.stamp($0).path) }, [false, false, true])
    }

    func testBacklogWaitsStartAFewAtATimeAndReportALaterFault() async throws {
        let r = try BacklogRig()
        try r.capture(1...r.newest)
        let plan = try r.plan()
        func start(_ range: ClosedRange<UInt32>) throws -> Archive.BacklogWaitProgress {
            try r.archive.startBacklogWaits(plan: plan, in: range)
        }
        XCTAssertEqual(try r.archive.checkBacklogAges(plan: plan, in: 1...46).hold, .tooYoung(1, wait: 86_400))
        XCTAssertFalse(FileManager.default.fileExists(atPath: r.stamp(1).path), "looking writes nothing")
        XCTAssertEqual(try start(1...46), .init(checkedThrough: 4, problem: nil))
        XCTAssertTrue(FileManager.default.fileExists(atPath: r.stamp(4).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: r.stamp(5).path))
        // Pages that already have a wait don't count against the few.
        XCTAssertEqual(try start(1...46), .init(checkedThrough: 8, problem: nil))
        let file = try r.raw(11)
        try Data(contentsOf: file).dropLast().write(to: file)
        XCTAssertEqual(try start(9...46), .init(checkedThrough: 11, problem: .damaged(11)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: r.stamp(12).path), "nothing behind it can be freed")
    }

    func testBacklogAgeCoversTheSecondCopy() async throws {
        let r = try BacklogRig(secondCopy: true)
        try r.capture(1...r.newest)
        try r.check()
        r.clock.pass(hours: 25)
        XCTAssertEqual(try r.submit(through: 46), 46)
        let path = try XCTUnwrap(r.archive.committedEntry(scope: r.scope, index: 20)).rawPath
        let copy = r.directory.appending(path: "backup").appending(path: path)
        let bytes = try Data(contentsOf: copy)
        // An identical replacement of the second copy alone still starts a new day.
        try FileManager.default.removeItem(at: copy)
        try bytes.write(to: copy)
        r.assertRefused(through: 20)
        XCTAssertEqual(try r.check(), .init(readyThrough: 19, hold: .tooYoung(20, wait: 86_400)))
        r.clock.pass(hours: 24)
        XCTAssertEqual(try r.submit(through: 46), 46)
        try bytes.dropLast().write(to: copy)
        r.assertRefused(through: 20, nil)
        XCTAssertEqual(try r.check(), .init(readyThrough: 19, hold: .damaged(20)))
        try FileManager.default.removeItem(at: copy)
        r.assertRefused(through: 20, nil)
        XCTAssertEqual(try r.submit(through: 19), 19)
    }

    func testPruningOnlyDropsRecordsBelowTheConfirmedOldestPage() async throws {
        let r = try BacklogRig()
        try r.capture(1...r.newest)
        try r.check()
        r.clock.pass(hours: 25)
        let plan = try r.plan()
        func present(_ index: UInt32) -> Bool { FileManager.default.fileExists(atPath: r.stamp(index).path) }
        // The same index from another session or recorder keeps its record.
        let others = try [PageScope(device: "synthetic", session: 6, epoch: "keeper"), PageScope(device: "other", session: 7, epoch: "keeper")]
            .map { r.archive.root.appending(path: "storage-freeing/ages/\($0.directoryName)/3.json") }
        for other in others { try LocalFiles().writeOnce(Data("{}".utf8), to: other) }

        XCTAssertEqual(try r.archive.pruneBacklogAges(plan: plan, from: 1, confirmedBy: r.status(oldest: 1)), 1)
        XCTAssertTrue(present(1))
        XCTAssertEqual(try r.archive.pruneBacklogAges(plan: plan, from: 1, confirmedBy: r.status(oldest: 20)), 20)
        XCTAssertFalse((UInt32(1)...19).contains { present($0) })
        XCTAssertTrue((UInt32(20)...46).allSatisfy { present($0) })
        XCTAssertTrue(others.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertEqual(try r.archive.pruneBacklogAges(plan: plan, from: 20, confirmedBy: r.status(oldest: 20)), 20)

        // Another session's status proves nothing about this plan.
        let storage = Wire.integer(1, 40) + Wire.integer(2, 110) + Wire.integer(3, 8) + Wire.integer(4, 953) + Wire.integer(5, 1_024)
        let reply = Wire.bytes(5, Wire.bytes(5, storage) + Wire.integer(6, 0)) + Wire.bytes(6, Wire.integer(1, 42))
        let foreign = try StorageFreeingStatus(backlogPayload: reply, scope: PageScope(device: "synthetic", session: 8, epoch: "keeper"),
                                               connection: r.connection, requestID: 42)
        XCTAssertThrowsError(try r.archive.pruneBacklogAges(plan: plan, from: 20, confirmedBy: foreign))
        XCTAssertTrue(present(20))

        // Losing a record takes permission away. If the pages were stored again, they would wait a new day.
        r.assertRefused(through: 1)
        XCTAssertEqual(try r.check(), .init(readyThrough: nil, hold: .tooYoung(1, wait: 86_400)))
    }

    func testBacklogAgeCheckRefusesChangedArchiveEvidenceAndForeignRange() async throws {
        let r = try BacklogRig()
        try r.capture(1...r.newest)
        func assertRefused(_ plan: Archive.BacklogFreeingPlan, _ range: ClosedRange<UInt32>, _ expected: StorageFreeingError,
                           line: UInt = #line) {
            XCTAssertThrowsError(try r.archive.checkBacklogAges(plan: plan, in: range), line: line) {
                XCTAssertEqual($0 as? StorageFreeingError, expected, line: line)
            }
            XCTAssertThrowsError(try r.archive.startBacklogWaits(plan: plan, in: range), line: line) {
                XCTAssertEqual($0 as? StorageFreeingError, expected, line: line)
            }
        }
        let plan = try r.plan()
        assertRefused(plan, 0...10, .changedWindow)
        assertRefused(plan, 1...47, .changedWindow)
        try r.capture(111...111)
        assertRefused(plan, 1...46, .changedWindow)
        let fresh = try r.plan()
        try r.archive.preserveUnverifiedCapture(Data([1]), index: 1, conflictingReplay: true)
        assertRefused(fresh, 1...46, .evidence)
        XCTAssertFalse(FileManager.default.fileExists(atPath: r.stamp(1).path))
    }

    func testQualificationFollowsRecorderAndEpochAcrossRecordingSessions() async throws {
        let r = try PhoneRig()
        try await r.finish(r.plan())
        let nextSession = try PageScope(device: r.scope.device, session: 8, epoch: r.scope.epoch)
        XCTAssertTrue(r.coordinator.automaticEnabled(for: nextSession))
        let otherEpoch = try PageScope(device: r.scope.device, session: 7, epoch: "next")
        let otherDevice = try PageScope(device: "other", session: 7, epoch: r.scope.epoch)
        for scope in [otherEpoch, otherDevice] {
            XCTAssertFalse(r.coordinator.qualified(for: scope))
            XCTAssertFalse(r.coordinator.automaticEnabled(for: scope))
            XCTAssertThrowsError(try r.coordinator.setAutomatic(true, for: scope.device, epoch: scope.epoch))
        }
        XCTAssertTrue(r.coordinator.automaticEnabled(for: r.scope))
    }

    private struct Refused: Error {}

    /// The caller's last check runs with the fresh status before any intent is saved. Refused there, nothing was or
    /// could have been submitted, so nothing is left pending to reconcile.
    func testRefusalBeforeTheIntentLeavesNothingPending() async throws {
        let r = try PhoneRig()
        let plan = try await r.plan()
        var checked: UInt32?
        do {
            try await r.coordinator.perform(plan, readStatus: { try r.status() }, eligible: { latest in
                checked = latest.requestID
                throw Refused()
            }, write: { _, _ in XCTFail("refused write submitted") }, observeBatch: { _ in throw Refused() })
            XCTFail("refused write performed")
        } catch is Refused {}
        XCTAssertEqual(checked, r.request)
        XCTAssertEqual(r.writes, 0)
        XCTAssertFalse(r.coordinator.needsReconciliation)
        XCTAssertNil(r.coordinator.pendingScope)
        XCTAssertFalse(r.coordinator.qualified(for: r.scope))
    }

    /// The caller's commit check runs after the post-write status, and for a trial after the follow-up observation
    /// returns, in the same step as the commit. Refused there, the trial does not pass and an automatic write is not
    /// recorded as confirmed; either way storage freeing locks until a new trial.
    func testRefusalAtTheCommitPassesNoTrialAndConfirmsNoWrite() async throws {
        let trial = try PhoneRig()
        var observed = false
        do {
            try await trial.coordinator.perform(trial.plan(), readStatus: { try trial.status(oldest: trial.writes == 0 ? 10 : 12) },
                write: { try trial.submit($0, $1) }, observeBatch: { after in
                    observed = true
                    return try trial.batch(oldest: after.state.oldest)
                }, confirm: { after in
                    XCTAssertTrue(observed)
                    XCTAssertEqual(after.state.oldest, 12)
                    throw Refused()
                })
            XCTFail("refused trial passed")
        } catch is Refused {}
        XCTAssertEqual(trial.writes, 1)
        XCTAssertFalse(trial.coordinator.qualified(for: trial.scope))
        XCTAssertFalse(trial.coordinator.needsReconciliation)
        XCTAssertFalse(trial.coordinator.hasConfirmedFrees)

        let r = try PhoneRig(newest: 109, margin: 64)
        r.elapsed = 0
        assertNilValue(try await r.coordinator.planAfterSync(r.batch(), supervisedTrial: true))
        r.elapsed = 86_400
        try await r.finish(requiredPlan(try await r.coordinator.planAfterSync(r.batch(), supervisedTrial: true)))
        XCTAssertTrue(r.coordinator.automaticEnabled(for: r.scope))
        let automatic = try requiredPlan(try await r.coordinator.planAfterSync(r.batch(oldest: 42)))
        var reads = 0
        do {
            try await r.coordinator.perform(automatic, readStatus: {
                reads += 1
                return try r.status(oldest: reads == 1 ? 42 : 46)
            }, write: { try r.submit($0, $1) }, observeBatch: { _ in throw StorageFreeingError.unexpectedBatch },
               confirm: { _ in throw Refused() })
            XCTFail("refused automatic write recorded")
        } catch is Refused {}
        XCTAssertEqual(r.writes, 2)
        XCTAssertFalse(r.coordinator.qualified(for: r.scope))
        XCTAssertFalse(r.coordinator.needsReconciliation)
    }

    /// Gemini 3: the same commit check applies when a pending trial settles on a later connection.
    func testRefusalAtTheCommitAlsoAppliesToReconciliation() async throws {
        let r = try PhoneRig()
        let plan = try await r.plan()
        var reads = 0
        do {
            try await r.coordinator.perform(plan, readStatus: {
                reads += 1
                if reads == 2 { throw CancellationError() } // The link is lost after the write.
                return try r.status()
            }, write: { try r.submit($0, $1) }, observeBatch: { _ in throw Refused() })
            XCTFail("settled without a post-write status")
        } catch is CancellationError {}
        XCTAssertEqual(r.writes, 1)
        XCTAssertTrue(r.coordinator.needsReconciliation)
        do {
            try await r.coordinator.reconcile(readStatus: { try r.status(oldest: plan.upTo + 1) },
                                              observeBatch: { after in try r.batch(oldest: after.state.oldest) },
                                              confirm: { _ in throw Refused() })
            XCTFail("refused reconciliation passed the trial")
        } catch is Refused {}
        XCTAssertEqual(r.writes, 1)
        XCTAssertFalse(r.coordinator.needsReconciliation)
        XCTAssertFalse(r.coordinator.qualified(for: r.scope))
        XCTAssertFalse(r.coordinator.hasConfirmedFrees)
    }

    func testInterruptedAgeReplacementStartsFreshDayAtNextVerification() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let r = try PhoneRig(directory: directory)
            _ = try await r.plan()
            let ages = r.root.appending(path: "storage-freeing/ages/" + r.scope.directoryName)
            // Even a complete, mature stamp in an unpublished temporary grants no age.
            let old = try Data(contentsOf: ages.appending(path: "10.json"))
            try old.write(to: ages.appending(path: ".pending-" + UUID().uuidString))
            try Data("{".utf8).write(to: ages.appending(path: ".pending-" + UUID().uuidString))
        }
        do {
            let r = try PhoneRig(directory: directory, load: true)
            try r.archive.requirePhoneArchiveHealthy()
            r.elapsed = 3 * 86_400
            assertNilValue(try await r.coordinator.planAfterSync(r.batch(), supervisedTrial: true))
        }
        let r = try PhoneRig(directory: directory, load: true)
        r.elapsed = 4 * 86_400 - 1
        assertNilValue(try await r.coordinator.planAfterSync(r.batch(), supervisedTrial: true))
        r.elapsed += 1
        let plan = try requiredPlan(try await r.coordinator.planAfterSync(r.batch(), supervisedTrial: true))
        try await r.finish(plan)
        XCTAssertTrue(r.coordinator.automaticEnabled(for: r.scope))
        XCTAssertEqual(r.writes, 1)
    }

    func testInterruptedFreeingJournalKeepsCommittedIntentAndRequiresFreshTrial() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let r = try PhoneRig(directory: directory, newest: 46)
            let plan = try await r.plan()
            do {
                try await r.coordinator.perform(plan, readStatus: {
                    guard r.writes == 0 else { throw CoreError.storageFailure }
                    return try r.status()
                }, write: { try r.submit($0, $1) }, observeBatch: { _ in XCTFail(); return try r.batch() })
                XCTFail("Expected interrupted confirmation")
            } catch CoreError.storageFailure {}
            XCTAssertEqual(r.writes, 1)
            XCTAssertTrue(r.coordinator.needsReconciliation)
            let journal = r.root.appending(path: "storage-freeing")
            try Data(contentsOf: journal.appending(path: "owner-trial.permit"))
                .write(to: journal.appending(path: ".pending-" + UUID().uuidString))
        }
        let r = try PhoneRig(directory: directory, newest: 46, load: true)
        r.elapsed = 86_400
        try r.archive.requirePhoneArchiveHealthy()
        XCTAssertTrue(r.coordinator.needsReconciliation)
        try await r.coordinator.reconcile(readStatus: { try r.status(oldest: 42) },
                                           observeBatch: { after in try r.batch(oldest: after.state.oldest) })
        XCTAssertEqual(r.writes, 0)
        XCTAssertFalse(r.coordinator.needsReconciliation)
        XCTAssertFalse(r.coordinator.qualified(for: r.scope))
        assertNilValue(try await r.coordinator.planAfterSync(r.batch(oldest: 42)))
        let fresh = try requiredPlan(try await r.coordinator.planAfterSync(r.batch(oldest: 42), supervisedTrial: true))
        XCTAssertTrue(fresh.trial)
    }

    func testUnpublishedReceiptAndWindowWitnessAreDiscarded() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let folders = ["receipts", "windows/" + UUID().uuidString]
        do {
            let r = try PhoneRig(directory: directory)
            _ = try await r.plan()
            for folder in folders {
                let parent = r.root.appending(path: folder)
                try LocalFiles.directory(parent)
                try Data("{".utf8).write(to: parent.appending(path: ".pending-" + UUID().uuidString))
            }
        }
        let r = try PhoneRig(directory: directory, load: true)
        for folder in folders {
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: r.root.appending(path: folder).path), [])
        }
        try r.archive.requirePhoneArchiveHealthy()
        r.elapsed = 86_400
        try await r.finish(requiredPlan(try await r.coordinator.planAfterSync(r.batch(), supervisedTrial: true)))
        XCTAssertEqual(r.writes, 1)
    }

    func testInterruptedRecordingOrLedgerWritesStillPreserveBytesAndBlockTrial() async throws {
        for folder in ["raw/2026-12-02", "ledger", "ledger/locations", "storage-freeing/ages/unknown"] {
            let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let bytes = synthetic(10)
            do {
                let r = try PhoneRig(directory: directory)
                _ = try await r.plan()
                var parent = r.root.appending(path: folder)
                if folder == "ledger/locations" || folder.hasPrefix("raw/") {
                    parent.append(path: r.scope.directoryName)
                }
                try LocalFiles.directory(parent)
                try bytes.write(to: parent.appending(path: ".pending-" + UUID().uuidString))
            }
            let r = try PhoneRig(directory: directory, load: true)
            r.elapsed = 86_400
            let saved = try FileManager.default.contentsOfDirectory(at: r.root.appending(path: "recovery/pending"),
                                                                    includingPropertiesForKeys: nil)
            XCTAssertEqual(saved.count, 1, folder)
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(saved.first)), bytes, folder)
            do {
                _ = try await r.coordinator.planAfterSync(r.batch(), supervisedTrial: true)
                XCTFail("Interrupted write allowed freeing in \(folder)")
            } catch StorageFreeingError.evidence {}
            XCTAssertEqual(r.writes, 0, folder)
        }
    }

    func testEpochPageCannotShortenPhoneVerificationAge() async throws {
        let r = try PhoneRig(pageTime: 1_000)
        assertNilValue(try await r.coordinator.planAfterSync(r.batch(), supervisedTrial: true))
        r.elapsed = 86_399
        r.wallJump = 10 * 86_400
        assertNilValue(try await r.coordinator.planAfterSync(r.batch(), supervisedTrial: true))
        r.elapsed = 86_400
        r.wallJump = 0
        _ = try requiredPlan(try await r.coordinator.planAfterSync(r.batch(), supervisedTrial: true))
        XCTAssertEqual(r.writes, 0)
    }

    func testAgeFloorMarginTrialCapAndLegacyReadback() async throws {
        let r = try PhoneRig(newest: 109, margin: 64)
        XCTAssertEqual(PhoneStoragePolicy(minimumAge: 0).minimumAge, 21_600)
        assertNilValue(try await r.coordinator.planAfterSync(r.batch()))
        r.elapsed = 86_340
        r.wallJump = 172_800
        assertNilValue(try await r.coordinator.planAfterSync(r.batch(), supervisedTrial: true))
        r.wallJump = 0
        r.elapsed = 86_400
        assertNilValue(try await r.coordinator.planAfterSync(r.batch()))
        let trial = try requiredPlan(try await r.coordinator.planAfterSync(r.batch(), supervisedTrial: true))
        XCTAssertEqual(trial.upTo, 41) // exactly 32, keeping 68 newer
        try await r.finish(trial)
        XCTAssertTrue(r.coordinator.automaticEnabled(for: r.scope))
        let automatic = try requiredPlan(try await r.coordinator.planAfterSync(r.batch(oldest: 42)))
        XCTAssertEqual(automatic.upTo, 45) // retain newest 64
        var reads = 0
        try await r.coordinator.perform(automatic, readStatus: {
            reads += 1
            return try r.status(oldest: reads == 1 ? 42 : 46)
        }, write: { token, status in try r.submit(token, status) }, observeBatch: { _ in throw StorageFreeingError.unexpectedBatch })
        XCTAssertEqual(r.writes, 2)
        XCTAssertFalse(r.coordinator.needsReconciliation)
        do { _ = try await r.coordinator.planAfterSync(r.batch(oldest: 42)); XCTFail("Unsafe batch accepted") } catch {}
        XCTAssertFalse(r.coordinator.qualified(for: r.scope))
    }

    func testGapsEvidenceFailedDecodeIdentityAndSecondCopyBlock() async throws {
        let gap = try PhoneRig(omit: 11)
        do { _ = try await gap.coordinator.planAfterSync(gap.batch(), supervisedTrial: true); XCTFail("Unsafe batch accepted") } catch {}
        let bad = try PhoneRig()
        bad.decodeAllowed = false
        do { _ = try await bad.coordinator.planAfterSync(bad.batch(), supervisedTrial: true); XCTFail("Unsafe batch accepted") } catch {}
        for folder in ["conflicts", "unverified", "recovery/pending"] {
            let r = try PhoneRig()
            let plan = try await r.plan()
            try LocalFiles().writeOnce(Data([1]), to: r.root.appending(path: folder + "/bytes"))
            do { try await r.finish(plan); XCTFail("evidence allowed a write") } catch {}
            XCTAssertEqual(r.writes, 0)
        }
        let copy = try PhoneRig(secondCopy: true)
        let plan = try await copy.plan()
        let file = try XCTUnwrap(copy.archive.entries.first).rawPath
        try Data([1]).write(to: XCTUnwrap(copy.backup).appending(path: file))
        do { try await copy.finish(plan); XCTFail("damaged copy allowed a write") } catch {}
        XCTAssertEqual(copy.writes, 0)
        XCTAssertEqual(copy.archive.state, .faulted(.integrity))
    }

    func testReservedConnectionAcceptsOnlyControlEnvelopes() async {
        XCTAssertTrue(StorageFreeingStatus.isControlEnvelope(Wire.bytes(6, Wire.integer(1, 20))))
        XCTAssertFalse(StorageFreeingStatus.isControlEnvelope(Data()))
        XCTAssertFalse(StorageFreeingStatus.isControlEnvelope(Wire.integer(5, 1)))
        XCTAssertFalse(StorageFreeingStatus.isControlEnvelope(Wire.bytes(6, Data([0xff]))))
        XCTAssertFalse(StorageFreeingStatus.isControlEnvelope(Wire.bytes(2, synthetic(1))))
    }

    func testPoisonedOrIncompleteBatchCannotEstablishEligibility() async throws {
        let r = try PhoneRig()
        let encrypted = Wire.bytes(13, Data(repeating: 0xa1, count: 100))
        let unknown = Wire.bytes(17, Data([1]))
        let cases = [
            Data([0xff]), Wire.integer(2, 7),
            Wire.bytes(2, synthetic(10, session: 42)),
            Wire.bytes(2, synthetic(10) + unknown),
            Wire.bytes(2, Wire.integer(2, 7) + Wire.integer(5, 10) +
                       Wire.bytes(6, Wire.integer(1, 100) + Wire.bytes(3, Wire.bytes(2, encrypted))))
        ]
        for payload in cases {
            var batch = StorageFreeingBatch(scope: r.scope, connection: r.connection)
            batch.receive(Wire.bytes(2, synthetic(10)))
            batch.receive(payload)
            XCTAssertThrowsError(try batch.finish(r.status()))
            do { _ = try await r.coordinator.planAfterSync(batch, supervisedTrial: true); XCTFail("Unsafe batch accepted") } catch {}
        }
        do { _ = try await r.coordinator.planAfterSync(r.batch(pages: [10, 11, 13]), supervisedTrial: true); XCTFail("Unsafe batch accepted") } catch {}
        XCTAssertEqual(r.writes, 0)
    }

    func testAmbiguousSubmissionAndReconciliationCannotClearAnomalyLock() async throws {
        let r = try PhoneRig()
        let plan = try await r.plan()
        do {
            try await r.coordinator.perform(plan, readStatus: { try r.status() }, write: {
                try r.submit($0, $1)
                throw CoreError.storageFailure
            }, observeBatch: { _ in try r.batch() })
            XCTFail("ambiguous submission")
        } catch {}
        XCTAssertTrue(r.coordinator.needsReconciliation)
        try await r.coordinator.reconcile(readStatus: { try r.status(oldest: 12) }, observeBatch: { _ in try r.batch(oldest: 12) })
        XCTAssertFalse(r.coordinator.qualified(for: r.scope))
        XCTAssertThrowsError(try r.coordinator.setAutomatic(true, for: r.scope.device, epoch: r.scope.epoch))
        XCTAssertEqual(r.writes, 1)
    }

    func testRestoredPageStartsNewAgeAndArchiveFaultBlocksIssuedPlan() async throws {
        let r = try PhoneRig()
        _ = try await r.plan()
        let entry = try XCTUnwrap(r.archive.committedEntry(scope: r.scope, index: 10))
        try FileManager.default.removeItem(at: r.root.appending(path: entry.rawPath))
        try r.archive.verifyOrRestorePrimary(synthetic(10), for: entry)
        assertNilValue(try await r.coordinator.planAfterSync(r.batch(), supervisedTrial: true))
        r.elapsed += 86_400
        let plan = try requiredPlan(try await r.coordinator.planAfterSync(r.batch(), supervisedTrial: true))
        XCTAssertThrowsError(try r.archive.capture(storageBuffer: Data([3]), scope: r.scope, index: 10, day: "2026-12-02"))
        do { try await r.finish(plan); XCTFail("faulted archive submitted") } catch {}
        XCTAssertEqual(r.writes, 0)
    }

    func testFreshStatusScopeCorrelationWindowAndKillSwitch() async throws {
        for kind in ["session", "epoch", "connection", "shrink", "outside", "reuse", "kill"] {
            let r = try PhoneRig()
            let plan = try await r.plan()
            let old = try r.status()
            do {
                try await r.coordinator.perform(plan, readStatus: {
                    switch kind {
                    case "session": return try r.status(scope: PageScope(device: "synthetic", session: 8, epoch: "keeper"))
                    case "epoch": return try r.status(scope: PageScope(device: "synthetic", session: 7, epoch: "different"))
                    case "connection": return try r.status(connection: UUID())
                    case "shrink": return try r.status(newest: 12)
                    case "outside": return try r.status(oldest: 12)
                    case "reuse": return old
                    default: try r.coordinator.setAutomatic(false, for: r.scope.device, epoch: r.scope.epoch); return try r.status()
                    }
                }, write: { try r.submit($0, $1) }, observeBatch: { _ in throw StorageFreeingError.unexpectedBatch })
                XCTFail(kind)
            } catch {}
            XCTAssertEqual(r.writes, 0, kind)
        }
    }

    func testOnlyConsistentPrewriteGrowthPreservesTheQualifiedPermit() async throws {
        for change in ["growth", "oldest", "decrease", "free", "connection", "epoch"] {
            let r = try PhoneRig(newest: 46)
            let trial = try await r.plan()
            try await r.finish(trial)
            let oldest = trial.upTo + 1
            let plan = try requiredPlan(try await r.coordinator.planAfterSync(r.batch(oldest: oldest)))
            do {
                try await r.coordinator.perform(plan, readStatus: {
                    switch change {
                    case "oldest": return try r.status(oldest: oldest + 1, newest: 47)
                    case "decrease": return try r.status(oldest: oldest, newest: 45)
                    case "free": return try r.status(oldest: oldest, newest: 47, freeDelta: 1)
                    case "connection": return try r.status(oldest: oldest, newest: 47, connection: UUID())
                    case "epoch": return try r.status(oldest: oldest, newest: 47,
                        scope: PageScope(device: r.scope.device, session: r.scope.session, epoch: "other"))
                    default: return try r.status(oldest: oldest, newest: 47)
                    }
                }, write: { _, _ in XCTFail("Changed status reached submission") },
                   observeBatch: { _ in throw StorageFreeingError.unexpectedBatch })
                XCTFail("Changed status was accepted")
            } catch let error as StorageFreeingError {
                XCTAssertEqual(error == .recordingGrew, change == "growth", change)
            }
            XCTAssertEqual(r.coordinator.automaticEnabled(for: r.scope), change == "growth", change)
            XCTAssertFalse(r.coordinator.needsReconciliation)
            XCTAssertEqual(r.writes, 1)
        }
    }

    func testTokenOneUseScopedRevokedAndExpired() async throws {
        let r = try PhoneRig()
        let plan = try await r.plan()
        var retained: AckBoundary.Token?
        try await r.coordinator.perform(plan, readStatus: { try r.status(oldest: r.writes == 0 ? 10 : 12) }, write: { token, status in
            retained = token
            try r.submit(token, status)
            XCTAssertThrowsError(try r.submit(token, status))
        }, observeBatch: { after in try r.batch(oldest: after.state.oldest) })
        XCTAssertThrowsError(try r.submit(XCTUnwrap(retained), r.status()))
        for mode in ["expired", "wrong scope", "wrong connection", "revoked", "diagnostic"] {
            let grant = AckBoundary.Grant(connection: r.connection, expires: .now.advanced(by: .seconds(mode == "expired" ? -1 : 5)))
            let boundary = AckBoundary.evaluate(scope: r.scope, oldest: 10, newest: 11, checkpoint: nil, issueToken: true,
                                                grant: mode == "diagnostic" ? nil : grant) { _ in nil }
            let token = try XCTUnwrap(boundary.token)
            if mode == "revoked" { token.revoke() }
            let scope = mode == "wrong scope" ? try PageScope(device: "other", session: 7, epoch: "keeper") : r.scope
            XCTAssertThrowsError(try CommandPolicy.ack(token, scope: scope, connection: mode == "wrong connection" ? UUID() : r.connection,
                                                      index: 1) { _ in XCTFail(mode) })
        }
        try r.coordinator.setAutomatic(false, for: r.scope.device, epoch: r.scope.epoch)
        XCTAssertFalse(r.coordinator.automaticEnabled(for: r.scope))
        r.backupAllowed = false
        XCTAssertThrowsError(try r.coordinator.setAutomatic(true, for: r.scope.device, epoch: r.scope.epoch))
        r.backupAllowed = true
        try r.coordinator.setAutomatic(true, for: r.scope.device, epoch: r.scope.epoch)
        XCTAssertTrue(r.coordinator.automaticEnabled(for: r.scope))
    }

    /// A caller with an anomaly but no coordinator fails closed: the permit is unlinked, so the next coordinator opens
    /// unqualified, with or without an open archive. With storage freeing never set up there is nothing to revoke.
    func testRevokingThePermitWithoutACoordinatorRequiresANewTrial() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let r = try PhoneRig(directory: directory)
            try await r.finish(r.plan())
            XCTAssertTrue(r.coordinator.qualified(for: r.scope))
            r.coordinator = nil
            try StorageFreeingCoordinator.revokePermit(of: r.archive)
            XCTAssertFalse(FileManager.default.fileExists(atPath: r.root.appending(path: "storage-freeing/owner-trial.permit").path))
        }
        // Without an open archive (a cold launch): from the root directory alone, and harmless when already gone.
        do {
            let r = try PhoneRig(directory: directory, load: true)
            XCTAssertFalse(r.coordinator.qualified(for: r.scope))
        }
        let revived = directory.appending(path: "archive/storage-freeing/owner-trial.permit")
        try Data("owner-trial-v1".utf8).write(to: revived)
        try StorageFreeingCoordinator.revokePermit(in: directory.appending(path: "archive"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: revived.path))
        XCTAssertNoThrow(try StorageFreeingCoordinator.revokePermit(in: directory.appending(path: "archive")))
        // Over anything but a regular permit file (a directory, a symbolic link, a dangling one) no coordinator opens, as
        // on `main`, so no trial can start from it. Revoking renames it aside in the same directory, never deleting what
        // it holds; a symbolic link is set aside itself, its target untouched.
        let freeingDirectory = directory.appending(path: "archive/storage-freeing")
        func quarantined() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: freeingDirectory.path)
                .filter { $0.hasPrefix("owner-trial.permit.quarantine-") }.sorted()
        }
        func coordinatorOpens() throws -> Bool {
            let archive = try Archive(root: directory.appending(path: "archive"), backupRoot: nil)
            defer { archive.close() }
            return (try? StorageFreeingCoordinator(archive: archive, verifyAudio: { _ in true }, prepareBackup: {},
                                                   notify: { _ in })) != nil
        }
        try FileManager.default.createDirectory(at: revived, withIntermediateDirectories: false)
        try Data("owner-trial-v1".utf8).write(to: revived.appending(path: "kept"))
        XCTAssertFalse(try coordinatorOpens(), "a directory")
        XCTAssertNoThrow(try StorageFreeingCoordinator.revokePermit(in: directory.appending(path: "archive")))
        XCTAssertFalse(try LocalFiles.exists(revived))
        let aside = try quarantined()
        XCTAssertEqual(aside.count, 1)
        XCTAssertEqual(try Data(contentsOf: freeingDirectory.appending(path: "\(aside[0])/kept")), Data("owner-trial-v1".utf8))
        let target = directory.appending(path: "elsewhere")
        try Data("owner-trial-v1".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: revived, withDestinationURL: target)
        XCTAssertFalse(try coordinatorOpens(), "a symbolic link")
        XCTAssertNoThrow(try StorageFreeingCoordinator.revokePermit(in: directory.appending(path: "archive")))
        XCTAssertFalse(try LocalFiles.exists(revived))
        XCTAssertEqual(try quarantined().count, 2)
        XCTAssertEqual(try Data(contentsOf: target), Data("owner-trial-v1".utf8))
        try FileManager.default.createSymbolicLink(at: revived, withDestinationURL: directory.appending(path: "missing"))
        XCTAssertFalse(try coordinatorOpens(), "a dangling symbolic link")
        XCTAssertNoThrow(try StorageFreeingCoordinator.revokePermit(in: directory.appending(path: "archive")))
        XCTAssertFalse(try LocalFiles.exists(revived))
        XCTAssertEqual(try quarantined().count, 3)
        XCTAssertTrue(try coordinatorOpens(), "once set aside")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: freeingDirectory.path)
            .filter { $0.hasPrefix(".pending-") }, [], "no temporary left behind")
        let reopened = try PhoneRig(directory: directory, load: true)
        XCTAssertFalse(reopened.coordinator.qualified(for: reopened.scope))
        XCTAssertFalse(reopened.coordinator.automaticEnabled(for: reopened.scope))

        let fresh = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: fresh) }
        let archive = try Archive(root: fresh.appending(path: "archive"), backupRoot: nil)
        defer { archive.close() }
        XCTAssertNoThrow(try StorageFreeingCoordinator.revokePermit(of: archive))
        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.root.appending(path: "storage-freeing").path))
    }

    /// An incident its caller reports again, because the caller could not remove it from its own journal, is recorded
    /// once. A different incident writes its own record.
    func testRepeatedIncidentIsRecordedOnce() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let r = try PhoneRig(directory: directory)
        try await r.finish(r.plan())
        XCTAssertTrue(r.coordinator.qualified(for: r.scope))
        let folder = r.root.appending(path: "storage-freeing")
        func reviews() throws -> Int {
            try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("review-") }.count
        }
        let before = try reviews()
        let incident = UUID()
        for _ in 0..<4 { try r.coordinator.reportAnomaly("synthetic incident", incident: incident) }
        XCTAssertEqual(try reviews(), before + 1)
        // Already recorded: even a reworded report of it writes nothing and does not conflict.
        XCTAssertNoThrow(try r.coordinator.reportAnomaly("synthetic incident, reworded", incident: incident))
        XCTAssertEqual(try reviews(), before + 1)
        XCTAssertFalse(r.coordinator.qualified(for: r.scope))
        try r.coordinator.reportAnomaly("another synthetic incident", incident: UUID())
        XCTAssertEqual(try reviews(), before + 2)
    }

    /// Codex and Gemini (eleventh review): an incident counts as recorded only through a valid review record, synced
    /// before the report is acknowledged. Codex P2 (thirteenth review): an empty file under its name, as a crash can
    /// leave, is not one: it is set aside, and a valid record is written once, so the lock can clear.
    func testRepeatedIncidentNeedsAValidReviewRecord() async throws {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let r = try PhoneRig(directory: directory)
        try await r.finish(r.plan())
        try r.coordinator.reportAnomaly("an earlier synthetic incident")
        XCTAssertFalse(r.coordinator.qualified(for: r.scope))
        let incident = UUID()
        let folder = r.root.appending(path: "storage-freeing")
        let review = folder.appending(path: "review-\(incident.uuidString).json")
        FileManager.default.createFile(atPath: review.path, contents: Data())
        for _ in 0..<5 { try r.coordinator.reportAnomaly("synthetic incident", incident: incident) }
        let recorded = try JSONDecoder().decode(String.self, from: Data(contentsOf: review))
        XCTAssertTrue(recorded.contains("synthetic incident"), recorded)
        let aside = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { $0.hasPrefix(review.lastPathComponent + ".quarantine-") }
        XCTAssertEqual(aside.count, 1, "set aside once")
        XCTAssertEqual(try Data(contentsOf: folder.appending(path: aside[0])), Data(), "its contents kept")
    }

    /// Gemini Low 2 (thirteenth review): an incident recorded once is reported again, with a different detail, after a
    /// newer supervised trial was submitted and its link dropped, so its permit is on disk and the lock is applied in
    /// full. The incident's valid record is kept rather than refused as a conflict, and the trial never qualifies.
    func testValidRecordIsKeptWhenTheLockIsAppliedAgain() async throws {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let r = try PhoneRig(directory: directory)
        let incident = UUID()
        try r.coordinator.reportAnomaly("synthetic incident", incident: incident)
        let review = r.root.appending(path: "storage-freeing/review-\(incident.uuidString).json")
        let first = try Data(contentsOf: review)
        let plan = try await r.plan()
        do {
            try await r.coordinator.perform(plan, readStatus: {
                guard r.writes == 0 else { throw CoreError.storageFailure }
                return try r.status()
            }, write: { try r.submit($0, $1) }, observeBatch: { _ in XCTFail(); return try r.batch() })
            XCTFail("Expected the link to drop")
        } catch CoreError.storageFailure {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: r.root.appending(path: "storage-freeing/owner-trial.permit").path))
        try r.coordinator.reportAnomaly("synthetic incident, worded differently when found again", incident: incident)
        XCTAssertEqual(try Data(contentsOf: review), first)
        XCTAssertFalse(FileManager.default.fileExists(atPath: r.root.appending(path: "storage-freeing/owner-trial.permit").path),
                       "applied in full")
        try await r.coordinator.reconcile(readStatus: { try r.status(oldest: plan.upTo + 1) },
                                           observeBatch: { after in try r.batch(oldest: after.state.oldest) })
        XCTAssertFalse(r.coordinator.qualified(for: r.scope), "not qualified")
    }

    /// Gemini P1 (twelfth review): an incident already recorded is reported again after a supervised trial was
    /// submitted and its link dropped, and the first report's permit removal failed (a read-only directory), clearing
    /// only the in-memory flag. With the permit still on disk and the pending trial not inhibited, the repeat applies
    /// the lock in full: the permit goes, and the trial never qualifies, in this process or after a relaunch.
    /// Needs a non-root user, for whom directory permissions apply.
    func testRepeatedIncidentAppliesTheLockAgainUntilItIsInForceOnDisk() async throws {
        guard getuid() != 0 else { throw XCTSkip("Directory permissions do not bind the root user") }
        for reconcileAfterRelaunch in [false, true] {
            let name = reconcileAfterRelaunch ? "reconciled after a relaunch" : "reconciled in this process"
            let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            var upTo: UInt32 = 0
            do {
                let r = try PhoneRig(directory: directory)
                let incident = UUID()
                let reason = "synthetic lock found when the journal was loaded"
                try r.coordinator.reportAnomaly(reason, incident: incident)
                let plan = try await r.plan()
                upTo = plan.upTo
                do {
                    try await r.coordinator.perform(plan, readStatus: {
                        guard r.writes == 0 else { throw CoreError.storageFailure }
                        return try r.status()
                    }, write: { try r.submit($0, $1) }, observeBatch: { _ in XCTFail(); return try r.batch() })
                    XCTFail("Expected the link to drop")
                } catch CoreError.storageFailure {}
                XCTAssertTrue(r.coordinator.needsReconciliation, name)
                let folder = r.root.appending(path: "storage-freeing")
                let permit = folder.appending(path: "owner-trial.permit")
                XCTAssertTrue(FileManager.default.fileExists(atPath: permit.path), "\(name): the trial's permit")
                XCTAssertEqual(chmod(folder.path, 0o555), 0)
                XCTAssertThrowsError(try r.coordinator.reportAnomaly(reason, incident: incident), name)
                XCTAssertEqual(chmod(folder.path, 0o755), 0)
                XCTAssertTrue(FileManager.default.fileExists(atPath: permit.path), "\(name): the failed removal left it")
                try r.coordinator.reportAnomaly(reason, incident: incident)
                XCTAssertFalse(FileManager.default.fileExists(atPath: permit.path), "\(name): applied in full")
                if !reconcileAfterRelaunch {
                    try await r.coordinator.reconcile(readStatus: { try r.status(oldest: plan.upTo + 1) },
                                                       observeBatch: { after in try r.batch(oldest: after.state.oldest) })
                    XCTAssertFalse(r.coordinator.qualified(for: r.scope), "\(name): not qualified")
                }
                r.coordinator = nil
            }
            let r = try PhoneRig(directory: directory, load: true)
            r.elapsed = 86_400
            if reconcileAfterRelaunch {
                XCTAssertTrue(r.coordinator.needsReconciliation, name)
                try await r.coordinator.reconcile(readStatus: { try r.status(oldest: upTo + 1) },
                                                   observeBatch: { after in try r.batch(oldest: after.state.oldest) })
            }
            XCTAssertFalse(r.coordinator.needsReconciliation, name)
            XCTAssertFalse(r.coordinator.qualified(for: r.scope), "\(name): not qualified after the relaunch")
        }
    }

    /// Codex P2 (twelfth and thirteenth reviews): an entry under a review record's name that is not a valid record (a
    /// dangling or live symbolic link, a directory, an empty or corrupt file) is set aside with its contents kept, and
    /// the record is written once. Retrying the incident stages nothing more: no `.pending-` file is left behind.
    func testReviewRecordNameHeldByANonRegularEntryIsSetAside() async throws {
        for kind in ["dangling symbolic link", "symbolic link to a file", "directory", "empty file", "corrupt file"] {
            let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let r = try PhoneRig(directory: directory)
            try await r.finish(r.plan())
            let folder = r.root.appending(path: "storage-freeing")
            let incident = UUID()
            let review = folder.appending(path: "review-\(incident.uuidString).json")
            let outside = directory.appending(path: "outside.json")
            switch kind {
            case "dangling symbolic link":
                try FileManager.default.createSymbolicLink(at: review, withDestinationURL: directory.appending(path: "missing"))
            case "symbolic link to a file":
                try Data("outside".utf8).write(to: outside)
                try FileManager.default.createSymbolicLink(at: review, withDestinationURL: outside)
            case "empty file":
                try Data().write(to: review)
            case "corrupt file":
                try Data("{\"trunc".utf8).write(to: review)
            default:
                try FileManager.default.createDirectory(at: review, withIntermediateDirectories: false)
                try Data("kept".utf8).write(to: review.appending(path: "inside"))
            }
            for _ in 0..<5 { try r.coordinator.reportAnomaly("synthetic incident", incident: incident) }
            let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            XCTAssertEqual(names.filter { $0.hasPrefix(".pending-") }, [], kind)
            let aside = names.filter { $0.hasPrefix(review.lastPathComponent + ".quarantine-") }
            XCTAssertEqual(aside.count, 1, kind)
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: review.path)[.type] as? FileAttributeType,
                           .typeRegular, kind)
            XCTAssertFalse(r.coordinator.qualified(for: r.scope), kind)
            if kind == "directory" {
                XCTAssertEqual(try Data(contentsOf: folder.appending(path: aside[0]).appending(path: "inside")), Data("kept".utf8))
            }
            if kind == "empty file" || kind == "corrupt file" {
                XCTAssertEqual(try Data(contentsOf: folder.appending(path: aside[0])), kind == "empty file" ? Data() : Data("{\"trunc".utf8))
                XCTAssertFalse(try JSONDecoder().decode(String.self, from: Data(contentsOf: review)).isEmpty, kind)
            }
            if kind == "symbolic link to a file" {
                XCTAssertEqual(try Data(contentsOf: outside), Data("outside".utf8), "nothing written through the link")
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appending(path: "missing").path), kind)
        }
    }

    /// Codex P2 (fourteenth review): a FIFO with no writer under a review record's name is set aside without being
    /// opened, so recording the incident never blocks. A watchdog opens it for writing after five seconds, which would
    /// release a blocked reader and fail the timing check.
    func testReviewRecordNameHeldByAFIFONeverBlocks() async throws {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let r = try PhoneRig(directory: directory)
        try await r.finish(r.plan())
        let folder = r.root.appending(path: "storage-freeing")
        let incident = UUID()
        let review = folder.appending(path: "review-\(incident.uuidString).json")
        XCTAssertEqual(mkfifo(review.path, 0o600), 0)
        releaseFIFOReaders(at: review.path, after: 5)
        let started = Date()
        for _ in 0..<3 { try r.coordinator.reportAnomaly("synthetic incident", incident: incident) }
        XCTAssertLessThan(Date().timeIntervalSince(started), 4, "never waited on the FIFO")
        let aside = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { $0.hasPrefix(review.lastPathComponent + ".quarantine-") }
        XCTAssertEqual(aside.count, 1, "set aside once")
        var info = stat()
        XCTAssertEqual(lstat(folder.appending(path: aside.first ?? "missing").path, &info), 0)
        XCTAssertEqual(info.st_mode & S_IFMT, S_IFIFO, "the FIFO itself is kept")
        XCTAssertFalse(try JSONDecoder().decode(String.self, from: Data(contentsOf: review)).isEmpty, "a valid record")
        XCTAssertFalse(r.coordinator.qualified(for: r.scope))
    }

    /// Codex P2 (fourteenth review): a valid review record that cannot be read (no read permission, its directory
    /// writable) is never taken for an invalid one. The report fails, so the caller keeps the lock pending, and the
    /// record stays in place byte for byte with nothing set aside or published. Once readable, the repeat is
    /// acknowledged. Needs a non-root user, for whom file permissions apply.
    func testUnreadableValidRecordIsNeverReplaced() async throws {
        guard getuid() != 0 else { throw XCTSkip("File permissions do not bind the root user") }
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let r = try PhoneRig(directory: directory)
        let incident = UUID()
        try r.coordinator.reportAnomaly("synthetic incident", incident: incident)
        let folder = r.root.appending(path: "storage-freeing")
        let review = folder.appending(path: "review-\(incident.uuidString).json")
        let original = try Data(contentsOf: review)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertEqual(chmod(review.path, 0), 0)
        for _ in 0..<3 { XCTAssertThrowsError(try r.coordinator.reportAnomaly("synthetic incident", incident: incident)) }
        XCTAssertEqual(chmod(review.path, 0o600), 0)
        XCTAssertEqual(try Data(contentsOf: review), original, "kept byte for byte")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), names.sorted(),
                       "nothing set aside or published")
        try r.coordinator.reportAnomaly("synthetic incident", incident: incident)
        XCTAssertEqual(try Data(contentsOf: review), original)
    }

    /// Codex P2 (fifteenth review): a FIFO appears under a review record's name after it was checked and before the
    /// record is created. The exclusive create refuses it, and it is checked again without a blocking read, set aside
    /// and replaced by a valid record. A watchdog writes to it after five seconds, which would release a blocked reader
    /// and fail the timing check.
    func testFIFOSwappedInBeforeTheRecordIsPublishedNeverBlocks() async throws {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let r = try PhoneRig(directory: directory)
        try await r.finish(r.plan())
        let folder = r.root.appending(path: "storage-freeing")
        let incident = UUID()
        let review = folder.appending(path: "review-\(incident.uuidString).json")
        var swapped = false
        r.coordinator.beforeReceiptPublish = { url in
            guard !swapped, url == review else { return }
            swapped = true
            XCTAssertEqual(mkfifo(url.path, 0o600), 0)
        }
        releaseFIFOReaders(at: review.path, after: 5)
        let started = Date()
        try r.coordinator.reportAnomaly("synthetic incident", incident: incident)
        XCTAssertLessThan(Date().timeIntervalSince(started), 4, "never waited on the FIFO")
        XCTAssertTrue(swapped)
        let aside = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { $0.hasPrefix(review.lastPathComponent + ".quarantine-") }
        XCTAssertEqual(aside.count, 1, "set aside once")
        var info = stat()
        XCTAssertEqual(lstat(folder.appending(path: aside.first ?? "missing").path, &info), 0)
        XCTAssertEqual(info.st_mode & S_IFMT, S_IFIFO, "the FIFO itself is kept")
        XCTAssertFalse(try JSONDecoder().decode(String.self, from: Data(contentsOf: review)).isEmpty, "a valid record")
    }

    /// Codex P2 (fifteenth review): a damaged review record far larger than any record (a sparse 4 GiB file) is never
    /// read whole. It is set aside by rename, its bytes kept, and a valid record is published.
    func testOversizedReviewRecordIsSetAsideUnread() async throws {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let r = try PhoneRig(directory: directory)
        try await r.finish(r.plan())
        let folder = r.root.appending(path: "storage-freeing")
        let incident = UUID()
        let review = folder.appending(path: "review-\(incident.uuidString).json")
        let size: UInt64 = 4 << 30
        FileManager.default.createFile(atPath: review.path, contents: Data("\"synthetic\"".utf8))
        let handle = try FileHandle(forWritingTo: review)
        try handle.truncate(atOffset: size)
        try handle.close()
        let started = Date()
        try r.coordinator.reportAnomaly("synthetic incident", incident: incident)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1, "never read whole")
        let aside = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { $0.hasPrefix(review.lastPathComponent + ".quarantine-") }
        XCTAssertEqual(aside.count, 1, "set aside once")
        let kept = try FileManager.default.attributesOfItem(atPath: folder.appending(path: aside.first ?? "missing").path)
        XCTAssertEqual((kept[.size] as? NSNumber)?.uint64Value, size, "its bytes kept")
        XCTAssertFalse(try JSONDecoder().decode(String.self, from: Data(contentsOf: review)).isEmpty, "a valid record")
    }

    /// Codex P2 (fifteenth review): a valid review record is synced through the descriptor it was validated through,
    /// never reopened by path, so a record without write permission is still acknowledged and left as it is. Needs a
    /// non-root user, for whom file permissions apply.
    func testValidRecordIsSyncedThroughTheDescriptorItWasReadThrough() async throws {
        guard getuid() != 0 else { throw XCTSkip("File permissions do not bind the root user") }
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let r = try PhoneRig(directory: directory)
        let incident = UUID()
        try r.coordinator.reportAnomaly("synthetic incident", incident: incident)
        let folder = r.root.appending(path: "storage-freeing")
        let review = folder.appending(path: "review-\(incident.uuidString).json")
        let original = try Data(contentsOf: review)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertEqual(chmod(review.path, 0o400), 0)
        try r.coordinator.reportAnomaly("synthetic incident", incident: incident)
        XCTAssertEqual(try Data(contentsOf: review), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), names.sorted())
    }

    /// Codex P2 (sixteenth review): a damaged review record over the size limit that cannot be read (mode 000) is set
    /// aside by its size alone, never opened, so it cannot block every retry. A valid record is published. Needs a
    /// non-root user, for whom file permissions apply.
    func testUnreadableOversizedRecordIsSetAsideUnopened() async throws {
        guard getuid() != 0 else { throw XCTSkip("File permissions do not bind the root user") }
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let r = try PhoneRig(directory: directory)
        let folder = r.root.appending(path: "storage-freeing")
        let incident = UUID()
        let review = folder.appending(path: "review-\(incident.uuidString).json")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: 65_537).write(to: review)
        XCTAssertEqual(chmod(review.path, 0), 0)
        try r.coordinator.reportAnomaly("synthetic incident", incident: incident)
        let aside = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { $0.hasPrefix(review.lastPathComponent + ".quarantine-") }
        XCTAssertEqual(aside.count, 1, "set aside once")
        var info = stat()
        XCTAssertEqual(lstat(folder.appending(path: aside.first ?? "missing").path, &info), 0)
        XCTAssertEqual(info.st_size, 65_537, "its bytes kept")
        XCTAssertEqual(info.st_mode & 0o777, 0, "still unreadable: it was never opened or changed")
        XCTAssertFalse(try JSONDecoder().decode(String.self, from: Data(contentsOf: review)).isEmpty, "a valid record")
    }

    /// Codex P2 (sixteenth review): a lock reported with a 64 KiB detail of control characters, each escaped to six bytes,
    /// still produces a record its own check accepts: the detail is truncated with a marker. Retried, it sets nothing
    /// aside.
    func testMaximalDetailProducesAValidRecord() async throws {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let r = try PhoneRig(directory: directory)
        let incident = UUID()
        let detail = String(repeating: "\u{1}", count: 65_536)
        for _ in 0..<5 { try r.coordinator.reportAnomaly(detail, incident: incident) }
        let folder = r.root.appending(path: "storage-freeing")
        let review = folder.appending(path: "review-\(incident.uuidString).json")
        let bytes = try Data(contentsOf: review)
        XCTAssertLessThanOrEqual(bytes.count, 64 * 1024)
        let recorded = try JSONDecoder().decode(String.self, from: bytes)
        XCTAssertTrue(recorded.hasSuffix("[detail truncated]"), String(recorded.suffix(40)))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.contains(".quarantine-") }, [],
                       "nothing set aside")
    }

    func testFailedKillSwitchSaveRevokesOlderEnabledStateAcrossRelaunch() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let r = try PhoneRig(directory: directory)
            try await r.finish(r.plan())
            XCTAssertTrue(r.coordinator.automaticEnabled(for: r.scope))
            let state = r.root.appending(path: "storage-freeing/state.json")
            let saved = directory.appending(path: "last-good-state")
            try FileManager.default.moveItem(at: state, to: saved)
            try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false)
            XCTAssertThrowsError(try r.coordinator.setAutomatic(false, for: r.scope.device, epoch: r.scope.epoch))
            XCTAssertFalse(r.coordinator.automaticEnabled(for: r.scope))
            try FileManager.default.removeItem(at: state)
            try FileManager.default.moveItem(at: saved, to: state)
        }
        let reopened = try PhoneRig(directory: directory, load: true)
        XCTAssertFalse(reopened.coordinator.automaticEnabled(for: reopened.scope))
        XCTAssertFalse(reopened.coordinator.qualified(for: reopened.scope))
        XCTAssertThrowsError(try reopened.coordinator.setAutomatic(true, for: reopened.scope.device, epoch: reopened.scope.epoch))
    }

    func testPostWriteAnomaliesPersistEvidenceAndRequireNewTrial() async throws {
        for kind in ["redelivery", "missing", "free"] {
            let r = try PhoneRig()
            let plan = try await r.plan()
            do {
                try await r.coordinator.perform(plan, readStatus: {
                    if r.writes == 0 { return try r.status() }
                    if kind == "free" {
                        // Counter delta disagrees with the reported storage window.
                        return try r.status(oldest: 12, freeDelta: 1)
                    }
                    return try r.status(oldest: 12)
                }, write: { try r.submit($0, $1) }, observeBatch: { _ in
                    try r.batch(oldest: 12, pages: kind == "redelivery" ? [11, 12, 13] : [13])
                })
                XCTFail(kind)
            } catch {}
            XCTAssertFalse(r.coordinator.automaticEnabled(for: r.scope))
            XCTAssertFalse(r.notices.isEmpty)
            if r.coordinator.needsReconciliation {
                do { try await r.coordinator.reconcile(readStatus: { try r.status() }, observeBatch: { _ in try r.batch() }); XCTFail() }
                catch {}
            }
            XCTAssertFalse(r.coordinator.needsReconciliation)
            XCTAssertFalse(r.coordinator.qualified(for: r.scope))
            XCTAssertThrowsError(try r.coordinator.setAutomatic(true, for: r.scope.device, epoch: r.scope.epoch))
            XCTAssertEqual(r.writes, 1)
            let evidence = try FileManager.default.contentsOfDirectory(atPath: r.root.appending(path: "storage-freeing").path)
            XCTAssertTrue(evidence.contains { UUID(uuidString: String($0.dropLast(5))) != nil })
        }
    }

    func testOnlyStrictDeviceStatusCanQualifyAsPacketless() async throws {
        let timestamp = Wire.integer(1, 1_700_000_000_000)
        let recording = Wire.bytes(9, Wire.integer(1, 1))
        let header = Wire.integer(2, 3) + Wire.integer(5, 1000)
        func status(_ chunk: Data, extra: Data = Data(), prefix: Data = Data()) -> Bool {
            FlashPage(storageBuffer: header + prefix + Wire.bytes(6, timestamp + Wire.bytes(3, chunk) + extra)).isStrictDeviceStatus
        }
        XCTAssertTrue(status(recording, extra: Wire.bytes(3, Wire.bytes(6, Wire.integer(5, 99)))))
        XCTAssertTrue(status(Wire.integer(1, 250) + Wire.bytes(12, Wire.integer(2, 1))))
        for chunk in [Data(), recording + recording, Wire.bytes(9, Data()), Wire.bytes(9, Data([8])),
                      Wire.bytes(9, Wire.integer(1, 3)), Wire.bytes(9, Wire.integer(4, 1)),
                      Wire.bytes(9, Wire.integer(1, 1) + Wire.integer(1, 1)),
                      Wire.bytes(9, Wire.bytes(1, Data([1]))), Wire.bytes(10, Wire.integer(1, 1)),
                      Wire.bytes(14, Wire.integer(1, 1)), Wire.integer(1, 1), recording + Wire.bytes(2, Data())] {
            XCTAssertFalse(status(chunk))
        }
        for extra in [timestamp, Wire.integer(4, 1), Data([8]), Wire.bytes(3, Wire.bytes(2, Wire.integer(11, 1)))] {
            XCTAssertFalse(status(recording, extra: extra))
        }
        for prefix in [Wire.integer(7, 1), Wire.integer(1, 1), Wire.integer(8, 1), Wire.integer(2, 3)] {
            XCTAssertFalse(status(recording, prefix: prefix))
        }
    }

    func testRecoveredPendingDuplicatesRequireFreshStatusCopyAndRecheckEachWrite() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let manager = FileManager.default
        defer { try? manager.removeItem(at: root) }
        let scope = try PageScope(device: "synthetic", session: 3, epoch: "keeper")
        let page = Wire.integer(1, 1_700_000_000_000) + Wire.bytes(3, Wire.bytes(9, Wire.integer(1, 1)))
        let raw = Wire.integer(2, 3) + Wire.integer(5, 1000) + Wire.bytes(6, page)
        let seed = try Archive(root: root, backupRoot: nil)
        let entry = try seed.captureEntry(storageBuffer: raw, scope: scope, index: 1000, day: "2026-01-01").entry
        seed.close()
        let primary = root.appending(path: entry.rawPath)
        let route = root.appending(path: "ledger/locations/\(scope.directoryName)/1000.path")
        let lookup = root.appending(path: "ledger/index/\(scope.directoryName)/1000.json")
        let originals = try [primary, route, lookup].map { file -> Data in
            let data = try Data(contentsOf: file)
            try data.write(to: file.deletingLastPathComponent().appending(path: ".pending-" + UUID().uuidString))
            return data
        }
        let archive = try Archive(root: root, backupRoot: nil)
        defer { archive.close() }
        let clock = AgingClock()
        archive.phoneClock = clock.phone
        let folder = root.appending(path: "recovery/pending")
        let files = try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 3)
        func plan(_ copies: [UInt32: Data]?) throws -> Archive.BacklogFreeingPlan {
            try archive.prepareBacklogFreeing(device: scope.device, epoch: scope.epoch, sessionLimit: 3,
                                              range: 1000...1000, completedSyncStatusCopies: copies)
        }
        let storage = Wire.integer(1, 1000) + Wire.integer(2, 1100) + Wire.integer(3, 3)
            + Wire.integer(4, 100) + Wire.integer(5, 200)
        let reply = Wire.bytes(5, Wire.bytes(5, storage) + Wire.integer(6, 0)) + Wire.bytes(6, Wire.integer(1, 42))
        var writes = 0
        func submit(_ plan: Archive.BacklogFreeingPlan) throws {
            let status = try StorageFreeingStatus(backlogPayload: reply, scope: scope, connection: UUID(), requestID: 42)
            try archive.authorizeBacklogAck(status: status, plan: plan, through: 1000) { _ in writes += 1 }
        }
        XCTAssertThrowsError(try plan(nil))
        XCTAssertThrowsError(try archive.prepareBacklogFreeing(device: scope.device, epoch: scope.epoch, sessionLimit: 2,
                                                                range: 1000...1000, completedSyncStatusCopies: [1000: raw]))
        XCTAssertThrowsError(try submit(plan([:])))
        XCTAssertThrowsError(try submit(plan([1000: raw + Wire.integer(7, 0)])))
        XCTAssertThrowsError(try archive.prepareBacklogFreeing(device: "other", epoch: "keeper", sessionLimit: 3,
                                                                range: 1000...1000, completedSyncStatusCopies: [1000: raw]))
        let verified = try plan([1000: raw])
        XCTAssertEqual(verified.verifiedPendingCount, 3)
        // The copy must also be a day old. This test is about the interrupted files, so age it first.
        XCTAssertThrowsError(try submit(verified)) { XCTAssertEqual($0 as? StorageFreeingError, .noLongerEligible) }
        XCTAssertEqual(try archive.checkBacklogAges(plan: verified, in: 1000...1000).hold, .tooYoung(1000, wait: 86_400))
        XCTAssertEqual(try archive.startBacklogWaits(plan: verified, in: 1000...1000), .init(checkedThrough: 1000, problem: nil))
        clock.pass(hours: 24)
        try submit(verified)
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(Set(try files.map { try Data(contentsOf: $0) }), Set(originals))
        let item = try XCTUnwrap(files.first)
        let saved = try Data(contentsOf: item)
        func expectEvidence(file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertThrowsError(try submit(verified), file: file, line: line) { error in
                XCTAssertEqual(error as? StorageFreeingError, .evidence, file: file, line: line)
            }
        }
        try manager.removeItem(at: item)
        expectEvidence()
        let different = raw + Wire.integer(7, 0)
        XCTAssertTrue(FlashPage(storageBuffer: different).isStrictDeviceStatus)
        let wrongRoute = Data(entry.rawPath.replacingOccurrences(of: "2026-01-01", with: "2026-01-02").utf8)
        let noncanonical = try Data(contentsOf: lookup) + Data([10])
        for data in [Data(), raw.dropLast(), different, raw + Data([1]), Data("raw/../../bad/1.page".utf8),
                     wrongRoute, noncanonical, Data(repeating: 0, count: 4_194_305)] {
            try data.write(to: item)
            XCTAssertThrowsError(try plan([1000: raw]))
            expectEvidence()
            XCTAssertEqual(try Data(contentsOf: item), data)
        }
        try manager.removeItem(at: item)
        try manager.linkItem(at: primary, to: item)
        XCTAssertThrowsError(try plan([1000: raw]))
        expectEvidence()
        try manager.removeItem(at: item)
        try manager.createSymbolicLink(at: item, withDestinationURL: primary)
        XCTAssertThrowsError(try plan([1000: raw]))
        XCTAssertThrowsError(try submit(verified)) { error in
            XCTAssertEqual(error as? CoreError, .unsafePath)
        }
        try manager.removeItem(at: item)
        try saved.write(to: item)
        // The hard link above changed the copy's own file record, so its day starts again.
        XCTAssertThrowsError(try submit(verified)) { XCTAssertEqual($0 as? StorageFreeingError, .noLongerEligible) }
        XCTAssertEqual(try archive.checkBacklogAges(plan: verified, in: 1000...1000).hold, .tooYoung(1000, wait: 86_400))
        XCTAssertEqual(try archive.startBacklogWaits(plan: verified, in: 1000...1000), .init(checkedThrough: 1000, problem: nil))
        clock.pass(hours: 24)
        try submit(verified)
        XCTAssertEqual(writes, 2)
        let extra = folder.appending(path: "\(UUID().uuidString)-.pending-\(UUID().uuidString)")
        try raw.write(to: extra)
        expectEvidence()
        try manager.removeItem(at: extra)
        try raw.dropLast().write(to: primary)
        XCTAssertThrowsError(try plan([1000: raw]))
        XCTAssertThrowsError(try submit(verified)) { error in
            XCTAssertEqual(error as? CoreError, .corruptLedger)
        }
        XCTAssertEqual(writes, 2)
    }

    func testRecordingStatusWithoutAudioBlocksAutoFreeEvenWithVerifiedCopy() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = try Archive(root: directory.appending(path: "archive"), backupRoot: nil)
        defer { archive.close() }
        let scope = try PageScope(device: "synthetic", session: 3, epoch: "keeper")
        let recording = Wire.integer(1, 1)
        let page = Wire.integer(1, 1_700_000_000_000) + Wire.bytes(3, Wire.bytes(9, recording))
        let raw = Wire.integer(2, 3) + Wire.integer(5, 1000) + Wire.bytes(6, page)
        XCTAssertEqual(FlashPage(storageBuffer: raw).packetlessLayout, .deviceData)
        try archive.capture(storageBuffer: raw, scope: scope, index: 1000, day: "2026-01-01")

        let storage = Wire.integer(1, 1000) + Wire.integer(2, 1100) + Wire.integer(3, 3)
            + Wire.integer(4, 100) + Wire.integer(5, 200)
        let state = Wire.bytes(5, storage) + Wire.integer(6, 0) + Wire.bytes(7, recording)
        let reply = Wire.bytes(5, state) + Wire.bytes(6, Wire.integer(1, 42))
        XCTAssertEqual(TrialStorageSnapshot.recordingMode(reply, requestID: 42), .recording)
        let status = try StorageFreeingStatus(backlogPayload: reply, scope: scope, connection: UUID(), requestID: 42)
        let plan = try archive.prepareBacklogFreeing(device: scope.device, epoch: scope.epoch,
                                                     sessionLimit: 3, range: 1000...1000)
        XCTAssertEqual(plan.eligibleUpTo, 1000)
        XCTAssertThrowsError(try archive.authorizeBacklogAck(status: status, plan: plan, through: 1000) { _ in
            XCTFail("A status report is not evidence of playable sound")
        }) { error in
            XCTAssertEqual(error as? StorageFreeingError, .unsafePage(1000))
        }
    }

    func testBacklogFreeingAcceptsOpenNewestMultiSessionStatusAndHonors64PageMargin() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = try Archive(root: directory.appending(path: "archive"), backupRoot: nil)
        defer { archive.close() }
        let s1 = try PageScope(device: "real-pendant", session: 1, epoch: "keeper")
        let s2 = try PageScope(device: "real-pendant", session: 2, epoch: "keeper")
        let s3 = try PageScope(device: "real-pendant", session: 3, epoch: "keeper")
        let conn = UUID()

        // Capture 100 real-style pages across two historical sessions (1000...1049 in session 1, 1050...1099 in session 2),
        // carrying a telemetry chunk so FlashPage classifies them `.unverified` just like real Pendant pages.
        func realPage(_ index: UInt32, session: UInt32) -> Data {
            let frame = Data([0xb8]) + Data(repeating: UInt8(index % 200), count: 39)
            let audioChunk = Wire.integer(1, 0) + Wire.bytes(2, Wire.bytes(4, frame) + Wire.integer(11, 1))
            let telemetryChunk = Wire.integer(1, 20) + Wire.bytes(5, Wire.integer(1, 90))
            let page = Wire.integer(1, 1_700_000_000_000 + UInt64(index) * 1_000)
                + Wire.bytes(3, audioChunk) + Wire.bytes(3, telemetryChunk)
            return Wire.integer(2, UInt64(session)) + Wire.integer(4, UInt64(index)) + Wire.integer(5, UInt64(index)) + Wire.bytes(6, page)
        }
        for index in UInt32(1000)...1049 {
            try archive.capture(storageBuffer: realPage(index, session: 1), scope: s1, index: index, day: "2026-12-09")
        }
        for index in UInt32(1050)...1099 {
            try archive.capture(storageBuffer: realPage(index, session: 2), scope: s2, index: index, day: "2026-12-09")
        }

        // Open-newest status: total 200, free 100 -> 100 occupied slots = newest (1100) - oldest (1000).
        let storage = Wire.integer(1, 1000) + Wire.integer(2, 1100) + Wire.integer(3, 3)
            + Wire.integer(4, 100) + Wire.integer(5, 200)
        let payload = Wire.bytes(5, Wire.bytes(5, storage) + Wire.integer(6, 0)) + Wire.bytes(6, Wire.integer(1, 42))
        XCTAssertThrowsError(try StorageFreeingStatus(payload: payload, scope: s3, connection: conn, requestID: 42),
                             "strict status still refuses open-newest")
        let status = try StorageFreeingStatus(backlogPayload: payload, scope: s3, connection: conn, requestID: 42)
        XCTAssertEqual(status.storedRange, 1000...1099)

        let plan = try archive.prepareBacklogFreeing(device: "real-pendant", epoch: "keeper",
                                                     sessionLimit: 3, range: 1000...1035)
        XCTAssertEqual(plan.eligibleUpTo, 1035)
        XCTAssertEqual(plan.eligibleCount, 36)
        // Copies must be a day old. Age them all, so each refusal below has its own cause.
        let clock = AgingClock()
        archive.phoneClock = clock.phone
        func age() throws {
            let all = try archive.prepareBacklogFreeing(device: "real-pendant", epoch: "keeper", sessionLimit: 3, range: 1000...1099)
            var next: UInt32 = 1000
            while try next <= XCTUnwrap(all.eligibleUpTo) {
                next = try archive.startBacklogWaits(plan: all, in: next...XCTUnwrap(all.eligibleUpTo)).checkedThrough + 1
            }
            clock.pass(hours: 24)
        }
        try age()

        // Probe 32-page ACK succeeds and encodes exact msg 7 through CommandPolicy.ack; token is revoked afterwards.
        var encoded: Data?
        var leaked: AckBoundary.Token?
        try archive.authorizeBacklogAck(status: status, plan: plan, through: 1031, keepMargin: 64) { token in
            leaked = token
            try CommandPolicy.ack(token, scope: s3, connection: conn, index: 1) { bytes in
                encoded = bytes
            }
        }
        XCTAssertNotNil(encoded)
        XCTAssertThrowsError(try CommandPolicy.ack(try XCTUnwrap(leaked), scope: s3, connection: conn, index: 2) { _ in })

        // Violating the 64-page safety margin (1099 - 1036 = 63 < 64) is refused even when eligibleUpTo covers 1099.
        let widePlan = try archive.prepareBacklogFreeing(device: "real-pendant", epoch: "keeper",
                                                         sessionLimit: 3, range: 1000...1099)
        XCTAssertEqual(widePlan.eligibleUpTo, 1099)
        XCTAssertThrowsError(try archive.authorizeBacklogAck(status: status, plan: widePlan, through: 1036, keepMargin: 64) { _ in
            XCTFail("must not authorize past 64-page margin")
        })

        // A caller cannot lower the reserve, even with a wide plan.
        XCTAssertThrowsError(try archive.authorizeBacklogAck(status: status, plan: widePlan, through: 1036, keepMargin: 63) { _ in
            XCTFail("caller reduced the reserve")
        })
        // A plan is not proof. Damage to even the LAST local file must veto the entire chunk.
        let last = try XCTUnwrap(archive.committedEntry(scope: s1, index: 1031))
        let raw = directory.appending(path: "archive").appending(path: last.rawPath)
        let original = try Data(contentsOf: raw)
        var damaged = original
        damaged[damaged.count - 1] ^= 1
        try damaged.write(to: raw)
        XCTAssertThrowsError(try archive.authorizeBacklogAck(status: status, plan: plan, through: 1031, keepMargin: 64) { _ in
            XCTFail("a file of the right length is not proof")
        })
        try FileManager.default.removeItem(at: raw)
        XCTAssertThrowsError(try archive.authorizeBacklogAck(status: status, plan: plan, through: 1031, keepMargin: 64) { _ in
            XCTFail("the phone copy must still exist")
        })
        try original.write(to: raw)
        try age()

        // A gap stops eligibleUpTo right before the missing index.
        let gapped = try archive.prepareBacklogFreeing(device: "real-pendant", epoch: "keeper",
                                                       sessionLimit: 3, range: 1000...1120)
        XCTAssertEqual(gapped.eligibleUpTo, 1099)

        // A later append under a different session invalidates a cached plan. A fresh plan stops
        // before the reused slot instead of guessing which recording the Pendant will remove.
        try archive.capture(storageBuffer: realPage(1013, session: 2), scope: s2, index: 1013, day: "2026-12-09")
        XCTAssertThrowsError(try archive.authorizeBacklogAck(status: status, plan: widePlan, through: 1031, keepMargin: 64) { _ in
            XCTFail("the archive changed after planning")
        })
        let reused = try archive.prepareBacklogFreeing(device: "real-pendant", epoch: "keeper",
                                                       sessionLimit: 3, range: 1000...1035)
        XCTAssertEqual(reused.eligibleUpTo, 1012)

        // A conflict file blocks backlog freeing fail-closed.
        try archive.preserveUnverifiedCapture(Data([0xDE, 0xAD]), index: 1000, conflictingReplay: true)
        XCTAssertThrowsError(try archive.prepareBacklogFreeing(device: "real-pendant", epoch: "keeper",
                                                               sessionLimit: 3, range: 1000...1035))
        XCTAssertThrowsError(try archive.authorizeBacklogAck(status: status, plan: widePlan, through: 1031, keepMargin: 64) { _ in
            XCTFail("must not authorize when conflicts exist")
        })
        XCTAssertThrowsError(try archive.authorizeBacklogAck(status: status, plan: reused, through: 1012, keepMargin: 64) { _ in
            XCTFail("must not authorize when conflicts exist")
        })
    }

    #if os(Linux)
    func testSIGKILLBeforeWriteAfterWriteAndAfterConfirmation() async throws {
        for stage in ["before-write", "after-write", "during-observation", "after-confirm"] {
            let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let child = Process()
            child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            child.arguments = ["PendantCoreTests.PhoneStorageTests/testCrashProcess"]
            child.environment = ["PHONE_TEST_DIR": directory.path, "PHONE_TEST_STAGE": stage]
            try child.run()
            child.waitUntilExit()
            XCTAssertEqual(child.terminationReason, .uncaughtSignal)
            XCTAssertEqual(child.terminationStatus, SIGKILL)
            let r = try PhoneRig(directory: directory, load: true)
            let floor: UInt32 = FileManager.default.fileExists(atPath: directory.appending(path: "flash-oldest-12").path) ? 12 : 10
            XCTAssertEqual(floor, stage == "before-write" ? 10 : 12)
            XCTAssertEqual(r.coordinator.needsReconciliation, stage != "after-confirm")
            var reads = 0
            do {
                try await r.coordinator.reconcile(readStatus: { reads += 1; return try r.status(oldest: floor) },
                    observeBatch: { _ in try r.batch(oldest: floor) })
                XCTAssertFalse(["before-write", "during-observation"].contains(stage))
            } catch { XCTAssertTrue(["before-write", "during-observation"].contains(stage)) }
            XCTAssertEqual(reads, stage == "after-confirm" ? 0 : 1)
            XCTAssertFalse(r.coordinator.needsReconciliation)
            XCTAssertEqual(r.coordinator.automaticEnabled(for: r.scope), ["after-write", "after-confirm"].contains(stage))
            XCTAssertEqual(r.writes, 0)
        }
    }

    func testCrashProcess() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["PHONE_TEST_DIR"], let stage = env["PHONE_TEST_STAGE"] else {
            throw XCTSkip("Only the process-kill parent invokes the crash helper")
        }
        let r = try PhoneRig(directory: URL(fileURLWithPath: path))
        let plan = try await r.plan()
        try await r.coordinator.perform(plan, readStatus: { try r.status(oldest: r.writes == 0 ? 10 : 12) }, write: { token, status in
            if stage == "before-write" { _ = kill(getpid(), SIGKILL) }
            try r.submit(token, status)
            if stage == "after-write" { _ = kill(getpid(), SIGKILL) }
        }, observeBatch: { _ in
            if stage == "during-observation" { _ = kill(getpid(), SIGKILL) }
            return try r.batch(oldest: 12)
        })
        if stage == "after-confirm" { _ = kill(getpid(), SIGKILL) }
        XCTFail("Missed kill point")
    }
    #endif
}
