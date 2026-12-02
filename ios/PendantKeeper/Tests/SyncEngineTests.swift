import Foundation
import PendantCore
import XCTest
@testable import PendantKeeper

// Synthetic protobuf shapes only. No recordings: page payloads carry a timestamp and nothing else.

@MainActor
private final class FakeRadio: KeeperRadio {
    var event: ((KeeperRadioEvent) -> Void)?
    private(set) var commands: [KeeperCommand] = []
    private(set) var lookups: [UUID?] = []
    private(set) var connects: [UUID] = []
    private(set) var connected = false
    var beforeWrite: ((KeeperCommand) -> Void)?

    func find(previous: UUID?) { lookups.append(previous) }
    func connect(_ id: UUID) { connects.append(id) }
    func write(_ command: KeeperCommand) throws -> UInt32 {
        guard connected else { throw CoreError.conflict }
        beforeWrite?(command)
        commands.append(command)
        return UInt32(commands.count)
    }
    func disconnect() {
        connected = false
        event?(.disconnected)
    }
    func ready() {
        connected = true
        event?(.ready)
    }
    func send(_ e: KeeperRadioEvent) { event?(e) }
    /// Simulates the link dropping without a disconnect request from the app.
    func drop() {
        connected = false
        event?(.disconnected)
    }
}

@MainActor
private final class ManualScheduler: SyncScheduler {
    final class Timer: SyncTimer {
        let seconds: Double
        let action: @MainActor () -> Void
        var cancelled = false
        init(seconds: Double, action: @escaping @MainActor () -> Void) { self.seconds = seconds; self.action = action }
        func cancel() { cancelled = true }
    }
    private(set) var timers: [Timer] = []
    var live: Timer? { timers.last(where: { !$0.cancelled }) }

    func after(_ seconds: Double, _ action: @escaping @MainActor () -> Void) -> any SyncTimer {
        let timer = Timer(seconds: seconds, action: action)
        timers.append(timer)
        return timer
    }

    func fire(file: StaticString = #filePath, line: UInt = #line) {
        guard let timer = live else { return XCTFail("No timer armed", file: file, line: line) }
        timer.cancelled = true
        timer.action()
    }
}

private final class Clock: @unchecked Sendable {
    var date = Date(timeIntervalSince1970: 1_796_083_200) // 2026-12-01
}

@MainActor
private final class Consumer: ArchiveConsumer {
    var calls = 0
    func archiveDidChange(archive: KeeperArchive) { calls += 1 }
}

@MainActor
private struct Harness {
    let root: URL
    let radio = FakeRadio()
    let scheduler = ManualScheduler()
    let clock = Clock()
    let engine: SyncEngine

    init(root: URL? = nil) throws {
        let base = root ?? FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "PendantKeeper-" + UUID().uuidString)
        self.root = base
        let clock = self.clock
        let library = try KeeperArchive(root: base.appending(path: "Support/Archive"), protectedDataAvailable: true,
                                        now: { clock.date })
        engine = SyncEngine(radio: self.radio, store: SyncJournalStore(directory: base.appending(path: "Support"), now: { clock.date }),
                            library: library, scheduler: scheduler, now: { clock.date })
    }

    var documents: URL { root.appending(path: "Documents") }
    var archiveRoot: URL { root.appending(path: "Support/Archive") }

    func close() { engine.library?.archive.close() }
}

private let device = UUID(uuidString: "6F1C2A90-1D7B-4C1E-9E55-3B7A2C9D0E11")!

// MARK: - Protobuf builders (pendant-cli server.proto shapes, synthetic values)

private func varint(_ value: UInt64) -> Data {
    var v = value
    var out = Data()
    repeat {
        let byte = UInt8(v & 0x7f)
        v >>= 7
        out.append(byte | (v == 0 ? 0 : 0x80))
    } while v != 0
    return out
}
private func scalar(_ field: UInt64, _ value: UInt64) -> Data { varint(field << 3) + varint(value) }
private func message(_ field: UInt64, _ value: Data) -> Data { varint(field << 3 | 2) + varint(UInt64(value.count)) + value }

private func status(oldest: UInt32, newest: UInt32, request: UInt32?, mode: UInt64? = 0, hasAllFields: Bool? = true) -> Data {
    let storage = scalar(1, UInt64(oldest)) + scalar(2, UInt64(newest)) + scalar(3, 3) + scalar(4, 1_000) + scalar(5, 100_000)
    var content = message(5, storage)
    if let mode { content += scalar(6, mode) }
    if let hasAllFields { content += scalar(8, hasAllFields ? 1 : 0) }
    return message(5, content) + (request.map { message(6, scalar(1, UInt64($0))) } ?? Data())
}

