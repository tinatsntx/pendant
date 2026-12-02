import Foundation
import XCTest
@testable import PendantCore
#if os(Linux)
import Glibc
#endif

final class CaptureFaultReplayTests: XCTestCase {
    private let device = "synthetic-pendant"
    private let day = "2026-01-01"

    func testInterleavedFragmentGroupsKeepDuplicatesAndConflictsScoped() throws {
        let sandbox = try makeReplaySandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let archive = try openReplayArchive(in: sandbox)
        defer { archive.close() }
        let scope = try makeScope()
        var replay = NotificationReplay(archive: archive, device: device, day: day, expected: [0, 1, 2])
        let a = notifications(synthetic(0), message: 100, count: 4)
        let b = notifications(synthetic(1), message: 101, count: 4)
        let c = notifications(synthetic(2), message: 102, count: 4)
        var changed = c[2]
        changed[changed.count - 1] ^= 1
        for packet in [a[2], b[3], c[2], a[0], b[1], a[2], b[3], b[0]] {
            XCTAssertTrue(try replay.receive(packet).isEmpty)
        }
        XCTAssertThrowsError(try replay.receive(changed)) { XCTAssertEqual($0 as? CoreError, .conflict) }
        XCTAssertThrowsError(try replay.receive(c[0])) { XCTAssertEqual($0 as? CoreError, .conflict) }
        XCTAssertEqual(try replay.receive(b[2]), [.store(scope, 1)])
        // A trailing duplicate arrives after publication. Completing its second
        // group replays the same identity without adding a second ledger row.
        XCTAssertTrue(try replay.receive(b[2]).isEmpty)
        XCTAssertTrue(try replay.receive(a[3]).isEmpty)
        XCTAssertEqual(try replay.receive(a[1]), [.store(scope, 0)])
        XCTAssertEqual(try [b[0], b[3], b[1]].flatMap { try replay.receive($0) }, [.store(scope, 1)])
        XCTAssertEqual(try verifiedHashes(archive, scope: scope), [0: SHA256.hex(synthetic(0)), 1: SHA256.hex(synthetic(1))])
        assertBoundary(archive, scope: scope, oldest: 0, newest: 2, through: 1, blockedBy: .missing(2))
    }

    func testNotificationReplayKeepsTheBoundaryBehindGapsAndUnsafePages() throws {
        let sandbox = try makeReplaySandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let archive = try openReplayArchive(in: sandbox)
        defer { archive.close() }
        let scope = try makeScope()
        let expected = Set(UInt32(1)...6)
        var replay = NotificationReplay(archive: archive, device: device, day: day, expected: expected, excluded: [0])
        let multipart = notifications(synthetic(6), message: 6, count: 3)
        let empty = storageBuffer(3, page: Data())
        let corrupt = storageBuffer(4, page: Data([0x80]))
        // pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f, proto/flash_page.proto:59-64.
        let diagnostic = storageBuffer(5, page: Wire.integer(1, 1_767_225_600_000))

        XCTAssertEqual(try replay.receive(notifications(synthetic(0), message: 0)[0]), [.discarded(0)])
        XCTAssertThrowsError(try replay.receive(notifications(synthetic(7), message: 7)[0])) {
            XCTAssertEqual($0 as? CoreError, .invalidScope)
        }
        for fragment in [multipart[1], multipart[1], multipart[0]] {
            XCTAssertTrue(try replay.receive(fragment).isEmpty)
        }
        XCTAssertTrue(archive.entries.isEmpty)
        XCTAssertEqual(try replay.receive(multipart[2]), [.store(scope, 6)])
        let first = notifications(synthetic(1), message: 1)[0]
        for packet in [first, first, notifications(empty, message: 3)[0], notifications(corrupt, message: 4)[0],
                       notifications(diagnostic, message: 5)[0]] {
            _ = try replay.receive(packet)
        }

        assertBoundary(archive, scope: scope, oldest: 0, newest: 6, through: nil, blockedBy: .missing(0))
        assertBoundary(archive, scope: scope, oldest: 1, newest: 6, through: 1, blockedBy: .missing(2))
        _ = try replay.receive(notifications(synthetic(2), message: 2)[0])
        assertBoundary(archive, scope: scope, oldest: 1, newest: 6, through: 2, blockedBy: .unsafePage(3, .malformed))
        assertBoundary(archive, scope: scope, oldest: 4, newest: 6, through: nil, blockedBy: .unsafePage(4, .malformed))
        assertBoundary(archive, scope: scope, oldest: 5, newest: 6, through: nil, blockedBy: .unsafePage(5, .noAudio))

        let buffers = [synthetic(1), synthetic(2), empty, corrupt, diagnostic, synthetic(6)]
        let hashes = Dictionary(uniqueKeysWithValues: zip(expected.sorted(), buffers.map(SHA256.hex)))
        XCTAssertEqual(try verifiedHashes(archive, scope: scope), hashes)
        archive.close()
        let reopened = try openReplayArchive(in: sandbox)
        XCTAssertEqual(try verifiedHashes(reopened, scope: scope), hashes)
        assertBoundary(reopened, scope: scope, oldest: 1, newest: 6, through: 2, blockedBy: .unsafePage(3, .malformed))
    }