private func offStatus(request: UInt32, mode: UInt64 = 0) -> Data {
    message(5, scalar(6, mode)) + message(6, scalar(1, UInt64(request)))
}

private func page(_ index: UInt32, stamp: UInt64? = nil) -> Data {
    scalar(2, 3) + scalar(5, UInt64(index)) + message(6, scalar(1, stamp ?? 1_767_225_600_000 + UInt64(index) * 1_400))
}

private func notification(_ pages: [Data]) -> Data {
    pages.reduce(into: Data()) { $0 += message(2, $1) }
}

// MARK: - Flow helpers

@MainActor
private func startSync(_ h: Harness, oldest: UInt32, newest: UInt32, file: StaticString = #filePath, line: UInt = #line) {
    h.engine.syncNow()
    if h.engine.phase == .choosing {
        h.radio.send(.found(device, "Test Pendant"))
        h.engine.choose(device)
    } else {
        XCTAssertEqual(h.engine.phase, .finding, file: file, line: line)
        XCTAssertEqual(h.radio.lookups.last, device, file: file, line: line)
        h.radio.send(.found(device, "Test Pendant"))
    }
    XCTAssertEqual(h.engine.phase, .connecting, file: file, line: line)
    h.radio.ready()
    XCTAssertEqual(h.radio.commands.last, .status, file: file, line: line)
    h.radio.send(.payload(status(oldest: oldest, newest: newest, request: UInt32(h.radio.commands.count))))
    XCTAssertEqual(h.engine.phase, .receiving, file: file, line: line)
    XCTAssertEqual(h.radio.commands.last, .startBatch, file: file, line: line)
}

@MainActor
private func deliver(_ h: Harness, _ indices: [UInt32], perNotification: Int = 4, override: [UInt32: Data] = [:]) {
    var batch: [Data] = []
    for index in indices {
        batch.append(override[index] ?? page(index))
        if batch.count == perNotification {
            h.radio.send(.payload(notification(batch)))
            batch = []
        }
    }
    if !batch.isEmpty { h.radio.send(.payload(notification(batch))) }
}

@MainActor
private func confirmStop(_ h: Harness, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(h.radio.commands.last, .stopBatch, file: file, line: line)
    h.radio.send(.wrote(.stopBatch))
    XCTAssertEqual(h.radio.commands.last, .status, file: file, line: line)
    h.radio.send(.payload(offStatus(request: UInt32(h.radio.commands.count))))
}