    #if os(Linux)
    func testCrashChild() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["PENDANT_REPLAY_SANDBOX"],
              let number = environment["PENDANT_REPLAY_FAULT"].flatMap(Int.init) else { return }
        let sandbox = URL(fileURLWithPath: path, isDirectory: true)
        let fault = try XCTUnwrap(ReplayFault.allCases.indices.contains(number) ? ReplayFault.allCases[number] : nil)
        let index = environment["PENDANT_REPLAY_INDEX"].flatMap(UInt32.init) ?? 1
        let session = environment["PENDANT_REPLAY_SESSION"].flatMap(UInt32.init) ?? 7
        let captureDay = environment["PENDANT_REPLAY_DAY"] ?? day
        let timestamp = environment["PENDANT_REPLAY_TIMESTAMP"].flatMap(UInt64.init) ?? 1_750_000_000_000
        func crash(at stage: ReplayFault) {
            if stage == fault { _ = kill(getpid(), SIGKILL) }
        }

        var rawCopiesStarted = 0
        let local = LocalFiles(protection: .completeUnlessOpen) { stage in
            switch stage {
            case .ledgerWritten, .ledgerSynced: crash(at: .ledger(stage))
            default:
                if stage == .pageWritten { rawCopiesStarted += 1 }
                crash(at: rawCopiesStarted == 1 ? .primary(stage) : .backup(stage))
            }
        }
        let files = TestFiles(base: local)
        let archive = try openReplayArchive(in: sandbox, local: local, files: files)
        if environment["PENDANT_REPLAY_PREFIX"] == "1" {
            // This process owns the active writer from the first row until SIGKILL.
            let scope = try makeScope()
            for prior in 0..<index {
                try archive.capture(storageBuffer: synthetic(prior), scope: scope, index: prior, day: day)
            }
        }
        if fault == .tornAppend {
            files.interceptAppend = { row, handle in
                try handle.write(contentsOf: row.prefix(row.count / 2))
                crash(at: .tornAppend)
            }
        }
        // DurableFiles exposes the edges of route and lookup writes. LocalFiles has
        // no mid-write or mid-rename hook for ledger/locations or ledger/index.
        files.fail = { operation, url in
            if operation == "write", url.pathExtension == "path" { crash(at: .beforeRoute) }
            if operation == "write", url.path.contains("/ledger/index/") { crash(at: .beforeIndex) }
        }
        files.after = { operation, url in
            if operation == "write", url.pathExtension == "path" { crash(at: .afterRoute) }
            if operation == "write", url.path.contains("/ledger/index/") { crash(at: .afterIndex) }
        }
        var replay = NotificationReplay(archive: archive, device: device, day: captureDay, expected: [index])
        for packet in notifications(synthetic(index, session: session, timestamp: timestamp), message: UInt64(index), count: 8).reversed() {
            _ = try replay.receive(packet, stage: crash)
        }
        try exportReplay(archive, to: sandbox.appendingPathComponent("export"), report: Data("{}".utf8), stage: {
            crash(at: .export($0))
        })
        XCTFail("Crash hook did not fire at \(fault)")
    }

    func testKilledWriterRecoversLargeUnsealedSegmentAndPreservesTornAppend() throws {
        let sandbox = try makeReplaySandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let index: UInt32 = 1_100
        try killReplayWriter(in: sandbox, at: .tornAppend, index: index, writePrefix: true)
        let ledger = sandbox.appendingPathComponent("primary/ledger")
        let logs = try FileManager.default.contentsOfDirectory(at: ledger, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "jsonl" }
        XCTAssertEqual(logs.count, 1)
        let log = try XCTUnwrap(logs.first)
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.appendingPathExtension("sealed").path))
        let bytes = try Data(contentsOf: log)
        XCTAssertEqual(bytes.filter { $0 == 10 }.count, Int(index))
        let torn = Data(bytes.suffix(from: try XCTUnwrap(bytes.lastIndex(of: 10)) + 1))
        XCTAssertTrue(torn.starts(with: Data("{".utf8)))
        let scope = try makeScope()
        for attempt in 0..<2 {
            let archive = try openReplayArchive(in: sandbox)
            let evidence = archive.root.appendingPathComponent("recovery/ledger/\(log.lastPathComponent).torn")
            XCTAssertEqual(try Data(contentsOf: evidence), torn)
            if attempt == 0 {
                assertBoundary(archive, scope: scope, oldest: 0, newest: index,
                               through: index - 1, blockedBy: .missing(index))
                try archive.capture(storageBuffer: synthetic(index), scope: scope, index: index, day: day)
            }
            XCTAssertEqual(archive.reverifyBoundary(scope: scope, oldest: 0, newest: index).token?.upTo, index)
            archive.close()
        }
    }

    func testCaptureAndFixtureExportCrashesReopenWithoutAdvancingPastUnverifiedPages() throws {
        let parent = try makeReplaySandbox()
        defer { try? FileManager.default.removeItem(at: parent) }
        let scope = try makeScope()
        let originals = [0: synthetic(0), 1: synthetic(1), 3: synthetic(3)] as [UInt32: Data]
        let expected = originals.mapValues(SHA256.hex)
        let report = Data("{}".utf8)

        for (number, fault) in ReplayFault.allCases.enumerated() {
            let sandbox = parent.appendingPathComponent(String(number))
            let backup = sandbox.appendingPathComponent("backup")
            let published = sandbox.appendingPathComponent("export")
            try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
            let seed = try openReplayArchive(in: sandbox)
            try replayPages([0, 3], into: seed, originals: originals)
            seed.close()

            try killReplayWriter(in: sandbox, at: fault)

            let reopened = try openReplayArchive(in: sandbox)
            XCTAssertEqual(reopened.state, .ready, "\(fault)")
            let path = "raw/\(day)/\(scope.directoryName)/1.page"
            try assertRawEvidence(in: reopened.root, path: path, at: fault.placements.primary,
                                  pendingIn: reopened.root.appendingPathComponent("recovery/pending"), fault: fault)
            // The separately supplied backup is never swept by the primary's recovery.
            try assertRawEvidence(in: backup, path: path, at: fault.placements.backup,
                                  pendingIn: backup.appendingPathComponent(path).deletingLastPathComponent(), fault: fault)
            XCTAssertEqual(try verifiedHashes(reopened, scope: scope),
                           fault.recoversLedgerRow ? expected : expected.filter { $0.key != 1 }, "\(fault)")
            assertBoundary(reopened, scope: scope, oldest: 0, newest: 3, through: fault.recoversLedgerRow ? 1 : 0,
                           blockedBy: .missing(fault.recoversLedgerRow ? 2 : 1), context: "\(fault)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: reopened.root.appendingPathComponent(".fault").path))
            XCTAssertEqual(FileManager.default.fileExists(atPath: published.path), fault == .export(.published), "\(fault)")
            try assertStagedExport(in: sandbox, at: fault)

            try replayPages([3, 1, 0, 1], into: reopened, originals: originals)
            let firstHashes = try verifiedHashes(reopened, scope: scope)
            XCTAssertEqual(firstHashes, expected, "\(fault)")
            assertBoundary(reopened, scope: scope, oldest: 0, newest: 3, through: 1, blockedBy: .missing(2))
            let firstExport = sandbox.appendingPathComponent("first-retry")
            try exportReplay(reopened, to: firstExport, report: report)
            reopened.close()

            let second = try openReplayArchive(in: sandbox)
            try replayPages([0, 1, 3], into: second, originals: originals)
            XCTAssertEqual(try verifiedHashes(second, scope: scope), firstHashes, "\(fault)")
            assertBoundary(second, scope: scope, oldest: 0, newest: 3, through: 1, blockedBy: .missing(2))
            let secondExport = sandbox.appendingPathComponent("second-retry")
            try exportReplay(second, to: secondExport, report: report)
            XCTAssertEqual(try exportContents(secondExport), try exportContents(firstExport), "\(fault)")
            if fault == .export(.published) {
                XCTAssertEqual(try exportContents(published), try exportContents(firstExport), "\(fault)")
            }
            second.close()
        }
    }

    private func assertRawEvidence(in root: URL, path: String, at placement: ReplayFault.Placement,
                                   pendingIn folder: URL, fault: ReplayFault) throws {
        let raw = root.appendingPathComponent(path)
        if placement == .published {
            XCTAssertEqual(try Data(contentsOf: raw), synthetic(1), "\(fault)")
        } else {
            XCTAssertFalse(FileManager.default.fileExists(atPath: raw.path), "\(fault)")
        }
        if placement == .pending {
            let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            let pending = files.filter { $0.lastPathComponent.contains(".pending-") }
            XCTAssertEqual(try pending.map { try Data(contentsOf: $0) }, [synthetic(1)], "\(fault)")
        }
    }

    private func assertStagedExport(in sandbox: URL, at fault: ReplayFault) throws {
        let staging = try FileManager.default.contentsOfDirectory(at: sandbox, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(".replay-export-") }
        if case let .export(stage) = fault, stage != .published {
            XCTAssertEqual(staging.count, 1, "\(fault)")
            let contents = try exportContents(XCTUnwrap(staging.first))
            XCTAssertEqual(contents.keys.filter { $0.hasSuffix(".page") }.count, stage == .pageCopied ? 1 : 3)
            XCTAssertEqual(contents["raw-manifest.json"] != nil, stage != .pageCopied)
            XCTAssertEqual(contents["report.json"] != nil, stage == .reportWritten)
        } else {
            XCTAssertTrue(staging.isEmpty, "\(fault)")
        }
    }

    private func replayPages(_ pages: [UInt32], into archive: Archive, originals: [UInt32: Data]) throws {
        var replay = NotificationReplay(archive: archive, device: device, day: day, expected: Set(originals.keys))
        for index in pages {
            for packet in notifications(try XCTUnwrap(originals[index]), message: UInt64(index), count: 3).reversed() {
                _ = try replay.receive(packet)
            }
        }
    }

    private func exportContents(_ root: URL) throws -> [String: Data] {
        let files = try XCTUnwrap(FileManager.default.enumerator(atPath: root.path))
        var contents: [String: Data] = [:]
        for case let relative as String in files {
            let url = root.appendingPathComponent(relative)
            if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                contents[relative] = try Data(contentsOf: url)
            }
        }
        return contents
    }
    #endif

    private func makeScope() throws -> PageScope {
        try PageScope(device: device, session: 7, epoch: "trial")
    }

    private func assertBoundary(_ archive: Archive, scope: PageScope, oldest: UInt32, newest: UInt32,
                                through: UInt32?, blockedBy: AckBoundary.Block, context: String = "",
                                file: StaticString = #filePath, line: UInt = #line) {
        let result = archive.reverifyBoundary(scope: scope, oldest: oldest, newest: newest)
        XCTAssertEqual(result.verifiedThrough, through, context, file: file, line: line)
        XCTAssertEqual(result.token?.upTo, through, context, file: file, line: line)
        XCTAssertEqual(result.blockedBy, blockedBy, context, file: file, line: line)
    }

    private func verifiedHashes(_ archive: Archive, scope: PageScope) throws -> [UInt32: String] {
        var hashes: [UInt32: String] = [:]
        let backup = try XCTUnwrap(archive.backupRoot)
        try archive.forEachEntry { entry in
            let primaryBytes = try Data(contentsOf: archive.root.appendingPathComponent(entry.rawPath))
            XCTAssertEqual(try Data(contentsOf: backup.appendingPathComponent(entry.rawPath)), primaryBytes)
            XCTAssertEqual(entry.scope, scope)
            XCTAssertTrue(entry.verified && entry.backupVerified)
            XCTAssertEqual(entry.sha256, SHA256.hex(primaryBytes))
            XCTAssertNil(hashes.updateValue(entry.sha256, forKey: entry.index), "Duplicate ledger row")
        }
        return hashes
    }

    private func storageBuffer(_ index: UInt32, page: Data) -> Data {
        // pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f, proto/server.proto:268-276.
        Wire.integer(2, 7) + Wire.integer(5, UInt64(index)) + Wire.bytes(6, page)
    }
}