final class SyncEngineTests: XCTestCase {
    @MainActor
    func testFullWindowIsCapturedThenStoppedWithCorrelatedOff() throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let consumer = Consumer()
        h.engine.library?.addConsumer(consumer)
        h.radio.beforeWrite = { [weak engine = h.engine] command in
            guard command == .startBatch, let engine else { return }
            XCTAssertTrue(FileManager.default.fileExists(atPath: engine.journalURL.path))
            let saved = try? SyncJournalStore(directory: engine.journalURL.deletingLastPathComponent()).load()
            XCTAssertEqual(saved?.active?.window?.oldest, 100)
            XCTAssertEqual(saved?.active?.batchMayBeActive, true)
        }
        startSync(h, oldest: 100, newest: 349)
        XCTAssertEqual(h.engine.journal.active?.window?.oldest, 100)
        XCTAssertEqual(h.engine.journal.active?.batchMayBeActive, true)
        deliver(h, Array(100...348))
        XCTAssertEqual(h.engine.phase, .receiving)
        XCTAssertEqual(h.engine.progress?.received, 249)
        deliver(h, [349])
        XCTAssertEqual(h.engine.phase, .stopping)
        // An OFF reply that echoes a different request cannot clear the gate.
        h.radio.send(.wrote(.stopBatch))
        h.radio.send(.payload(offStatus(request: 1)))
        XCTAssertEqual(h.engine.phase, .stopping)
        XCTAssertEqual(h.engine.journal.active?.batchMayBeActive, true)
        h.radio.send(.payload(offStatus(request: UInt32(h.radio.commands.count))))
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(h.radio.commands, [.status, .startBatch, .stopBatch, .status])
        XCTAssertNil(h.engine.journal.active)
        let outcome = try XCTUnwrap(h.engine.lastOutcome)
        XCTAssertEqual(outcome.result, .complete)
        XCTAssertEqual(outcome.newPages, 250)
        XCTAssertEqual(outcome.missing, 0)
        XCTAssertFalse(h.engine.recoveryNeeded)
        XCTAssertEqual(h.engine.summary.pages, 250)
        XCTAssertEqual(consumer.calls, 1)
        let entries = try XCTUnwrap(h.engine.library?.archive.entries)
        XCTAssertEqual(Set(entries.map(\.index)), Set(100...349))
        for entry in entries.prefix(5) {
            XCTAssertEqual(try Data(contentsOf: h.archiveRoot.appending(path: entry.rawPath)), page(entry.index))
        }
    }

    @MainActor
    func testNewestPageCannotEndBatchBeforeOlderPagesArrive() throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 10, newest: 12)
        let firstPageTimer = h.scheduler.live
        let missingSession = scalar(5, 12)
        deliver(h, [13, 12], override: [12: missingSession])
        XCTAssertEqual(h.engine.progress?.received, 0)
        XCTAssertTrue(h.scheduler.live === firstPageTimer)
        deliver(h, [12])
        XCTAssertEqual(h.engine.phase, .receiving)
        XCTAssertEqual(h.engine.progress?.received, 1)
        let stallTimer = h.scheduler.live
        deliver(h, [12, 13])
        XCTAssertTrue(h.scheduler.live === stallTimer)
        h.clock.date += 2
        deliver(h, [10])
        XCTAssertEqual(h.engine.progress?.remainingSeconds, 2)
        deliver(h, [11])
        confirmStop(h)
        XCTAssertEqual(h.engine.lastOutcome?.result, .complete)
        XCTAssertEqual(h.engine.lastOutcome?.unverified, 1)
        XCTAssertEqual(h.engine.summary.pages, 4)
    }

    @MainActor
    func testReplayIsSkippedAndMismatchedReplayIsPreservedNotOverwritten() throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 0, newest: 9)
        deliver(h, Array(0...9))
        confirmStop(h)
        XCTAssertEqual(h.engine.lastOutcome?.result, .complete)

        let altered = page(5, stamp: 1_767_225_600_000 + 99)
        startSync(h, oldest: 0, newest: 12)
        deliver(h, Array(0...12), override: [5: altered])
        confirmStop(h)
        let outcome = try XCTUnwrap(h.engine.lastOutcome)
        XCTAssertEqual(outcome.result, .complete)
        XCTAssertEqual(outcome.replayed, 9)
        XCTAssertEqual(outcome.conflicts, 1)
        XCTAssertEqual(outcome.newPages, 3)
        XCTAssertEqual(h.engine.library?.state, .ready)
        let conflicts = try FileManager.default.contentsOfDirectory(at: h.archiveRoot.appending(path: "conflicts"),
                                                                     includingPropertiesForKeys: nil)
        XCTAssertEqual(conflicts.count, 1)
        XCTAssertEqual(try Data(contentsOf: conflicts[0]), altered)
        let original = try XCTUnwrap(h.engine.library?.archive.entries.first { $0.index == 5 })
        XCTAssertEqual(try Data(contentsOf: h.archiveRoot.appending(path: original.rawPath)), page(5))
        XCTAssertEqual(h.engine.summary.conflictFiles, 1)
        XCTAssertEqual(h.engine.summary.pages, 13)
    }

    @MainActor
    func testKilledMidBatchRequiresCorrelatedStopOnFreshConnectionBeforeNextSync() throws {
        let first = try Harness()
        defer { try? FileManager.default.removeItem(at: first.root) }
        startSync(first, oldest: 0, newest: 19)
        deliver(first, Array(0...4))
        first.close() // The process is killed: no stop, no journal update.

        let h = try Harness(root: first.root)
        defer { h.close() }
        XCTAssertTrue(h.engine.recoveryNeeded)
        XCTAssertTrue(h.engine.message.contains("interrupted"))
        h.engine.syncNow()
        XCTAssertEqual(h.radio.lookups, [device])
        h.radio.send(.found(device, "Test Pendant"))
        h.radio.ready()
        XCTAssertEqual(h.radio.commands, [.stopBatch])
        h.radio.send(.payload(offStatus(request: 99)))
        h.radio.send(.wrote(.stopBatch))
        XCTAssertEqual(h.radio.commands, [.stopBatch, .status])
        h.radio.send(.payload(offStatus(request: 1)))
        h.radio.send(.payload(offStatus(request: 2, mode: 1)))
        h.radio.send(.payload(status(oldest: 0, newest: 19, request: 2, mode: 1)))
        XCTAssertEqual(h.engine.journal.active?.batchMayBeActive, true)
        XCTAssertEqual(h.engine.phase, .stoppingInterrupted)
        h.radio.send(.payload(offStatus(request: 2)))
        XCTAssertEqual(h.engine.journal.history.last?.result, .interrupted)
        XCTAssertEqual(h.engine.journal.events.filter { $0.action == .correlatedStopStatus }.last?.requestID, 2)
        XCTAssertEqual(h.engine.phase, .connecting)
        h.radio.ready()
        XCTAssertEqual(h.radio.commands.last, .status)
        h.radio.send(.payload(status(oldest: 0, newest: 19, request: UInt32(h.radio.commands.count))))
        XCTAssertEqual(h.radio.commands.last, .startBatch)
        deliver(h, Array(0...19))
        confirmStop(h)
        XCTAssertEqual(h.radio.commands, [.stopBatch, .status, .status, .startBatch, .stopBatch, .status])
        let outcome = try XCTUnwrap(h.engine.lastOutcome)
        XCTAssertEqual(outcome.result, .complete)
        XCTAssertEqual(outcome.replayed, 5)
        XCTAssertEqual(outcome.newPages, 15)
        XCTAssertFalse(h.engine.recoveryNeeded)
    }

    @MainActor
    func testLaunchStopsInterruptedBatchAutomatically() throws {
        let first = try Harness()
        defer { try? FileManager.default.removeItem(at: first.root) }
        startSync(first, oldest: 0, newest: 19)
        first.close()
        let h = try Harness(root: first.root)
        defer { h.close() }
        h.engine.launch()
        XCTAssertEqual(h.radio.lookups, [device])
        h.radio.send(.found(device, "Test Pendant"))
        h.radio.ready()
        confirmStop(h)
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertFalse(h.engine.recoveryNeeded)
        XCTAssertNil(h.engine.journal.active)
        XCTAssertTrue(h.engine.message.contains("You can sync now"))
        XCTAssertEqual(h.radio.commands, [.stopBatch, .status])
    }

    @MainActor
    func testStallStopsBatchCleanlyAndNextSyncResumes() throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 0, newest: 29)
        deliver(h, Array(0...9))
        XCTAssertEqual(h.scheduler.live?.seconds, h.engine.timing.stall)
        h.scheduler.fire()
        XCTAssertEqual(h.engine.phase, .stopping)
        confirmStop(h)
        XCTAssertEqual(h.engine.phase, .idle)
        var outcome = try XCTUnwrap(h.engine.lastOutcome)
        XCTAssertEqual(outcome.result, .incomplete)
        XCTAssertEqual(outcome.missing, 20)
        XCTAssertFalse(h.engine.recoveryNeeded)
        XCTAssertNil(h.engine.journal.active)

        startSync(h, oldest: 0, newest: 29)
        deliver(h, Array(0...29))
        confirmStop(h)
        outcome = try XCTUnwrap(h.engine.lastOutcome)
        XCTAssertEqual(outcome.result, .complete)
        XCTAssertEqual(outcome.replayed, 10)
        XCTAssertEqual(outcome.newPages, 20)
        XCTAssertEqual(h.engine.summary.pages, 30)
    }

    @MainActor
    func testNoFirstPageStopsTheBatch() throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 0, newest: 9)
        XCTAssertEqual(h.scheduler.live?.seconds, h.engine.timing.firstPage)
        h.scheduler.fire()
        confirmStop(h)
        XCTAssertEqual(h.engine.lastOutcome?.result, .incomplete)
        XCTAssertEqual(h.engine.lastOutcome?.missing, 10)
    }

    @MainActor
    func testStatusWithoutCorrelatedOffNeverStartsBatch() throws {
        let refused: [(String, (UInt32) -> Data)] = [
            ("downloads on", { status(oldest: 0, newest: 9, request: $0, mode: 1) }),
            ("wrong request", { status(oldest: 0, newest: 9, request: $0 + 7) }),
            ("no request", { _ in status(oldest: 0, newest: 9, request: nil) }),
            ("omitted mode, partial status", { status(oldest: 0, newest: 9, request: $0, mode: nil, hasAllFields: false) }),
            ("omitted mode, unknown completeness", { status(oldest: 0, newest: 9, request: $0, mode: nil, hasAllFields: nil) }),
        ]
        for (name, reply) in refused {
            let h = try Harness()
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            h.engine.syncNow()
            h.radio.send(.found(device, "Test Pendant"))
            h.engine.choose(device)
            h.radio.ready()
            h.radio.send(.payload(reply(UInt32(h.radio.commands.count))))
            XCTAssertEqual(h.engine.phase, .checkingStatus, name)
            h.scheduler.fire()
            XCTAssertEqual(h.engine.phase, .idle, name)
            XCTAssertEqual(h.radio.commands, [.status], name)
            XCTAssertNil(h.engine.journal.active, name)
            XCTAssertFalse(h.engine.recoveryNeeded, name)
            XCTAssertTrue(h.engine.message.contains("downloads are off"), name)
        }
        // Omitted OFF is accepted only with has_all_fields and a valid storage status.
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.syncNow()
        h.radio.send(.found(device, "Test Pendant"))
        h.engine.choose(device)
        h.radio.ready()
        h.radio.send(.payload(status(oldest: 0, newest: 9, request: 1, mode: nil, hasAllFields: true)))
        XCTAssertEqual(h.engine.phase, .receiving)
        XCTAssertEqual(h.radio.commands, [.status, .startBatch])
    }

    @MainActor
    func testDroppedConnectionMidBatchIsStoppedOnAFreshConnection() throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 0, newest: 19)
        deliver(h, Array(0...7))
        h.radio.drop()
        // The stop could not be written on the dead link, so Keeper reconnects and stops the batch.
        XCTAssertEqual(h.engine.phase, .finding)
        XCTAssertEqual(h.radio.lookups.last, device)
        XCTAssertTrue(h.engine.recoveryNeeded)
        h.radio.send(.found(device, "Test Pendant"))
        h.radio.ready()
        confirmStop(h)
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertFalse(h.engine.recoveryNeeded)
        XCTAssertEqual(h.engine.journal.history.last?.result, .interrupted)
        XCTAssertEqual(h.engine.summary.pages, 8)
    }

    @MainActor
    func testFailedAutomaticCleanupKeepsSyncBlockedWithClearMessage() throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 0, newest: 19)
        h.radio.drop()
        XCTAssertEqual(h.engine.phase, .finding)
        h.scheduler.fire() // The Pendant is out of range.
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertTrue(h.engine.recoveryNeeded)
        XCTAssertTrue(h.engine.message.contains("Stop interrupted sync"))
        XCTAssertEqual(h.engine.journal.active?.batchMayBeActive, true)
        let before = h.radio.commands.count
        h.engine.syncNow()
        h.radio.send(.found(device, "Test Pendant"))
        h.radio.ready()
        XCTAssertEqual(Array(h.radio.commands.dropFirst(before)), [.stopBatch])
    }

    @MainActor
    func testUnreadableJournalIsPreservedAndRequiresCleanup() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "PendantKeeper-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let support = root.appending(path: "Support")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let garbage = Data("{not json".utf8)
        try garbage.write(to: support.appending(path: "sync-journal.json"))
        let h = try Harness(root: root)
        defer { h.close() }
        XCTAssertTrue(h.engine.recoveryNeeded)
        let copies = try FileManager.default.contentsOfDirectory(atPath: support.path)
            .filter { $0.hasPrefix("sync-journal-unreadable-") }
        XCTAssertEqual(copies.count, 1)
        XCTAssertEqual(try Data(contentsOf: support.appending(path: copies[0])), garbage)
        h.engine.syncNow()
        XCTAssertEqual(h.engine.phase, .choosing)
        h.radio.send(.found(device, "Test Pendant"))
        h.engine.choose(device)
        h.radio.ready()
        XCTAssertEqual(h.radio.commands, [.stopBatch])
    }

    @MainActor
    func testUserStopDuringReceivingStopsCleanly() throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 0, newest: 99)
        deliver(h, Array(0...19))
        h.engine.cancel()
        confirmStop(h)
        XCTAssertEqual(h.engine.lastOutcome?.result, .incomplete)
        XCTAssertEqual(h.engine.lastOutcome?.missing, 80)
        XCTAssertFalse(h.engine.recoveryNeeded)
    }

    @MainActor
    func testExportIsVerifiableByManifest() throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 0, newest: 9)
        deliver(h, Array(0...9))
        confirmStop(h)
        startSync(h, oldest: 0, newest: 9)
        deliver(h, Array(0...9), override: [3: page(3, stamp: 5)])
        confirmStop(h)
        h.engine.exportArchive(documents: h.documents)
        XCTAssertTrue(h.engine.exportMessage?.hasPrefix("Exported") == true, h.engine.exportMessage ?? "")
        let exports = h.documents.appending(path: "Exports")
        let folders = try FileManager.default.contentsOfDirectory(atPath: exports.path)
        XCTAssertEqual(folders.count, 1)
        let folder = exports.appending(path: folders[0]).resolvingSymlinksInPath()
        struct Manifest: Decodable { struct File: Decodable { let path: String; let sha256: String }; let files: [File] }
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: folder.appending(path: "export-manifest.json")))
        var present = Set<String>()
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey]))
        for case let url as URL in enumerator where (try url.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true {
            present.insert(String(url.resolvingSymlinksInPath().path.dropFirst(folder.path.count + 1)))
        }
        XCTAssertEqual(Set(manifest.files.map(\.path)).union(["export-manifest.json"]), present)
        for file in manifest.files {
            XCTAssertEqual(KeeperArchive.hash(try Data(contentsOf: folder.appending(path: file.path))), file.sha256, file.path)
        }
        XCTAssertEqual(manifest.files.filter { $0.path.hasPrefix("raw/") }.count, 10)
        XCTAssertEqual(manifest.files.filter { $0.path.hasPrefix("evidence/conflicts/") }.count, 1)
        let ledger = try String(contentsOf: folder.appending(path: "ledger/ledger.jsonl"), encoding: .utf8)
        XCTAssertEqual(ledger.split(separator: "\n").count, 10)
        let raw = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: folder.appending(path: "raw-manifest.json")))
        XCTAssertEqual(raw.files.count, 10)
        XCTAssertTrue(raw.files.allSatisfy { FileManager.default.fileExists(atPath: folder.appending(path: "raw/" + $0.path).path) })
        XCTAssertNoThrow(try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appending(path: "sync-journal.json"))))
        let staging = h.root.appending(path: "Support/ExportStaging").path
        XCTAssertTrue((try? FileManager.default.contentsOfDirectory(atPath: staging))?.isEmpty ?? true)
    }

    @MainActor
    func testChooseDifferentPendantIsBlockedWhileRecoveryIsPending() throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 0, newest: 9)
        h.radio.drop()
        h.scheduler.fire()
        XCTAssertTrue(h.engine.recoveryNeeded)
        let lookups = h.radio.lookups.count
        h.engine.chooseDifferentPendant()
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(h.radio.lookups.count, lookups)
    }
}

final class KeeperWriteBoundaryTests: XCTestCase {
    func testOnlyStatusAndNonRealtimeBatchStartStopAreTransmitted() throws {
        for index: UInt32 in [1, 77, 4_000_000] {
            for command in KeeperCommand.allCases {
                var sent: [Data] = []
                let packet = try command.packet(index: index)
                try KeeperWriteBoundary.send(packet, index: index) { sent.append($0) }
                XCTAssertEqual(sent, [packet])
            }
        }
        let index: UInt32 = 77
        let status = try KeeperCommand.status.packet(index: index)
        // A hand-built envelope carrying a field-7 command, the shape of the deletion message.
        let deletionShaped = scalar(1, 77) + scalar(2, 0) + scalar(3, 1)
            + message(4, message(7, scalar(1, 12)) + message(30, scalar(1, 77) + scalar(2, 0)))
        let refused: [Data] = [
            try CommandPolicy.setTime(milliseconds: 1_767_225_600_000).encode(messageIndex: index, requestID: UInt64(index)),
            try CommandPolicy.downloadPages(batch: false, realtime: true).encode(messageIndex: index, requestID: UInt64(index)),
            try KeeperCommand.status.packet(index: index + 1),
            status + Data([0]),
            status.dropLast(),
            deletionShaped,
            Data(),
            Data([0x08, 0x0f]),
        ]
        for packet in refused {
            var transmitted = false
            XCTAssertThrowsError(try KeeperWriteBoundary.send(packet, index: index) { _ in transmitted = true })
            XCTAssertFalse(transmitted)
        }
    }
}