func makeReplaySandbox(in parent: URL = FileManager.default.temporaryDirectory) throws -> URL {
    let sandbox = parent.resolvingSymlinksInPath()
        .appendingPathComponent("pendant-replay-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: false)
    return sandbox
}

func openReplayArchive(in sandbox: URL, local: LocalFiles = LocalFiles(protection: .completeUnlessOpen),
                       files: (any DurableFiles)? = nil) throws -> Archive {
    let backup = sandbox.appendingPathComponent("backup")
    try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
    // Exercise boundary arithmetic with structurally valid synthetic audio. Production
    // remains decode-blocked and cannot turn any of these tokens into a command.
    return try Archive(root: sandbox.appendingPathComponent("primary"), backupRoot: backup, local: local, files: files,
                       decodeVerified: { _, page in page.classification == .audio })
}

#if os(Linux)
func killReplayWriter(in sandbox: URL, at fault: ReplayFault, index: UInt32 = 1, session: UInt32 = 7,
                      day: String = "2026-01-01", timestamp: UInt64 = 1_750_000_000_000,
                      writePrefix: Bool = false) throws {
    let child = Process()
    child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    child.arguments = ["PendantCoreTests.CaptureFaultReplayTests/testCrashChild"]
    child.environment = [
        "PENDANT_REPLAY_SANDBOX": sandbox.path,
        "PENDANT_REPLAY_FAULT": String(try XCTUnwrap(ReplayFault.allCases.firstIndex(of: fault))),
        "PENDANT_REPLAY_INDEX": String(index), "PENDANT_REPLAY_SESSION": String(session),
        "PENDANT_REPLAY_DAY": day, "PENDANT_REPLAY_TIMESTAMP": String(timestamp),
        "PENDANT_REPLAY_PREFIX": writePrefix ? "1" : "0",
    ]
    child.standardOutput = FileHandle.nullDevice
    try child.run()
    child.waitUntilExit()
    XCTAssertEqual(child.terminationReason, .uncaughtSignal, "\(fault)")
    XCTAssertEqual(child.terminationStatus, SIGKILL, "\(fault)")
}
#endif

func notifications(_ buffer: Data, message: UInt64, count: Int = 1) -> [Data] {
    // Omi@fab07e226686d94f8ae506f5f83c64de947f53b6 app/ios/Runner/Limitless/LimitlessProtocol.swift:183-210.
    let payload = Wire.bytes(2, buffer)
    // pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f src/pendant_client/ble.py:14-25.
    return (0..<count).map { sequence in
        let part = Data(payload[(sequence * payload.count / count)..<((sequence + 1) * payload.count / count)])
        return Wire.integer(1, message) + Wire.integer(2, UInt64(sequence))
            + Wire.integer(3, UInt64(count)) + Wire.bytes(4, part)
    }
}

enum ReplayRoute: Equatable {
    case discarded(UInt32), store(PageScope, UInt32), evidence(UInt32)
}

struct NotificationReplay {
    var assembler = FragmentReassembler(allowUnindexedSingle: true)
    var archive: Archive
    let device: String
    var day: String
    let expected: Set<UInt32>
    var excluded: Set<UInt32> = []

    mutating func receive(_ notification: Data, stage: (ReplayFault) -> Void = { _ in }) throws -> [ReplayRoute] {
        guard let payload = try assembler.receive(notification) else {
            stage(.fragmentBuffered)
            return []
        }
        stage(.received)
        return try FlashPage.storageBuffers(in: payload).map { buffer in
            let index = try FlashPage.trialIndex(of: buffer)
            if excluded.contains(index) {
                guard !expected.contains(index) else { throw CoreError.conflict }
                return .discarded(index)
            }
            guard expected.contains(index) else { throw CoreError.invalidScope }
            let session: UInt32
            do { session = try FlashPage.trialSession(of: buffer) }
            catch {
                try archive.preserveUnverifiedCapture(buffer, index: index, conflictingReplay: false)
                return .evidence(index)
            }
            let scope = try PageScope(device: device, session: session, epoch: "trial")
            try archive.capture(storageBuffer: buffer, scope: scope, index: index, day: day)
            stage(.committed)
            return .store(scope, index)
        }
    }
}

enum ReplayFault: Equatable, CaseIterable {
    case beforeRoute, afterRoute, beforeIndex, afterIndex, tornAppend
    case fragmentBuffered, received, primary(LocalFiles.Stage), backup(LocalFiles.Stage)
    case ledger(LocalFiles.Stage), committed, export(ReplayExportStage)

    static let allCases: [Self] = {
        let rawStages = LocalFiles.Stage.allCases.filter { $0 != .ledgerWritten && $0 != .ledgerSynced }
        return [.fragmentBuffered, .received, .beforeRoute, .afterRoute] + rawStages.map(Self.primary) + rawStages.map(Self.backup)
            + [.tornAppend, .ledger(.ledgerWritten), .ledger(.ledgerSynced), .beforeIndex, .afterIndex, .committed]
            + ReplayExportStage.allCases.map(Self.export)
    }()

    var recoversLedgerRow: Bool {
        // A complete appended row can be synced and published by recovery even when
        // the process died before it published the lookup. Raw and backup preceded it.
        switch self {
        case .ledger, .beforeIndex, .afterIndex, .committed, .export: true
        default: false
        }
    }

    enum Placement { case absent, pending, published }

    var placements: (primary: Placement, backup: Placement) {
        switch self {
        case .fragmentBuffered, .received, .beforeRoute, .afterRoute: (.absent, .absent)
        case .primary(let stage): (Self.placement(at: stage), .absent)
        case .backup(let stage): (.published, Self.placement(at: stage))
        case .ledger, .beforeIndex, .afterIndex, .tornAppend, .committed, .export: (.published, .published)
        }
    }

    private static func placement(at stage: LocalFiles.Stage) -> Placement {
        switch stage {
        case .pageWritten: .pending
        case .pageRenamed, .ledgerWritten, .ledgerSynced: .published
        }
    }
}
