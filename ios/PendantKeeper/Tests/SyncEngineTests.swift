import Foundation
#if SWIFT_PACKAGE
@_spi(KeeperStorageFreeing) @testable import PendantCore
#else
import PendantCore
#endif
import XCTest
@testable import PendantKeeper

// Synthetic protobuf shapes only. No recordings: page payloads carry a timestamp and nothing else.

@MainActor
private final class FakeRadio: KeeperRadio {
    var event: ((KeeperRadioEvent) -> Void)?
    private(set) var generation: UUID?
    func beginGeneration(_ generation: UUID) { self.generation = generation }
    var storageWriter: ((AckBoundary.Token) throws -> Void)?
    func writeStorageFree(_ token: AckBoundary.Token) throws {
        guard connected, let storageWriter else { throw StorageFreeingError.wrongConnection }
        try storageWriter(token)
    }
    private(set) var commands: [KeeperCommand] = []
    private(set) var lookups: [UUID?] = []
    private(set) var connects: [UUID] = []
    private(set) var connected = false
    private(set) var connecting = false
    private(set) var cancellations = 0
    private(set) var retirements = 0
    var restored: (UUID, KeeperLinkState)?
    var restorationActions: [KeeperLinkAction] = []
    func restore(_ id: UUID, state: KeeperLinkState) {
        restored = (id, state)
        if let wanted = lookups.last, let fresh = freshLookups.last {
            adoptRestored(wanted: wanted, fresh: fresh)
        }
    }

    private func adoptRestored(wanted: UUID?, fresh: Bool) {
        guard let (id, state) = restored else { return }
        let action = KeeperLinkAction.decide(recorder: id, wanted: wanted, state: state, fresh: fresh)
        restorationActions.append(action)
        guard action != .ignore && action != .drain else { return }
        restored = nil
        send(.found(id, "Restored recorder"))
        if action == .adopt { ready() }
    }

    var poweredOn = true
    var delaysDisconnect = false
    var beforeWrite: ((KeeperCommand) -> Void)?

    var standing: UUID?
    var onConnection: ((UUID, KeeperStandbyLink) -> Void)?
    /// A settled Bluetooth problem, as the adapter reports it.
    var unavailable: String?
    private(set) var freshLookups: [Bool] = []
    /// The engine's answer to when a standing connect may start, which the adapter consults.
    private(set) var standingStart: () -> KeeperStandbyStart = { .now }
    /// The adapter left the standing connect down because a refusal came before its retry.
    private(set) var standingHeld = false
    /// Standing connects the adapter issued after a refusal, a power-on or a held re-arm, by system start delay.
    private(set) var standingConnects: [Double?] = []
    /// An attempt's search ended the adapter's standby, so the next arm is a new one.
    private var searchedSinceArm = false
    func standby(_ id: UUID?, start: @escaping () -> KeeperStandbyStart,
                 connected: @escaping (UUID, KeeperStandbyLink) -> Void) {
        let fresh = id != standing || searchedSinceArm
        searchedSinceArm = false
        standing = id
        standingStart = start
        onConnection = connected
        guard id != nil else { standingHeld = false; return }
        // A new arm runs the adapter's locate, which leaves a held connect down. Its first connect is not recorded.
        if fresh { standingHeld = start() == .held } else if standingHeld { locateStanding() }
    }
    /// The adapter's `.report`: the engine records the refusal in the callback. The adapter then reissues the
    /// connect with a start delay to the retry, or leaves it down.
    func refuseStanding(_ reason: String) {
        onConnection?(device, .failed(reason))
        guard standing == device else { return }
        if let wait = standingStart().reissueAfterRefusal { standingConnects.append(wait) } else { standingHeld = true }
    }
    /// Bluetooth powered back on, which runs the adapter's locate for the standing recorder.
    func poweredOnWhileStanding() { locateStanding() }
    private func locateStanding() {
        guard standing != nil else { return }
        standingHeld = standingStart() == .held
        if !standingHeld { standingConnects.append(standingStart().startDelay(nil)) }
    }
    func find(previous: UUID?, fresh: Bool) {
        lookups.append(previous)
        freshLookups.append(fresh)
        standingHeld = false
        searchedSinceArm = true
        adoptRestored(wanted: previous, fresh: fresh)
    }
    func connect(_ id: UUID) { connects.append(id); connecting = true }
    func write(_ command: KeeperCommand) throws -> UInt32 {
        guard connected else { throw CoreError.conflict }
        beforeWrite?(command)
        commands.append(command)
        return UInt32(commands.count)
    }
    func disconnect() {
        closeLink(poweredOn: poweredOn, connecting: connecting, connected: connected,
                  reason: poweredOn ? nil : "Bluetooth is off.", cancelRequest: {
            cancellations += 1
        }, clear: clear)
        if poweredOn && connected && !delaysDisconnect { drop() }
    }
    func retire() {
        retirements += 1
        standingHeld = false
        clear()
    }
    private func clear() {
        connecting = false
        connected = false
    }
    func ready() {
        link()
        event?(.ready)
    }
    /// The physical link without GATT readiness yet.
    func link() {
        connecting = false
        connected = true
        event?(.linked)
    }
    func send(_ e: KeeperRadioEvent) { event?(e) }
    /// Simulates the link dropping without a disconnect request from the app.
    func drop() {
        clear()
        event?(.disconnected(nil))
    }
}

@MainActor
private final class ManualScheduler: SyncScheduler {
    let clock = Clock()
    var now: Date { clock.date }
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

private struct TestFilePolicy: KeeperFilePolicy {
    var journalProtection: Data.WritingOptions { [] }
    func excludeFromBackup(_ directory: URL) throws {}
}

private struct LockedEvidencePolicy: KeeperFilePolicy {
    let writing: XCTestExpectation
    let resume: DispatchSemaphore
    var journalProtection: Data.WritingOptions { [] }
    func excludeFromBackup(_ directory: URL) throws {
        guard directory.lastPathComponent == "unverified" else { return }
        writing.fulfill()
        _ = resume.wait(timeout: .now() + 10)
        throw CocoaError(.fileWriteNoPermission)
    }
}

@MainActor private func drain(_ work: SerialArchiveWork) async {
    await withCheckedContinuation { continuation in
        work.submit({}) { _ in continuation.resume() }
    }
}

private final class RecordingFilePolicy: KeeperFilePolicy, @unchecked Sendable {
    private let lock = NSLock()
    private var paths = Set<String>()
    var excluded: Set<String> { lock.withLock { paths } }
    var journalProtection: Data.WritingOptions { [] }
    func excludeFromBackup(_ directory: URL) throws {
        _ = lock.withLock { paths.insert(directory.standardizedFileURL.path) }
    }
}

@MainActor private final class BufferedWork: ArchiveWork {
    var hold = false
    private var pending: [() -> Void] = []
    var pendingCount: Int { pending.count }
    func submit<T: Sendable>(_ operation: @escaping @Sendable () throws -> T,
                             then: @escaping @MainActor @Sendable (Result<T, Error>) -> Void) {
        let run = { then(Result(catching: operation)) }
        if hold { pending.append(run) } else { run() }
    }
    func drain() {
        while !pending.isEmpty { pending.removeFirst()() }
        hold = false
    }
}

private struct ImmediateWork: ArchiveWork {
    @MainActor func submit<T: Sendable>(_ operation: @escaping @Sendable () throws -> T,
                                        then: @escaping @MainActor @Sendable (Result<T, Error>) -> Void) {
        then(Result(catching: operation))
    }
}

@MainActor private final class FakeBackground: KeeperBackgroundTask {
    /// Successive readings as iOS's remaining time shrinks. Each read takes the next one before the fixed value.
    var readings: [TimeInterval] = []
    private var fixed: TimeInterval?
    var remainingBackgroundTime: TimeInterval? {
        get { readings.isEmpty ? fixed : readings.removeFirst() }
        set { fixed = newValue }
    }
    var expiration: (@MainActor () -> Void)?
    func begin(expiration: @escaping @MainActor () -> Void) { self.expiration = expiration }
    func end() { expiration = nil }
}

@MainActor
private final class AutomationSpy: KeeperAutomationServices {
    var state = AutoSyncScheduler.State()
    var notifications: [AutoSyncScheduler.Alert] = []
    var permissionRequests = 0
    var chargingRequests = 0
    var refreshEnabled = false
    /// The last lower bound for the background refresh: a refused standing connect's retry.
    var refreshNotBefore: Date?
    var summaries: [Int?] = []

    func load() -> AutoSyncScheduler.State { state }
    func save(_ state: AutoSyncScheduler.State) { self.state = state }
    func requestNotifications() { permissionRequests += 1 }
    func notify(_ alert: AutoSyncScheduler.Alert) { notifications.append(alert) }
    func setRefreshEnabled(_ enabled: Bool, notBefore: Date?) { refreshEnabled = enabled; refreshNotBefore = notBefore }
    func scheduleProcessing() { chargingRequests += 1 }
    func dailySummary(minutes: Int?, day: Date) { summaries.append(minutes) }
}

@MainActor
private struct Harness {
    let root: URL
    let radio = FakeRadio()
    let scheduler = ManualScheduler()
    var clock: Clock { scheduler.clock }
    let background = FakeBackground()
    let engine: SyncEngine

    init(root: URL? = nil, policy: any KeeperFilePolicy = TestFilePolicy(), work: any ArchiveWork = ImmediateWork(),
         services: AutomationSpy? = nil) throws {
        let base = root ?? FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "PendantKeeper-" + UUID().uuidString)
        self.root = base
        let clock = scheduler.clock
        let library = try KeeperArchive(root: base.appending(path: "Support/Archive"), protectedDataAvailable: true, policy: policy,
                                        now: { clock.date })
        engine = SyncEngine(radio: self.radio, store: SyncJournalStore(directory: base.appending(path: "Support"), policy: policy, now: { clock.date }),
                            library: library, work: work, background: self.background, scheduler: scheduler,
                            automation: services.map { AutoSyncScheduler(services: $0) })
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

private func status(oldest: UInt32, newest: UInt32, request: UInt32?, mode: UInt64? = 0, hasAllFields: Bool? = true,
                    free: UInt64 = 1_000, total: UInt64 = 100_000) -> Data {
    let storage = scalar(1, UInt64(oldest)) + scalar(2, UInt64(newest)) + scalar(3, 3) + scalar(4, free) + scalar(5, total)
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

@MainActor
final class SyncEngineTests: XCTestCase, @unchecked Sendable {
    func testUsageWaitsForOffloadAndCompleteExportReportsBusySync() async throws {
        let work = BufferedWork()
        let h = try Harness(work: work)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 1, newest: 1)
        h.engine.exportArchive(documents: h.documents, complete: true)
        XCTAssertFalse(h.engine.exporting)
        XCTAssertTrue(h.engine.exportMessage?.contains("could not start") == true)
        deliver(h, [1])
        confirmStop(h)
        let library = try XCTUnwrap(h.engine.library)
        let entry = try XCTUnwrap(library.storageEntries.first)
        let size = page(1).count
        library.archive.setOffloadStore(StorageOffloadTests.Drive())
        let later = h.clock.date + 366 * 86_400
        work.hold = true
        work.submit({ try library.archive.offload(entry, now: later) { true } == .offloaded }) { result in
            XCTAssertEqual(try? result.get(), true)
        }
        let reading = Task { try await h.engine.storageUsage() }
        for _ in 0..<1000 where work.pendingCount < 2 { await Task.yield() }
        XCTAssertEqual(work.pendingCount, 2)
        work.drain()
        let usage = try await reading.value
        XCTAssertEqual(usage.phoneBytes, 0)
        XCTAssertEqual(usage.cloudBytes, size)
    }

    #if os(iOS) && !SWIFT_PACKAGE
    func testTranscriptSearchNeedsFirstIndexEvenForAnEmptyLibrary() throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let media = try KeeperMedia(library: XCTUnwrap(h.engine.library))
        XCTAssertFalse(media.hasIndexed)
        let snapshot = try media.index.refresh()
        XCTAssertTrue(snapshot.recordings.isEmpty)
        media.update(snapshot)
        XCTAssertTrue(media.hasIndexed)
    }

    func testTranscriptOffsetsClampToPageClockAcrossRecordingGap() throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let library = try XCTUnwrap(h.engine.library)
        // Same synthetic single-packet envelope as PendantAudioTests/SyntheticArchive.
        let packet = Data([0xb8]) + Data(repeating: 1, count: 39)
        let audio = message(3, message(2, message(4, packet) + scalar(11, 1)))
        for index: UInt64 in 1...2 {
            let flash = scalar(1, 1_750_000_000_000 + (index - 1) * 30_000) + audio
            _ = try library.ingest(scalar(2, 3) + scalar(5, index) + message(6, flash), device: device)
        }
        let media = try KeeperMedia(library: library)
        let snapshot = try media.index.refresh()
        media.update(snapshot)
        let recording = try XCTUnwrap(snapshot.recordings.first)
        XCTAssertEqual(media.recording(id: recording.id)?.id, recording.id)
        XCTAssertEqual(recording.pageCount, 2)
        XCTAssertEqual(recording.transcriptDate(at: -0.01), recording.start)
        XCTAssertEqual(recording.transcriptDate(at: 0.02), recording.start.addingTimeInterval(30))
        XCTAssertEqual(recording.transcriptDate(at: recording.duration + 0.01), recording.start.addingTimeInterval(30.02))
    }
    #endif

    @MainActor
    func testFullWindowIsCapturedThenStoppedWithCorrelatedOff() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let consumer = Consumer()
        h.engine.library?.addConsumer(consumer)
        h.radio.beforeWrite = { [weak engine = h.engine] command in
            guard command == .startBatch, let engine else { return }
            XCTAssertTrue(FileManager.default.fileExists(atPath: engine.journalURL.path))
            let saved = try? SyncJournalStore(directory: engine.journalURL.deletingLastPathComponent(), policy: TestFilePolicy()).load()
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
    func testNewestPageCannotEndBatchBeforeOlderPagesArrive() async throws {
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
    func testReplayIsSkippedAndMismatchedReplayIsPreservedNotOverwritten() async throws {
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
    func testKilledMidBatchRequiresCorrelatedStopOnFreshConnectionBeforeNextSync() async throws {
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
    func testLaunchStopsInterruptedBatchAutomatically() async throws {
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
    func testStallStopsBatchCleanlyAndNextSyncResumes() async throws {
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
    func testNoFirstPageStopsTheBatch() async throws {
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
    func testStatusWithoutCorrelatedOffNeverStartsBatch() async throws {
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
    func testDroppedConnectionMidBatchIsStoppedOnAFreshConnection() async throws {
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
    func testFailedAutomaticCleanupKeepsSyncBlockedWithClearMessage() async throws {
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
    func testUnreadableJournalIsPreservedAndRequiresCleanup() async throws {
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
        h.engine.identifyOriginalRecorder(device)
        h.radio.ready()
        XCTAssertEqual(h.radio.commands, [.stopBatch])
    }

    @MainActor
    func testUserStopDuringReceivingStopsCleanly() async throws {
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

    private func regularFilePaths(in folder: URL) throws -> Set<String> {
        var present = Set<String>()
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey]))
        for case let url as URL in enumerator where (try url.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true {
            present.insert(String(url.resolvingSymlinksInPath().path.dropFirst(folder.path.count + 1)))
        }
        return present
    }

    @MainActor
    func testExportIsVerifiableByManifest() async throws {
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
        let present = try regularFilePaths(in: folder)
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
    func testPendingWriteExportsOnlyAfterRecoveryAndVerifiesOnCopy() async throws {
        var h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let bytes = Data("{partial synthetic record".utf8)
        let pending = h.archiveRoot.appending(path: "ledger/.pending-test.json")
        try bytes.write(to: pending)
        h.engine.exportArchive(documents: h.documents)
        XCTAssertTrue(h.engine.exportMessage?.contains(".pending-test.json") == true)
        let index = h.archiveRoot.appending(path: "offload-index/raw/2026-12-02/synthetic")
        try FileManager.default.createDirectory(at: index, withIntermediateDirectories: true)
        let partialReceipt = Data("{".utf8)
        try partialReceipt.write(to: index.appending(path: ".pending-" + UUID().uuidString))
        h.close()
        h = try Harness(root: h.root)
        XCTAssertTrue(h.engine.canSync)
        XCTAssertTrue(h.engine.summary.hasEvidence)
        XCTAssertEqual(h.engine.summary.recoveredPendingFiles, 1)
        let library = try XCTUnwrap(h.engine.library)
        let folder = try library.export(documents: h.documents, staging: h.root.appending(path: "staging"))
        let manifestURL = folder.appending(path: "export-manifest.json")
        let manifest = try JSONDecoder().decode(KeeperArchive.Manifest.self, from: Data(contentsOf: manifestURL))
        let recovered = try XCTUnwrap(manifest.files.first { $0.path.hasPrefix("recovery/pending/") })
        XCTAssertEqual(recovered.sha256, KeeperArchive.hash(bytes))
        XCTAssertEqual(try Data(contentsOf: folder.appending(path: recovered.path)), bytes)
        let metadata = try XCTUnwrap(manifest.files.first { $0.path.hasPrefix("offload-index/interrupted/") })
        XCTAssertEqual(metadata.sha256, KeeperArchive.hash(partialReceipt))
        XCTAssertEqual(try Data(contentsOf: folder.appending(path: metadata.path)), partialReceipt)
        XCTAssertFalse(manifest.files.contains { $0.path.hasPrefix("evidence/") || $0.path.hasPrefix("raw/") })

        #if os(macOS) || os(Linux)
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: "/usr/bin/python3"), "PC verifier needs Python 3")
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appending(path: "../../../archive_verify.py").standardizedFileURL
        func verify(_ arguments: [String]) throws -> Int32 {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = [script.path] + arguments
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        }
        let scan = ["scan", folder.path, "--out", h.root.appending(path: "report").path, "--no-decode"]
        let copy = ["check-copy", manifestURL.path, folder.path]
        XCTAssertEqual(try verify(scan), 0)
        XCTAssertEqual(try verify(copy), 0)
        try Data("tampered".utf8).write(to: folder.appending(path: recovered.path))
        XCTAssertEqual(try verify(scan), 1)
        XCTAssertEqual(try verify(copy), 1)
        #endif
    }

    func testEvidenceWriteFailureLeavesNoReceiptAndReopenBackfillsMissingReceipt() async throws {
        var h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let bytes = Data([41])
        let name = "1-" + KeeperArchive.hash(bytes) + ".page"
        let evidence = h.archiveRoot.appending(path: "unverified")
        let inventory = h.archiveRoot.appending(path: "evidence-inventory")
        let receipt = inventory.appending(path: "unverified/" + name)
        try Data([0]).write(to: evidence)
        let library = try XCTUnwrap(h.engine.library)
        XCTAssertThrowsError(try library.preserve(bytes, index: 1, conflict: false))
        XCTAssertFalse(FileManager.default.fileExists(atPath: receipt.path))
        try FileManager.default.removeItem(at: evidence)
        try Data([0]).write(to: inventory)
        XCTAssertThrowsError(try library.preserve(bytes, index: 1, conflict: false))
        XCTAssertEqual(try Data(contentsOf: evidence.appending(path: name)), bytes)
        try FileManager.default.removeItem(at: inventory)
        h.close()
        h = try Harness(root: h.root)
        XCTAssertTrue(FileManager.default.fileExists(atPath: receipt.path))
        h.engine.exportArchive(documents: h.documents)
        XCTAssertTrue(h.engine.exportMessage?.hasPrefix("Exported") == true)
    }

    func testExportReportsLegacyOrphanReceiptWithoutClaimingItsBytes() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let library = try XCTUnwrap(h.engine.library)
        _ = try library.ingest(page(1), device: device)
        let name = "5-" + KeeperArchive.hash(Data([88])) + ".page"
        let inventory = h.archiveRoot.appending(path: "evidence-inventory/conflicts")
        try FileManager.default.createDirectory(at: inventory, withIntermediateDirectories: true)
        try Data(name.utf8).write(to: inventory.appending(path: name))
        let folder = try library.export(documents: h.documents, staging: h.root.appending(path: "staging"))
        let manifest = try JSONDecoder().decode(KeeperArchive.Manifest.self,
                                                from: Data(contentsOf: folder.appending(path: "export-manifest.json")))
        let report = try XCTUnwrap(manifest.files.first { $0.path == "recovery/unconfirmed-evidence-receipts.json" })
        let bytes = try Data(contentsOf: folder.appending(path: report.path))
        XCTAssertEqual(report.sha256, KeeperArchive.hash(bytes))
        XCTAssertEqual(try JSONDecoder().decode([String].self, from: bytes), ["evidence-inventory/conflicts/" + name])
        XCTAssertFalse(manifest.files.contains { $0.path == "evidence/conflicts/" + name })
        XCTAssertTrue(FileManager.default.fileExists(atPath: inventory.appending(path: name).path))
    }

    func testLegacyReceiptWithoutAnyPagesStillOffersAnExport() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        XCTAssertFalse(h.engine.summary.canExport)
        let name = "0-" + KeeperArchive.hash(Data([0])) + ".page"
        let folder = h.archiveRoot.appending(path: "evidence-inventory/unverified")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(name.utf8).write(to: folder.appending(path: name))
        h.engine.refreshSummary()
        XCTAssertTrue(h.engine.summary.hasOnlyReceipts)
        XCTAssertTrue(h.engine.summary.canExport)
        h.engine.exportArchive(documents: h.documents)
        XCTAssertTrue(h.engine.exportMessage?.hasPrefix("Exported") == true)
    }

    func testMalformedOnePageWindowNeedsAValidReplay() async throws {
        for bad in [scalar(5, 100), scalar(2, 3) + scalar(5, 100)] {
            let h = try Harness()
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            startSync(h, oldest: 100, newest: 100)
            h.radio.send(.payload(notification([bad])))
            XCTAssertEqual(h.engine.phase, .receiving)
            XCTAssertEqual(h.engine.progress?.received, 0)
            XCTAssertEqual(h.engine.library?.archive.entries.count, 0)
            h.scheduler.fire()
            confirmStop(h)
            XCTAssertEqual(h.engine.lastOutcome?.missingRanges, [PageGap(first: 100, last: 100)])
            XCTAssertEqual(h.engine.summary.unverifiedFiles, 1)
            startSync(h, oldest: 100, newest: 100)
            deliver(h, [100])
            confirmStop(h)
            let entry = try XCTUnwrap(h.engine.library?.archive.entries.first)
            XCTAssertEqual(entry.classification, .noAudio)
            XCTAssertEqual(try Data(contentsOf: h.archiveRoot.appending(path: entry.rawPath)), page(100))
            XCTAssertEqual(h.engine.summary.conflictFiles, 0)
            XCTAssertEqual(h.engine.lastOutcome?.result, .complete)
        }
    }

    @MainActor
    func testMatchingReplayRestoresMissingRawAndFaultsOnChangedRawAcrossRelaunch() async throws {
        for relaunch in [false, true] {
            for damaged in [false, true] {
                var h = try Harness()
                defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
                startSync(h, oldest: 100, newest: 100)
                deliver(h, [100])
                confirmStop(h)
                let entry = try XCTUnwrap(h.engine.library?.archive.entries.first)
                let raw = h.archiveRoot.appending(path: entry.rawPath)
                let changed = Data("damaged synthetic raw".utf8)
                if damaged { try changed.write(to: raw) } else { try FileManager.default.removeItem(at: raw) }
                if relaunch { h.close(); h = try Harness(root: h.root) }
                startSync(h, oldest: 100, newest: 100)
                deliver(h, [100])
                confirmStop(h)
                if damaged {
                    XCTAssertEqual(h.engine.library?.state, .faulted(.integrity))
                    XCTAssertEqual(h.engine.lastOutcome?.result, .incomplete)
                    XCTAssertEqual(h.engine.lastOutcome?.missing, 1)
                    XCTAssertEqual(try Data(contentsOf: raw), changed)
                    let evidence = try FileManager.default.contentsOfDirectory(at: h.archiveRoot.appending(path: "quarantine"),
                                                                                includingPropertiesForKeys: nil)
                    XCTAssertEqual(try evidence.map { try Data(contentsOf: $0) }, [page(100)])
                } else {
                    XCTAssertEqual(try Data(contentsOf: raw), page(100))
                    XCTAssertEqual(h.engine.lastOutcome?.replayed, 1)
                    XCTAssertEqual(h.engine.lastOutcome?.missing, 0)
                }
            }
        }
    }

    func testRetiredArchiveCannotFaultTheCurrentWriterOnReplay() async throws {
        var h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 100, newest: 100)
        deliver(h, [100])
        confirmStop(h)
        let retired = try XCTUnwrap(h.engine.library?.archive)
        let entry = try XCTUnwrap(retired.entries.first)
        h.close()
        h = try Harness(root: h.root)
        XCTAssertThrowsError(try retired.verifyOrRestorePrimary(page(100), for: entry))
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.archiveRoot.appending(path: ".fault").path))
        XCTAssertTrue(h.engine.canSync)
    }

    @MainActor
    func testNewestFirstDuplicatesAndMalformedTrafficLeaveHoleOnStall() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 100, newest: 102)
        deliver(h, [102, 100])
        let deadline = h.scheduler.live
        deliver(h, [102, 100, 102])
        h.radio.send(.payload(notification([scalar(5, 101)]) + Data([0x80])))
        XCTAssertTrue(h.scheduler.live === deadline)
        XCTAssertEqual(h.radio.commands, [.status, .startBatch])
        h.scheduler.fire()
        confirmStop(h)
        XCTAssertEqual(h.engine.lastOutcome?.result, .incomplete)
        XCTAssertEqual(h.engine.lastOutcome?.missingRanges, [.init(first: 101, last: 101)])
    }

    @MainActor
    func testTrailingConflictWriteFailureLatchesThroughCorrelatedOff() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 100, newest: 100)
        deliver(h, [100])
        XCTAssertEqual(h.engine.phase, .stopping)
        try Data([0]).write(to: h.archiveRoot.appending(path: "conflicts"))
        deliver(h, [100], override: [100: page(100, stamp: 11)])
        confirmStop(h)
        XCTAssertFalse(h.engine.recoveryNeeded)
        XCTAssertEqual(h.engine.lastOutcome?.missing, 0)
        XCTAssertEqual(h.engine.lastOutcome?.result, .incomplete)
        XCTAssertTrue(h.engine.lastOutcome?.note.contains("save pages") == true)
    }

    func testTrailingReplayRevokesCoverageWhenPrimaryHasChanged() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 100, newest: 100)
        deliver(h, [100])
        let entry = try XCTUnwrap(h.engine.library?.archive.entries.first)
        try Data("damaged after receipt".utf8).write(to: h.archiveRoot.appending(path: entry.rawPath))
        deliver(h, [100])
        confirmStop(h)
        XCTAssertEqual(h.engine.lastOutcome?.result, .incomplete)
        XCTAssertEqual(h.engine.lastOutcome?.missingRanges, [.init(first: 100, last: 100)])
        XCTAssertEqual(h.engine.progress?.received, 0)
    }

    @MainActor
    func testCorruptJournalUsesIndependentOriginalRecorderAndRejectsOtherOff() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 100, newest: 102)
        h.close()
        try Data("broken".utf8).write(to: h.engine.journalURL)
        let resumed = try Harness(root: h.root)
        defer { resumed.close() }
        let other = UUID()
        let store = SyncJournalStore(directory: resumed.engine.journalURL.deletingLastPathComponent(), policy: TestFilePolicy())
        _ = try store.load()
        XCTAssertEqual(store.journal.active?.peripheral, device)
        XCTAssertThrowsError(try store.clearGate(peripheral: other, requestID: 1, fresh: true))
        resumed.engine.checkOnFreshConnection()
        resumed.radio.send(.found(other, "Different Pendant"))
        XCTAssertTrue(resumed.radio.connects.isEmpty)
        resumed.radio.send(.found(device, "Original"))
        resumed.radio.ready()
        resumed.radio.send(.payload(offStatus(request: 1)))
        XCTAssertFalse(resumed.engine.recoveryNeeded)
        XCTAssertEqual(resumed.radio.commands, [.status])
    }

    @MainActor
    func testUnknownRecorderMustBeExplicitlyIdentifiedAndPersisted() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        try Data("broken".utf8).write(to: h.engine.journalURL)
        h.engine.reloadJournal()
        let store = SyncJournalStore(directory: h.engine.journalURL.deletingLastPathComponent(), policy: TestFilePolicy())
        _ = try store.load()
        XCTAssertThrowsError(try store.clearGate(peripheral: device, requestID: 1, fresh: true))
        h.engine.checkOnFreshConnection()
        h.radio.send(.found(device, "Original"))
        h.radio.send(.found(UUID(), "Other"))
        XCTAssertTrue(h.engine.message.contains("Identify the original"))
        XCTAssertTrue(h.radio.commands.isEmpty)
        h.engine.choose(device)
        XCTAssertTrue(h.radio.connects.isEmpty)
        h.engine.identifyOriginalRecorder(device)
        XCTAssertEqual(try store.load().active?.peripheral, device)
        XCTAssertThrowsError(try store.clearGate(peripheral: UUID(), requestID: 1, fresh: true))
    }

    @MainActor
    func testExpirationSendsStopBeforeReturningAndSilentRecorderKeepsGate() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 1, newest: 3)
        try XCTUnwrap(h.background.expiration)()
        XCTAssertEqual(h.radio.commands, [.status, .startBatch, .stopBatch])
        h.scheduler.fire()
        XCTAssertTrue(h.engine.recoveryNeeded)
        let store = SyncJournalStore(directory: h.engine.journalURL.deletingLastPathComponent(), policy: TestFilePolicy())
        XCTAssertEqual(try store.load().active?.batchMayBeActive, true)
    }

    func testBackgroundBudgetAndBackgroundStallEachIssueStopWithTimeToConfirm() async throws {
        for stalls in [false, true] {
            let h = try Harness()
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            startSync(h, oldest: 1, newest: 3)
            h.engine.sceneBackgroundTimeChanged(remaining: stalls ? 90 : 25)
            if stalls { deliver(h, [1]) }
            let expected = stalls ? h.engine.timing.stall : 25 - h.engine.timing.stop - 1
            XCTAssertEqual(h.scheduler.live?.seconds, expected)
            h.scheduler.fire()
            XCTAssertEqual(h.radio.commands.last, .stopBatch)
            XCTAssertTrue(h.engine.recoveryNeeded)
            confirmStop(h)
            XCTAssertEqual(h.engine.lastOutcome?.result, .incomplete)
        }
    }

    func testExhaustedBackgroundBudgetCannotStartAfterStop() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.background.remainingBackgroundTime = 2
        h.engine.syncNow()
        h.radio.send(.found(device, "Original"))
        h.engine.choose(device)
        h.radio.ready()
        h.radio.send(.payload(status(oldest: 1, newest: 2, request: 1)))
        XCTAssertEqual(h.radio.commands, [.status, .stopBatch])
        confirmStop(h)
        XCTAssertEqual(h.engine.lastOutcome?.missing, 2)
        XCTAssertEqual(h.engine.lastOutcome?.result, .incomplete)
    }

    @MainActor
    func testProtectedStorageUnavailableWhileWritePendingStopsBeforeProgress() async throws {
        let work = BufferedWork()
        let h = try Harness(work: work)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 1, newest: 3)
        work.hold = true
        deliver(h, [1])
        XCTAssertEqual(h.engine.progress?.received, 0)
        h.engine.setProtectedDataAvailable(false)
        XCTAssertEqual(h.radio.commands.last, .stopBatch)
        confirmStop(h)
        XCTAssertFalse(h.engine.recoveryNeeded)
        XCTAssertNil(h.engine.lastOutcome)
        work.drain()
        XCTAssertEqual(h.engine.lastOutcome?.received, 1)
        XCTAssertEqual(h.engine.lastOutcome?.result, .incomplete)
        XCTAssertFalse(h.engine.canSync)
    }

    func testProtectedWriteFailureOnRealQueueCannotDelayStopOrPublishSuccess() async throws {
        let work = SerialArchiveWork()
        let writing = expectation(description: "evidence write entered")
        let resume = DispatchSemaphore(value: 0)
        let h = try Harness(policy: LockedEvidencePolicy(writing: writing, resume: resume), work: work)
        defer { resume.signal(); h.close(); try? FileManager.default.removeItem(at: h.root) }
        await drain(work)
        h.engine.syncNow()
        h.radio.send(.found(device, "Original"))
        h.engine.choose(device)
        h.radio.ready()
        h.radio.send(.payload(status(oldest: 1, newest: 1, request: 1)))
        await drain(work)
        XCTAssertEqual(h.engine.phase, .receiving)
        h.radio.send(.payload(notification([scalar(5, 1)])))
        await fulfillment(of: [writing], timeout: 5)
        h.engine.setProtectedDataAvailable(false)
        confirmStop(h)
        XCTAssertFalse(h.engine.recoveryNeeded)
        XCTAssertNil(h.engine.lastOutcome)
        resume.signal()
        await drain(work)
        await drain(work)
        XCTAssertEqual(h.engine.lastOutcome?.result, .incomplete)
        XCTAssertEqual(h.engine.lastOutcome?.missingRanges, [.init(first: 1, last: 1)])
        XCTAssertTrue(h.engine.lastOutcome?.note.contains("save pages") == true)
    }

    @MainActor
    func testDiskFullRetryRebuildsIndexAndChooserRechecksBeforeStart() async throws {
        var h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 1, newest: 1)
        deliver(h, [1])
        confirmStop(h)
        h.close()
        try Data("diskFull".utf8).write(to: h.archiveRoot.appending(path: ".fault"))
        h = try Harness(root: h.root)
        XCTAssertTrue(h.engine.diskFull)
        h.engine.makeFreeing = { library, notify in
            try KeeperFreeing(archive: library.archive, verifyAudio: { _ in false }, prepareBackup: {}, notify: notify)
        }
        h.engine.setStorageForeground(true)
        XCTAssertFalse(h.engine.canStartStorageTrial)
        h.engine.chooseDifferentPendant()
        XCTAssertEqual(h.engine.phase, .idle)
        h.engine.retryAfterFreeingSpace()
        XCTAssertTrue(h.engine.canSync)
        XCTAssertTrue(h.engine.canStartStorageTrial)
        startSync(h, oldest: 1, newest: 1)
        deliver(h, [1])
        confirmStop(h)
        XCTAssertEqual(h.engine.lastOutcome?.replayed, 1)
        h.engine.chooseDifferentPendant()
        h.radio.send(.found(device, "Chosen"))
        h.engine.choose(device)
        h.radio.ready()
        h.engine.setProtectedDataAvailable(false)
        h.radio.send(.payload(status(oldest: 1, newest: 1, request: UInt32(h.radio.commands.count))))
        XCTAssertEqual(h.radio.commands.last, .status)
        XCTAssertNil(h.engine.journal.active)
    }

    @MainActor
    func testConnectedLinkWaitsForCallbackAndFreshProbeNeverSendsStop() async throws {
        let first = try Harness()
        defer { try? FileManager.default.removeItem(at: first.root) }
        startSync(first, oldest: 1, newest: 2)
        first.close()
        let h = try Harness(root: first.root)
        defer { h.close() }
        h.engine.checkOnFreshConnection()
        h.radio.send(.found(device, "Original"))
        h.radio.ready()
        h.scheduler.fire()
        XCTAssertEqual(h.radio.commands, [.status])
        XCTAssertTrue(h.engine.recoveryNeeded)
        XCTAssertEqual(h.engine.phase, .idle)
        h.engine.syncNow()
        h.radio.send(.found(device, "Original"))
        h.radio.ready()
        h.radio.delaysDisconnect = true
        confirmStop(h)
        let connections = h.radio.connects
        XCTAssertEqual(h.scheduler.live?.seconds, h.engine.timing.disconnect)
        XCTAssertEqual(h.engine.phase, .disconnecting)
        XCTAssertEqual(h.radio.connects, connections)
        h.radio.ready() // A stale callback from the closing connection.
        XCTAssertEqual(h.radio.commands, [.status, .stopBatch, .status])
        h.radio.delaysDisconnect = false
        h.radio.drop()
        XCTAssertEqual(h.engine.phase, .connecting)
    }

    func testBluetoothPowerLossClearsLinkWithoutCancellingOrClearingBatchGate() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 2, newest: 4)
        let id = h.engine.journal.active?.id
        h.radio.poweredOn = false
        h.radio.disconnect() // CoreBluetooth's power-state callback; no didDisconnect follows.
        XCTAssertFalse(h.radio.connected)
        XCTAssertEqual(h.radio.cancellations, 0)
        XCTAssertEqual(h.radio.commands, [.status, .startBatch])
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertTrue(h.engine.message.contains("Bluetooth is off"))
        XCTAssertTrue(h.engine.recoveryNeeded)
        XCTAssertEqual(h.engine.journal.active?.id, id)
        XCTAssertEqual(h.engine.journal.active?.batchMayBeActive, true)
        h.radio.poweredOn = true
        h.engine.stopInterruptedSync()
        h.radio.send(.found(device, "Original"))
        h.radio.ready()
        confirmStop(h)
        XCTAssertFalse(h.engine.recoveryNeeded)
    }

    func testCancellingOrTimingOutPendingConnectionDoesNotNeedDisconnectCallback() async throws {
        for timeout in [false, true] {
            let h = try Harness()
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            h.engine.syncNow()
            h.radio.send(.found(device, "Original"))
            h.engine.choose(device)
            h.radio.delaysDisconnect = true
            let old = try XCTUnwrap(h.radio.event)
            XCTAssertTrue(h.radio.connecting)
            if timeout { h.scheduler.fire() } else { h.engine.cancel() }
            XCTAssertEqual(h.radio.cancellations, 1)
            XCTAssertFalse(h.radio.connecting)
            XCTAssertEqual(h.engine.phase, .idle)
            XCTAssertTrue(h.engine.canSync)
            h.engine.syncNow()
            h.radio.send(.found(device, "Original"))
            old(.ready)
            old(.disconnected(nil))
            XCTAssertEqual(h.engine.phase, .connecting)
            XCTAssertTrue(h.radio.commands.isEmpty)
        }
    }

    func testMissingDisconnectRetiresCallbacksAndKeepsGateUntilFreshCorrelatedOff() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 8, newest: 9)
        let old = try XCTUnwrap(h.radio.event)
        let original = try XCTUnwrap(h.engine.journal.active)
        h.radio.delaysDisconnect = true
        h.engine.cancel()
        h.scheduler.fire() // No correlated OFF.
        XCTAssertEqual(h.engine.phase, .disconnecting)
        let lookups = h.radio.lookups
        old(.failed("late"))
        XCTAssertEqual(h.scheduler.live?.seconds, h.engine.timing.disconnect)
        h.scheduler.fire() // No didDisconnect.
        XCTAssertEqual(h.radio.retirements, 1)
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertTrue(h.engine.recoveryNeeded)
        XCTAssertEqual(h.engine.journal.active?.id, original.id)
        XCTAssertEqual(h.engine.journal.active?.batchMayBeActive, true)
        XCTAssertEqual(h.radio.lookups, lookups)
        XCTAssertTrue(h.engine.message.contains("Stop interrupted sync"))
        h.engine.checkOnFreshConnection()
        h.radio.send(.found(device, "Original"))
        h.radio.ready()
        let request = UInt32(h.radio.commands.count)
        old(.disconnected(nil))
        old(.payload(offStatus(request: request)))
        h.radio.send(.payload(offStatus(request: request - 1)))
        XCTAssertTrue(h.engine.recoveryNeeded)
        XCTAssertEqual(h.engine.phase, .stoppingInterrupted)
        h.radio.delaysDisconnect = false
        h.radio.send(.payload(offStatus(request: request)))
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertFalse(h.engine.recoveryNeeded)
        XCTAssertEqual(h.radio.commands, [.status, .startBatch, .stopBatch, .status])
    }

    func testLateRadioFailureDuringArchiveDrainCannotEndTheNextSync() async throws {
        let work = BufferedWork()
        let h = try Harness(work: work)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 1, newest: 1)
        let first = try XCTUnwrap(h.engine.journal.active?.id)
        deliver(h, [1])
        work.hold = true
        deliver(h, [1], override: [1: page(1, stamp: 55)])
        confirmStop(h)
        let old = try XCTUnwrap(h.radio.event)
        old(.failed("late radio failure"))
        old(.payload(notification([page(9)])))
        h.engine.syncNow()
        XCTAssertEqual(h.engine.phase, .disconnecting)
        XCTAssertNil(h.engine.lastOutcome)
        XCTAssertEqual(h.engine.journal.active?.id, first)
        work.drain()
        XCTAssertEqual(h.engine.journal.history.map(\.id), [first])
        XCTAssertEqual(h.engine.lastOutcome?.conflicts, 1)
        XCTAssertEqual(h.engine.lastOutcome?.outsideWindow, 0)
        startSync(h, oldest: 2, newest: 2)
        let second = try XCTUnwrap(h.engine.journal.active?.id)
        XCTAssertNotEqual(second, first)
        old(.failed("retired connection"))
        XCTAssertEqual(h.engine.phase, .receiving)
        deliver(h, [2])
        confirmStop(h)
        XCTAssertEqual(h.engine.journal.history.map(\.id), [first, second])
        XCTAssertEqual(h.engine.lastOutcome?.result, .complete)
    }

    func testMissingDisconnectAfterConfirmedOffFinishesAcceptedWrites() async throws {
        let work = BufferedWork()
        let h = try Harness(work: work)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 7, newest: 7)
        deliver(h, [7])
        work.hold = true
        deliver(h, [7], override: [7: page(7, stamp: 42)])
        h.radio.delaysDisconnect = true
        confirmStop(h)
        XCTAssertEqual(h.engine.journal.active?.batchMayBeActive, false)
        h.scheduler.fire()
        XCTAssertEqual(h.radio.retirements, 1)
        XCTAssertNil(h.engine.lastOutcome)
        work.drain()
        XCTAssertTrue(h.engine.canSync)
        XCTAssertEqual(h.engine.lastOutcome?.result, .complete)
        XCTAssertEqual(h.engine.lastOutcome?.conflicts, 1)
        XCTAssertNil(h.engine.journal.active)
    }

    func testLateDisconnectAfterCleanupTimeoutCannotStartAQueuedSync() async throws {
        var h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 1, newest: 2)
        h.close()
        h = try Harness(root: h.root)
        h.engine.syncNow() // Stop the old batch before the requested new transfer.
        h.radio.send(.found(device, "Original"))
        h.radio.ready()
        h.radio.delaysDisconnect = true
        let closing = try XCTUnwrap(h.radio.event)
        confirmStop(h)
        h.scheduler.fire()
        closing(.ready)
        closing(.disconnected(nil))
        XCTAssertTrue(h.engine.canSync)
        XCTAssertFalse(h.engine.recoveryNeeded)
        XCTAssertEqual(h.radio.connects, [device])
        XCTAssertEqual(h.radio.commands, [.stopBatch, .status])
        h.radio.delaysDisconnect = false
        startSync(h, oldest: 1, newest: 2)
        closing(.disconnected(nil))
        XCTAssertEqual(h.engine.phase, .receiving)
        XCTAssertEqual(h.radio.commands, [.stopBatch, .status, .status, .startBatch])
    }

    func testStopWhileArchiveIsLockedDefersCoverageUntilUnlock() async throws {
        var h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 40, newest: 41)
        deliver(h, [40])
        h.close()
        h = try Harness(root: h.root)
        h.engine.setProtectedDataAvailable(false)
        h.engine.stopInterruptedSync()
        h.radio.send(.found(device, "Original"))
        h.radio.ready()
        h.radio.delaysDisconnect = true
        confirmStop(h)
        XCTAssertFalse(h.engine.recoveryNeeded)
        XCTAssertEqual(h.engine.lastOutcome?.needsCoverageReconciliation, true)
        XCTAssertFalse(h.engine.message.contains("could not be verified"))
        h.radio.drop()
        h.engine.setProtectedDataAvailable(true)
        XCTAssertEqual(h.engine.lastOutcome?.needsCoverageReconciliation, false)
        XCTAssertEqual(h.engine.lastOutcome?.missingRanges, [.init(first: 41, last: 41)])
    }

    @MainActor
    func testChangedWindowCarriesPreviouslyOfferedHolesThroughNextSyncAndRelaunch() async throws {
        var h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 100, newest: 109)
        deliver(h, [100])
        h.close()
        h = try Harness(root: h.root)
        h.engine.launch()
        h.radio.send(.found(device, "Original"))
        h.radio.ready()
        confirmStop(h)
        XCTAssertEqual(h.engine.lastOutcome?.missingRanges, [.init(first: 101, last: 109)])
        startSync(h, oldest: 105, newest: 109)
        deliver(h, Array(105...109))
        confirmStop(h)
        XCTAssertEqual(h.engine.lastOutcome?.result, .complete)
        XCTAssertEqual(h.engine.outstanding.first?.gaps, [.init(first: 101, last: 104)])
        h.close()
        h = try Harness(root: h.root)
        XCTAssertEqual(h.engine.outstanding.first?.gaps, [.init(first: 101, last: 104)])
        XCTAssertEqual(h.engine.journal.history.first?.missingRanges, [.init(first: 101, last: 109)])
    }

    func testOlderSessionPageIsBoundToItsInterruptedWindow() async throws {
        var h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 100, newest: 102)
        let oldSession = scalar(2, 2) + scalar(5, 100) + message(6, scalar(1, 10))
        h.radio.send(.payload(notification([oldSession])))
        XCTAssertEqual(h.engine.progress?.received, 1)
        h.close()
        h = try Harness(root: h.root)
        h.engine.launch()
        h.radio.send(.found(device, "Original"))
        h.radio.ready()
        confirmStop(h)
        XCTAssertEqual(h.engine.lastOutcome?.missingRanges, [.init(first: 101, last: 102)])
    }

    func testValidCopyRepairsLegacyMalformedPrimaryWithoutOverwritingIt() async throws {
        var h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let archive = try XCTUnwrap(h.engine.library?.archive)
        let scope = try PageScope(device: device.uuidString, session: 3, epoch: KeeperArchive.epoch)
        let bad = scalar(2, 3) + scalar(5, 100)
        try archive.capture(storageBuffer: bad, scope: scope, index: 100, day: "2026-11-20")
        h.close()
        h = try Harness(root: h.root)
        startSync(h, oldest: 100, newest: 100)
        deliver(h, [100])
        confirmStop(h)
        XCTAssertEqual(h.engine.lastOutcome?.result, .complete)
        XCTAssertEqual(h.engine.summary.unverifiedFiles, 1)
        XCTAssertEqual(h.engine.summary.conflictFiles, 0)
        let entries = try XCTUnwrap(h.engine.library?.archive.entries)
        let copies = try entries.map { try Data(contentsOf: h.archiveRoot.appending(path: $0.rawPath)) }
        XCTAssertEqual(Set(copies), [bad, page(100)])
        h.close()
        h = try Harness(root: h.root)
        startSync(h, oldest: 100, newest: 100)
        deliver(h, [100])
        confirmStop(h)
        XCTAssertEqual(h.engine.lastOutcome?.replayed, 1)
    }

    @MainActor
    func testStartupCleanupAndCorrelatedOffProceedWithArchiveOpeningHeld() async throws {
        let h = try Harness()
        defer { try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 1, newest: 9)
        h.close()
        let radio = FakeRadio()
        let work = BufferedWork()
        work.hold = true
        let policy = TestFilePolicy()
        let archiveRoot = h.archiveRoot
        let engine = SyncEngine(radio: radio, store: SyncJournalStore(directory: archiveRoot.deletingLastPathComponent(), policy: policy),
                                library: nil, work: work, openArchive: { _ in
            try KeeperArchive(root: archiveRoot, protectedDataAvailable: true, policy: policy)
        })
        engine.launch()
        radio.send(.found(device, "Original"))
        radio.ready()
        XCTAssertEqual(radio.commands, [.stopBatch])
        radio.send(.wrote(.stopBatch))
        radio.send(.payload(offStatus(request: 2)))
        XCTAssertFalse(engine.recoveryNeeded)
        XCTAssertNil(engine.library)
        work.drain()
        XCTAssertTrue(engine.canSync)
        engine.library?.archive.close()
        let offMain = await withCheckedContinuation { continuation in
            SerialArchiveWork().submit({ !Thread.isMainThread }) { result in
                continuation.resume(returning: (try? result.get()) == true)
            }
        }
        XCTAssertTrue(offMain)
    }

    @MainActor
    func testEvidenceOnlyExportVerifiesInventoryDigestsAndDestinationExclusion() async throws {
        let policy = RecordingFilePolicy()
        let h = try Harness(policy: policy)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 1, newest: 1)
        let bad = scalar(5, 1)
        h.radio.send(.payload(notification([bad])))
        h.scheduler.fire()
        confirmStop(h)
        h.engine.exportArchive(documents: h.documents)
        let exports = h.documents.appending(path: "Exports")
        let folders = try FileManager.default.contentsOfDirectory(at: exports, includingPropertiesForKeys: nil)
        let folder = try XCTUnwrap(folders.first)
        XCTAssertTrue(policy.excluded.contains(folder.standardizedFileURL.path))
        let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appending(path: "export-manifest.json"))) as? [String: Any]
        XCTAssertEqual(manifest?["evidenceOnly"] as? Bool, true)
        let evidence = h.archiveRoot.appending(path: "unverified/1-" + KeeperArchive.hash(bad) + ".page")
        try Data([99]).write(to: evidence)
        h.engine.exportArchive(documents: h.documents)
        XCTAssertTrue(h.engine.exportMessage?.hasPrefix("Export failed") == true)
        try FileManager.default.removeItem(at: evidence)
        h.engine.exportArchive(documents: h.documents)
        XCTAssertTrue(h.engine.exportMessage?.contains("missing unverified evidence") == true)
        try FileManager.default.removeItem(at: evidence.deletingLastPathComponent())
        try Data([22]).write(to: evidence.deletingLastPathComponent())
        h.engine.exportArchive(documents: h.documents)
        XCTAssertTrue(h.engine.exportMessage?.hasPrefix("Export failed") == true)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: exports.path).count, 1)
    }

    @MainActor
    func testChooseDifferentPendantIsBlockedWhileRecoveryIsPending() async throws {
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

@MainActor
final class KeeperAutoTranscriptionTests: XCTestCase, @unchecked Sendable {
    func testOnlyRemainingWorkRequestsAnotherWakeAndSubmissionCannotMaskAWorkError() async throws {
        enum Failure: Error { case work, submission }
        for remaining in [false, true] {
            var requests = 0
            try await KeeperChargingRun.perform(work: {}, needsCharging: { remaining }, request: { requests += 1 })
            XCTAssertEqual(requests, remaining ? 1 : 0)
            do {
                try await KeeperChargingRun.perform(work: { throw Failure.work }, needsCharging: { remaining }) {
                    requests += 1
                    throw Failure.submission
                }
                XCTFail("Work failure was lost")
            } catch Failure.work {}
            XCTAssertEqual(requests, remaining ? 2 : 0)
        }
        var requests = 0
        do {
            try await KeeperChargingRun.perform(work: { throw Failure.work }, needsCharging: { throw Failure.work },
                                                request: { requests += 1 })
            XCTFail("Work failure was lost")
        } catch Failure.work {}
        XCTAssertEqual(requests, 1)
    }
}

@MainActor
final class AutoSyncTests: XCTestCase, @unchecked Sendable {
    func testChargingExpirationWaitsForBothArchiveReleaseAndGraceInEitherOrder() async {
        for readFirst in [true, false] {
            var completions = 0
            let expiration = ChargingExpiration { completions += 1 }
            if readFirst { expiration.finishedReadingArchive() } else { expiration.endedGracePeriod() }
            XCTAssertEqual(completions, 0)
            expiration.endedGracePeriod()
            expiration.finishedReadingArchive()
            XCTAssertEqual(completions, 1)
        }
    }

    private func snapshot(free: UInt64 = 100, newest: UInt32 = 2) throws -> TrialStorageSnapshot {
        try TrialStorageSnapshot(payload: status(oldest: 1, newest: newest, request: 1, free: free, total: 100))
    }

    func testTriggerTableAndSafetySkips() async throws {
        let services = AutomationSpy()
        let policy = AutoSyncScheduler(services: services)
        let now = Date()
        let sample = try snapshot()
        func decide(_ trigger: AutoSyncScheduler.Trigger, at date: Date, ready: Bool = true, busy: Bool = false,
                    recovery: Bool = false, diskFull: Bool = false) -> AutoSyncScheduler.Decision {
            policy.decision(trigger, now: date, busy: busy, ready: ready, recovery: recovery, diskFull: diskFull)
        }
        for trigger in AutoSyncScheduler.Trigger.allCases { XCTAssertEqual(decide(trigger, at: now), .wait) }
        policy.observe(sample)
        policy.succeeded(automatic: false, snapshot: sample, recorder: device, now: now, skipped: false)
        for trigger in AutoSyncScheduler.Trigger.allCases {
            XCTAssertEqual(decide(trigger, at: now), trigger == .interval ? .wait : .start)
            XCTAssertEqual(decide(trigger, at: now, ready: false), .wait)
            XCTAssertEqual(decide(trigger, at: now, busy: true), .busy)
            XCTAssertEqual(decide(trigger, at: now, recovery: true), .recovery)
            XCTAssertEqual(decide(trigger, at: now, diskFull: true), .diskFull)
        }
        XCTAssertEqual(decide(.interval, at: now + 1200), .start)
        XCTAssertTrue(policy.recentlyVerified(sample, recorder: device, now: now + 599))
        XCTAssertFalse(policy.recentlyVerified(try snapshot(newest: 3), recorder: device, now: now + 1))
        XCTAssertFalse(policy.recentlyVerified(sample, recorder: UUID(), now: now + 1))
        XCTAssertFalse(policy.recentlyVerified(sample, recorder: device, now: now + 600))
        policy.setEnabled(false)
        XCTAssertEqual(decide(.refresh, at: now + 1200), .wait)
    }

    func testStoragePressureAndAttentionNotificationsAreEdgeTriggered() async throws {
        let services = AutomationSpy()
        let policy = AutoSyncScheduler(services: services)
        let now = Date()
        let sample = try snapshot(free: 26)
        policy.observe(sample)
        XCTAssertTrue(services.notifications.isEmpty)
        policy.succeeded(automatic: false, snapshot: sample, recorder: device, now: now, skipped: false)
        for (free, delay) in [(26, 1200), (25, 600), (24, 600), (10, 300), (9, 300), (11, 600), (10, 300)] {
            policy.observe(try snapshot(free: UInt64(free)))
            XCTAssertEqual(policy.nextExpected, now + Double(delay))
        }
        XCTAssertEqual(services.notifications, [.storage75, .storage90, .storage90])
        for alert: AutoSyncScheduler.Alert in [.recovery, .diskFull] {
            policy.alert(alert, active: true)
            policy.alert(alert, active: true)
            policy.alert(alert, active: false)
            policy.alert(alert, active: true)
        }
        XCTAssertEqual(services.notifications.suffix(4), [.recovery, .recovery, .diskFull, .diskFull])
    }

    func testPersistentBackoffAndSuccessfulReset() async throws {
        let services = AutomationSpy()
        var policy = AutoSyncScheduler(services: services)
        let sample = try snapshot()
        var now = Date()
        policy.succeeded(automatic: false, snapshot: sample, recorder: device, now: now, skipped: false)
        for seconds in [300, 600, 1200, 2400, 4800, 7200, 7200] {
            policy.failed(now: now)
            policy = AutoSyncScheduler(services: services)
            XCTAssertEqual(policy.nextExpected, now + Double(seconds))
            now += Double(seconds)
            for trigger in AutoSyncScheduler.Trigger.allCases {
                XCTAssertEqual(policy.decision(trigger, now: now - 1, busy: false, ready: true, recovery: false, diskFull: false), .wait)
                XCTAssertEqual(policy.decision(trigger, now: now, busy: false, ready: true, recovery: false, diskFull: false), .start)
            }
        }
        XCTAssertEqual(services.notifications, [.failures])
        policy.succeeded(automatic: true, snapshot: sample, recorder: device, now: now, skipped: false)
        XCTAssertEqual(policy.state.lastAutomatic, now)
        XCTAssertEqual(policy.state.failures, 0)
        XCTAssertNil(policy.state.retryAt)
        XCTAssertEqual(services.permissionRequests, 1)
    }

    func testUnreachablePolicyNeverBacksOffAndOnlyALaterConnectionIsAReturn() async throws {
        let services = AutomationSpy()
        let policy = AutoSyncScheduler(services: services)
        let sample = try snapshot()
        var now = Date()
        policy.succeeded(automatic: false, snapshot: sample, recorder: device, now: now, skipped: false)
        XCTAssertNil(policy.state.lastUnreachable)
        for _ in 0..<5 {
            now += 1800
            policy.unreachable(now: now)
            XCTAssertEqual(policy.state.failures, 0)
            XCTAssertNil(policy.state.retryAt)
            XCTAssertEqual(policy.state.lastUnreachable, now)
            XCTAssertEqual(policy.nextExpected, now + policy.interval)
            for trigger in AutoSyncScheduler.Trigger.allCases {
                XCTAssertEqual(policy.decision(trigger, now: now, busy: false, ready: true, recovery: false, diskFull: false),
                               trigger == .interval ? .wait : .start)
            }
        }
        XCTAssertTrue(services.notifications.isEmpty)
        policy.failed(now: now)
        XCTAssertNil(policy.state.lastUnreachable)
        XCTAssertEqual(policy.state.retryAt, now + 300)
        policy.unreachable(now: now + 300)
        XCTAssertEqual(policy.state.failures, 1)
        XCTAssertNil(policy.state.retryAt)
        policy.deferredForNewPages(now: now + 600)
        XCTAssertNil(policy.state.lastUnreachable)
        policy.unreachable(now: now + 900)
        policy.succeeded(automatic: true, snapshot: sample, recorder: device, now: now + 1200, skipped: false)
        XCTAssertNil(policy.state.lastUnreachable)
        // Saved state from before this field existed still loads.
        let legacy = try JSONEncoder().encode(AutoSyncScheduler.State())
        XCTAssertFalse(String(decoding: legacy, as: UTF8.self).contains("lastUnreachable"))
        XCTAssertNil(try JSONDecoder().decode(AutoSyncScheduler.State.self, from: legacy).lastUnreachable)
    }

    func testManualOnboardingRestoredLinkRecentSkipAndNewPages() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        var scheduledCommits: [UUID] = []
        h.engine.onArchiveNeedsScheduling = { [weak engine = h.engine] archive in
            XCTAssertTrue(archive === engine?.library)
            XCTAssertNil(engine?.journal.active)
            if let id = engine?.journal.history.last?.id { scheduledCommits.append(id) }
        }
        XCTAssertNil(h.radio.standing)
        XCTAssertEqual(services.permissionRequests, 0)
        startSync(h, oldest: 1, newest: 1)
        deliver(h, [1])
        XCTAssertTrue(scheduledCommits.isEmpty)
        XCTAssertFalse(services.state.enabled)
        confirmStop(h)
        XCTAssertTrue(services.state.enabled)
        XCTAssertTrue(services.refreshEnabled)
        XCTAssertEqual(h.radio.standing, device)
        XCTAssertEqual(services.permissionRequests, 1)
        h.clock.date += 60
        h.radio.onConnection?(UUID(), .returned)
        XCTAssertEqual(h.engine.phase, .idle)
        h.radio.onConnection?(device, .returned)
        XCTAssertNotNil(h.background.expiration)
        h.radio.restore(device, state: .connected)
        XCTAssertEqual(h.radio.restorationActions, [.adopt])
        h.engine.wakeAutomatic(.foreground)
        h.radio.send(.payload(status(oldest: 1, newest: 1, request: UInt32(h.radio.commands.count))))
        XCTAssertEqual(h.radio.commands, [.status, .startBatch, .stopBatch, .status, .status])
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertNil(h.background.expiration)
        h.radio.onConnection?(device, .returned)
        h.radio.restore(device, state: .connecting)
        XCTAssertEqual(h.radio.restorationActions.last, .awaitConnection)
        h.radio.ready()
        h.radio.send(.payload(status(oldest: 1, newest: 2, request: UInt32(h.radio.commands.count))))
        XCTAssertEqual(h.engine.phase, .receiving)
        deliver(h, [1, 2])
        confirmStop(h)
        XCTAssertEqual(services.state.lastAutomatic, h.clock.date)
        XCTAssertEqual(h.engine.lastOutcome?.newPages, 1)
        XCTAssertEqual(scheduledCommits, h.engine.journal.history.map(\.id))
        XCTAssertEqual(scheduledCommits.count, 2)
        h.engine.setAutomaticEnabled(false)
        XCTAssertNil(h.radio.standing)
        XCTAssertFalse(services.refreshEnabled)
        h.engine.wakeAutomatic(.launch)
        XCTAssertEqual(h.engine.phase, .idle)
    }

    func testAnomalousCompleteWindowsCannotQualifyOrMigrateIntoAutomaticSync() async throws {
        let cases = [notification([page(1), page(1, stamp: 42)]), notification([scalar(5, 1)]),
                     Data([0xff]), notification([page(3)])]
        for anomaly in cases {
            let services = AutomationSpy()
            let h = try Harness(services: services)
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            h.engine.launch()
            startSync(h, oldest: 1, newest: 2)
            h.radio.send(.payload(anomaly))
            deliver(h, [1, 2])
            confirmStop(h)
            XCTAssertEqual(h.engine.lastOutcome?.result, .complete)
            XCTAssertEqual(h.engine.lastOutcome?.isClean, false)
            h.engine.reloadJournal()
            XCTAssertFalse(services.state.enabled)
            XCTAssertFalse(services.state.qualified)
            XCTAssertNil(services.state.lastVerified)
            XCTAssertEqual(services.permissionRequests, 0)
            XCTAssertEqual(h.engine.storageRevision, 0)
        }
    }

    func testAutomaticAnomalyKeepsPreviousVerificationAndIncreasesBackoff() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        startSync(h, oldest: 1, newest: 1)
        deliver(h, [1])
        confirmStop(h)
        let prior = try XCTUnwrap(services.state.lastVerified)
        h.engine.automation?.failed(now: prior)
        h.clock.date += 301
        h.engine.wakeAutomatic(.foreground)
        h.radio.send(.found(device, "Synthetic"))
        h.radio.ready()
        h.radio.send(.payload(status(oldest: 1, newest: 2, request: UInt32(h.radio.commands.count))))
        deliver(h, [3, 1, 2])
        confirmStop(h)
        XCTAssertEqual(services.state.lastVerified, prior)
        XCTAssertNil(services.state.lastAutomatic)
        XCTAssertEqual(services.state.failures, 2)
        XCTAssertEqual(services.state.retryAt, h.clock.date + 600)
        XCTAssertEqual(h.engine.storageRevision, 1)
    }

    func testRestoredMidBatchRequiresFreshOriginalThenStopFirst() async throws {
        let services = AutomationSpy()
        var h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 1, newest: 1)
        deliver(h, [1])
        confirmStop(h)
        startSync(h, oldest: 1, newest: 3)
        h.close()
        h = try Harness(root: h.root, services: services)
        h.radio.restore(UUID(), state: .connected)
        h.engine.launch()
        XCTAssertEqual(h.radio.restorationActions, [.ignore])
        h.radio.restore(device, state: .connected)
        XCTAssertEqual(h.radio.restorationActions.last, .drain)
        XCTAssertTrue(h.radio.commands.isEmpty)
        h.engine.wakeAutomatic(.foreground)
        h.radio.restore(device, state: .disconnected)
        h.radio.ready()
        XCTAssertEqual(h.radio.commands, [.stopBatch])
        h.radio.send(.wrote(.stopBatch))
        h.radio.send(.payload(offStatus(request: 1)))
        XCTAssertTrue(h.engine.recoveryNeeded)
        h.radio.send(.payload(offStatus(request: 2)))
        XCTAssertFalse(h.engine.recoveryNeeded)
        XCTAssertEqual(h.radio.commands, [.stopBatch, .status])
        XCTAssertEqual(h.radio.standing, device)
    }

    func testFreshRecoveryRestartsPendingOriginalWithoutWaitingForDisconnect() async throws {
        var h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 1, newest: 2)
        h.close()
        h = try Harness(root: h.root)
        h.radio.restore(device, state: .connecting)
        h.engine.launch()
        XCTAssertEqual(h.radio.restorationActions, [.restartPending])
        XCTAssertEqual(h.radio.connects, [device])
        h.radio.ready()
        XCTAssertEqual(h.radio.commands, [.stopBatch])
        XCTAssertTrue(h.engine.recoveryNeeded)
        XCTAssertEqual(KeeperLinkAction.decide(recorder: device, wanted: device,
                                              state: .disconnecting, fresh: true), .drain)
    }

    func testBothBackgroundExpirationsStopAutomaticBatchAndFinishRefreshOnce() async throws {
        for assertionExpires in [false, true] {
            let services = AutomationSpy()
            let h = try Harness(services: services)
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            h.engine.launch()
            startSync(h, oldest: 1, newest: 1)
            deliver(h, [1])
            confirmStop(h)
            var results: [Bool] = []
            h.engine.backgroundRefresh { success in
                if !assertionExpires {
                    XCTAssertEqual(h.radio.commands.last, .stopBatch)
                    XCTAssertEqual(h.engine.journal.active?.batchMayBeActive, true)
                }
                results.append(success)
            }
            XCTAssertNotNil(h.background.expiration)
            h.radio.send(.found(device, "Original"))
            h.radio.ready()
            h.radio.send(.payload(status(oldest: 1, newest: 3, request: UInt32(h.radio.commands.count))))
            deliver(h, [1])
            if assertionExpires { h.background.expiration?() } else { h.engine.expireRefresh() }
            if !assertionExpires { XCTAssertEqual(results, [false]) }
            XCTAssertTrue(h.engine.recoveryNeeded)
            XCTAssertEqual(h.radio.commands.last, .stopBatch)
            XCTAssertEqual(h.engine.phase, .stopping)
            h.engine.wakeAutomatic(.reconnect)
            confirmStop(h)
            XCTAssertEqual(results, [false])
            XCTAssertEqual(h.engine.lastOutcome?.missing, 2)
            XCTAssertNil(services.state.lastAutomatic)
        }
    }

    func testLockDuringAutomaticWriteStopsBeforeArchiveQueueDrains() async throws {
        let services = AutomationSpy()
        let work = BufferedWork()
        let h = try Harness(work: work, services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        startSync(h, oldest: 1, newest: 1)
        deliver(h, [1])
        confirmStop(h)
        h.engine.wakeAutomatic(.reconnect)
        h.radio.restore(device, state: .connected)
        h.radio.send(.payload(status(oldest: 1, newest: 3, request: UInt32(h.radio.commands.count))))
        work.hold = true
        deliver(h, [2])
        h.engine.setProtectedDataAvailable(false)
        XCTAssertEqual(h.radio.commands.last, .stopBatch)
        confirmStop(h)
        XCTAssertFalse(h.engine.recoveryNeeded)
        XCTAssertNil(services.state.lastAutomatic)
        work.drain()
        XCTAssertEqual(h.engine.lastOutcome?.result, .incomplete)
        XCTAssertEqual(h.engine.lastOutcome?.received, 1)
    }

    func testChargingExpirationWhileOpeningKeepsArchiveAvailableForNextWake() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let library = try XCTUnwrap(h.engine.library)
        let work = BufferedWork()
        work.hold = true
        let store = SyncJournalStore(directory: h.archiveRoot.deletingLastPathComponent(), policy: TestFilePolicy())
        let engine = SyncEngine(radio: FakeRadio(), store: store, library: nil, work: work, openArchive: { _ in library })
        var opens = 0
        engine.onArchiveNeedsScheduling = { _ in opens += 1 }
        let (entered, signal) = AsyncStream<Void>.makeStream()
        let expired = Task {
            signal.finish()
            return try await engine.archiveForProcessing()
        }
        for await _ in entered {}
        expired.cancel()
        do {
            _ = try await expired.value
            XCTFail("An expired charging wake must stop waiting for the archive")
        } catch is CancellationError {}
        XCTAssertNil(engine.library)
        work.drain()
        let reopened = try await engine.archiveForProcessing()
        XCTAssertTrue(reopened === library)
        XCTAssertEqual(opens, 1)
    }

    func testColdLockedArchiveWaitsForUnlockAndCoalescesPendingWake() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 1, newest: 1)
        deliver(h, [1])
        confirmStop(h)
        h.close()
        let store = SyncJournalStore(directory: h.archiveRoot.deletingLastPathComponent(), policy: TestFilePolicy())
        let work = BufferedWork()
        let radio = FakeRadio()
        let root = h.archiveRoot
        let engine = SyncEngine(radio: radio, store: store, library: nil, work: work, protectedDataAvailable: false,
                                openArchive: { available in
            try KeeperArchive(root: root, protectedDataAvailable: available, policy: TestFilePolicy())
        }, scheduler: h.scheduler, automation: AutoSyncScheduler(services: services))
        defer { engine.library?.archive.close() }
        work.hold = true
        engine.launch()
        var completions: [Bool] = []
        engine.backgroundRefresh { completions.append($0) }
        XCTAssertTrue(completions.isEmpty)
        work.drain()
        XCTAssertTrue(radio.commands.isEmpty)
        XCTAssertTrue(radio.lookups.isEmpty)
        XCTAssertEqual(radio.standing, device)
        XCTAssertEqual(completions, [false])
        engine.setProtectedDataAvailable(true)
        engine.wakeAutomatic(.foreground)
        XCTAssertEqual(radio.lookups, [device])
        radio.restore(device, state: .connected)
        XCTAssertEqual(radio.commands, [.status])
    }

    func testOptOutAndLegacyOnboardingSurviveLaunchWithoutPermissionPrompt() async throws {
        let legacy = try Harness()
        defer { try? FileManager.default.removeItem(at: legacy.root) }
        startSync(legacy, oldest: 1, newest: 1)
        deliver(legacy, [1])
        confirmStop(legacy)
        legacy.close()
        let services = AutomationSpy()
        var h = try Harness(root: legacy.root, services: services)
        h.engine.launch()
        XCTAssertEqual(h.radio.lookups, [device])
        XCTAssertEqual(services.permissionRequests, 0)
        h.engine.setAutomaticEnabled(false)
        h.close()
        h = try Harness(root: legacy.root, services: services)
        defer { h.close() }
        h.engine.launch()
        XCTAssertFalse(services.state.enabled)
        XCTAssertTrue(h.radio.lookups.isEmpty)
        XCTAssertNil(h.radio.standing)
        XCTAssertEqual(services.permissionRequests, 0)
    }

    func testAutomaticBackgroundExpirationBeforeStatusNeverStartsABatch() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        startSync(h, oldest: 1, newest: 1)
        deliver(h, [1])
        confirmStop(h)
        var completions: [Bool] = []
        h.engine.backgroundRefresh { completions.append($0) }
        h.background.expiration?()
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertFalse(h.engine.recoveryNeeded)
        XCTAssertEqual(completions, [false])
        XCTAssertEqual(h.radio.commands, [.status, .startBatch, .stopBatch, .status])
        // The recorder was never reached, so the expiration is not an automatic failure.
        XCTAssertEqual(services.state.failures, 0)
        XCTAssertNil(services.state.retryAt)
    }

    /// Out of range for hours: each refresh promotes the standing link and gives up on a
    /// pending connect, a search, or the background deadline. None of these is a failure.
    func testUnreachableAutomaticAttemptsNeverBackOffAndTheReturnConnectSyncsImmediately() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        startSync(h, oldest: 1, newest: 1)
        deliver(h, [1])
        confirmStop(h)
        XCTAssertEqual(h.radio.standing, device)
        // The synthetic status is 99% full, so the policy spacing is the five-minute floor.
        let spacing = try XCTUnwrap(h.engine.automation?.nextExpected).timeIntervalSince(h.clock.date)
        XCTAssertEqual(spacing, 300)
        for round in 0..<6 {
            h.clock.date += 3600
            var completions: [Bool] = []
            h.engine.backgroundRefresh { completions.append($0) }
            XCTAssertEqual(h.engine.phase, .finding, "round \(round)")
            switch round % 3 {
            case 0:
                // The promoted standby link is a pending connect that never completes.
                h.radio.send(.found(device, "Out of range"))
                XCTAssertEqual(h.engine.phase, .connecting)
                h.scheduler.fire()
            case 1: h.scheduler.fire()
            default: h.background.expiration?()
            }
            XCTAssertEqual(h.engine.phase, .idle, "round \(round)")
            // A timed-out check completed and found no recorder. Background time that ran out did not complete.
            XCTAssertEqual(completions, [round % 3 != 2], "round \(round)")
            XCTAssertEqual(services.state.failures, 0, "round \(round)")
            XCTAssertNil(services.state.retryAt, "round \(round)")
            XCTAssertTrue(h.engine.message.hasPrefix("Pendant not in range"), h.engine.message)
            XCTAssertEqual(h.radio.standing, device, "The standing reconnect stays armed")
            // Minimum spacing: the in-process check waits the policy interval, never a tight retry.
            XCTAssertEqual(h.engine.automation?.nextExpected, h.clock.date + spacing)
            XCTAssertEqual(h.scheduler.live?.seconds, spacing)
        }
        XCTAssertFalse(services.notifications.contains(.failures))
        XCTAssertNil(services.state.lastAutomatic)
        XCTAssertEqual(h.radio.commands, [.status, .startBatch, .stopBatch, .status])

        // A link that was already up when re-armed is not a return and does not restart the attempt.
        h.radio.onConnection?(device, .adopted)
        XCTAssertEqual(h.engine.phase, .idle)

        // The Pendant comes back: iOS completes the standing connect without the radio's own
        // returned flag. That is the only wake the recorder gives, so it must start a sync.
        h.clock.date += 600
        let lookups = h.radio.lookups.count
        h.radio.onConnection?(UUID(), .connected)
        XCTAssertEqual(h.engine.phase, .idle)
        h.radio.onConnection?(device, .connected)
        XCTAssertEqual(h.engine.phase, .finding)
        XCTAssertEqual(h.radio.lookups.count, lookups + 1)
        h.radio.restore(device, state: .connected)
        h.radio.send(.payload(status(oldest: 1, newest: 2, request: UInt32(h.radio.commands.count))))
        XCTAssertEqual(h.engine.phase, .receiving)
        deliver(h, [1, 2])
        confirmStop(h)
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(services.state.lastAutomatic, h.clock.date)
        XCTAssertEqual(h.engine.lastOutcome?.newPages, 1)

        // After a verified sync, an idle link reconnecting without loss is ordinary interval work again.
        h.clock.date += 60
        h.radio.onConnection?(device, .connected)
        XCTAssertEqual(h.engine.phase, .idle)
    }

    func testForegroundIsNotHeldByUnreachableAttemptsButRealFailuresStillBackOff() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        startSync(h, oldest: 1, newest: 1)
        deliver(h, [1])
        confirmStop(h)
        let spacing = try XCTUnwrap(h.engine.automation?.nextExpected).timeIntervalSince(h.clock.date)
        h.clock.date += 3600
        h.engine.wakeAutomatic(.refresh)
        XCTAssertEqual(h.engine.phase, .finding)
        h.scheduler.fire()
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(services.state.failures, 0)

        // Opening Keeper right after an unreachable attempt starts a check at once.
        h.engine.wakeAutomatic(.foreground)
        XCTAssertEqual(h.engine.phase, .finding)
        h.radio.send(.found(device, "Synthetic"))
        h.radio.ready()
        XCTAssertEqual(h.radio.commands.last, .status)
        // Connected, then no matching downloads-off reply: a real failure.
        h.scheduler.fire()
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(services.state.failures, 1)
        XCTAssertEqual(services.state.retryAt, h.clock.date + 300)

        // Real backoff still holds every automatic trigger, including a later connection.
        h.engine.wakeAutomatic(.foreground)
        XCTAssertEqual(h.engine.phase, .idle)
        h.clock.date += 120
        h.radio.onConnection?(device, .connected)
        XCTAssertEqual(h.engine.phase, .idle)

        for (round, delay) in [600.0, 1200, 2400].enumerated() {
            h.clock.date = try XCTUnwrap(services.state.retryAt)
            h.engine.wakeAutomatic(.foreground)
            XCTAssertEqual(h.engine.phase, .finding)
            h.radio.send(.found(device, "Synthetic"))
            h.radio.ready()
            h.radio.send(.failed("Pendant notifications unavailable."))
            XCTAssertEqual(h.engine.phase, .idle)
            XCTAssertEqual(services.state.failures, round + 2)
            XCTAssertEqual(services.state.retryAt, h.clock.date + delay)
        }
        XCTAssertEqual(services.notifications.filter { $0 == .failures }.count, 1)

        // An unreachable attempt after real failures neither escalates nor resets them.
        h.clock.date = try XCTUnwrap(services.state.retryAt)
        h.engine.wakeAutomatic(.refresh)
        h.scheduler.fire()
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(services.state.failures, 4)
        XCTAssertNil(services.state.retryAt, "An expired retry must not re-arm an immediate timer")
        XCTAssertEqual(h.engine.automation?.nextExpected, h.clock.date + spacing)
        XCTAssertEqual(services.notifications.filter { $0 == .failures }.count, 1)
    }

    /// A qualified engine whose last automatic attempt could not find the Pendant.
    private func unreachableHarness(_ services: AutomationSpy, file: StaticString = #filePath, line: UInt = #line) throws -> Harness {
        let h = try Harness(services: services)
        h.engine.launch()
        startSync(h, oldest: 1, newest: 1)
        deliver(h, [1])
        confirmStop(h)
        h.clock.date += 3600
        h.engine.wakeAutomatic(.refresh)
        XCTAssertEqual(h.engine.phase, .finding, file: file, line: line)
        h.scheduler.fire()
        XCTAssertEqual(h.engine.phase, .idle, file: file, line: line)
        XCTAssertEqual(services.state.lastUnreachable, h.clock.date, file: file, line: line)
        XCTAssertEqual(services.state.failures, 0, file: file, line: line)
        XCTAssertEqual(h.radio.standing, device, file: file, line: line)
        return h
    }

    /// Review finding: a return 10 s after an unreachable attempt was held as interval work, and the
    /// connected idle link never woke Keeper again.
    func testReturnSoonAfterAnUnreachableAttemptSyncsOnItsOnlyWake() async throws {
        let services = AutomationSpy()
        let h = try unreachableHarness(services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let missed = h.clock.date
        // Re-arming adopted a link that was already up. Nothing changed in range, so nothing restarts.
        h.radio.onConnection?(device, .adopted)
        XCTAssertEqual(h.engine.phase, .idle)
        // Ten seconds later iOS completes the pending standing connect. No later callback will come.
        h.clock.date += 10
        let lookups = h.radio.lookups.count
        h.radio.onConnection?(device, .connected)
        XCTAssertEqual(h.engine.phase, .finding)
        XCTAssertEqual(h.radio.lookups.count, lookups + 1)
        h.radio.restore(device, state: .connected)
        h.radio.send(.payload(status(oldest: 1, newest: 2, request: UInt32(h.radio.commands.count))))
        XCTAssertEqual(h.engine.phase, .receiving)
        deliver(h, [1, 2])
        confirmStop(h)
        XCTAssertEqual(services.state.lastAutomatic, missed + 10)
        XCTAssertNil(services.state.lastUnreachable)
        XCTAssertEqual(services.state.failures, 0)
    }

    /// Review finding: on a cold restore the standing link's callback replaced the pending launch wake
    /// while the archive opened, and the launch was then held as interval work.
    func testColdRestoreKeepsItsLaunchWakeWhenTheStandingLinkReportsDuringArchiveOpen() async throws {
        let services = AutomationSpy()
        let h = try unreachableHarness(services)
        defer { try? FileManager.default.removeItem(at: h.root) }
        h.close()
        h.clock.date += 10
        let store = SyncJournalStore(directory: h.archiveRoot.deletingLastPathComponent(), policy: TestFilePolicy())
        let work = BufferedWork()
        let radio = FakeRadio()
        let root = h.archiveRoot
        let engine = SyncEngine(radio: radio, store: store, library: nil, work: work, openArchive: { available in
            try KeeperArchive(root: root, protectedDataAvailable: available, policy: TestFilePolicy())
        }, scheduler: h.scheduler, automation: AutoSyncScheduler(services: services))
        defer { engine.library?.archive.close() }
        work.hold = true
        engine.launch()
        XCTAssertEqual(radio.standing, device)
        // State restoration hands back the link iOS reconnected while Keeper was not running.
        radio.onConnection?(device, .adopted)
        XCTAssertTrue(radio.lookups.isEmpty)
        work.drain()
        XCTAssertEqual(radio.lookups, [device])
        XCTAssertEqual(engine.phase, .finding)
    }

    /// A return reported while a refresh waits for the archive outlives that refresh's expiration.
    func testReturnDuringAnExpiredRefreshRunsOnceTheArchiveOpens() async throws {
        let services = AutomationSpy()
        let h = try unreachableHarness(services)
        defer { try? FileManager.default.removeItem(at: h.root) }
        h.close()
        h.clock.date += 10
        let store = SyncJournalStore(directory: h.archiveRoot.deletingLastPathComponent(), policy: TestFilePolicy())
        let work = BufferedWork()
        let radio = FakeRadio()
        let root = h.archiveRoot
        let engine = SyncEngine(radio: radio, store: store, library: nil, work: work, openArchive: { available in
            try KeeperArchive(root: root, protectedDataAvailable: available, policy: TestFilePolicy())
        }, scheduler: h.scheduler, automation: AutoSyncScheduler(services: services))
        defer { engine.library?.archive.close() }
        work.hold = true
        var completions: [Bool] = []
        engine.backgroundRefresh { completions.append($0) }
        XCTAssertTrue(completions.isEmpty)
        radio.onConnection?(device, .connected)
        engine.wakeAutomatic(.refresh)
        engine.expireRefresh()
        XCTAssertEqual(completions, [false])
        XCTAssertTrue(radio.lookups.isEmpty)
        work.drain()
        XCTAssertEqual(radio.lookups, [device])
        XCTAssertEqual(engine.phase, .finding)
    }

    /// Review finding: the connect timer also covers service discovery and notification setup. A physical
    /// connection that never becomes ready was recorded as out of range, so it never backed off.
    func testConfirmedConnectionWithoutGattReadinessIsARealFailure() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        startSync(h, oldest: 1, newest: 1)
        deliver(h, [1])
        confirmStop(h)
        h.clock.date += 3600
        var completions: [Bool] = []
        h.engine.backgroundRefresh { completions.append($0) }
        h.radio.send(.found(device, "Synthetic"))
        XCTAssertEqual(h.engine.phase, .connecting)
        h.radio.link()
        h.scheduler.fire()
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(completions, [false])
        XCTAssertEqual(h.engine.message, "The Pendant didn’t finish connecting.")
        XCTAssertEqual(services.state.failures, 1)
        XCTAssertEqual(services.state.retryAt, h.clock.date + 300)
        XCTAssertNil(services.state.lastUnreachable)

        // The same stall cut off by background time is a failure too.
        h.clock.date = try XCTUnwrap(services.state.retryAt)
        h.engine.wakeAutomatic(.refresh)
        h.radio.send(.found(device, "Synthetic"))
        h.radio.link()
        h.background.expiration?()
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(services.state.failures, 2)
        XCTAssertEqual(services.state.retryAt, h.clock.date + 600)
        XCTAssertNil(services.state.lastUnreachable)
        XCTAssertEqual(h.radio.commands, [.status, .startBatch, .stopBatch, .status])
    }

    /// Review finding: with 10 s of background time left, the return callback expired before any search,
    /// was recorded as out of range, and the connected standby link then stayed silent.
    func testShortBackgroundBudgetKeepsTheReturnWakeInsteadOfCallingItUnreachable() async throws {
        let services = AutomationSpy()
        let h = try unreachableHarness(services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let missed = h.clock.date
        h.clock.date += 120
        let lookups = h.radio.lookups.count
        let timers = h.scheduler.timers.count
        h.background.remainingBackgroundTime = 10
        h.radio.onConnection?(device, .connected)
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(h.radio.lookups.count, lookups)
        XCTAssertEqual(h.scheduler.timers.count, timers, "No retry timer: the wake waits for the next execution")
        XCTAssertNil(h.background.expiration, "The background assertion is released")
        XCTAssertEqual(services.state.lastUnreachable, missed)
        XCTAssertEqual(services.state.lastCheck, missed)
        XCTAssertEqual(services.state.failures, 0)

        // The next execution with time to search honors the return, here the in-process interval timer.
        h.clock.date += 30
        h.background.remainingBackgroundTime = 25
        h.engine.wakeAutomatic(.interval)
        XCTAssertEqual(h.engine.phase, .finding)
        XCTAssertEqual(h.radio.lookups.count, lookups + 1)
        h.radio.restore(device, state: .connected)
        h.radio.send(.payload(status(oldest: 1, newest: 2, request: UInt32(h.radio.commands.count))))
        XCTAssertEqual(h.engine.phase, .receiving)
        deliver(h, [1, 2])
        confirmStop(h)
        XCTAssertEqual(services.state.lastAutomatic, h.clock.date)
        XCTAssertNil(services.state.lastUnreachable)
    }

    /// Review finding: Bluetooth turned off during standby cleared the link silently, so the next
    /// search timed out as "not in range" and never backed off.
    func testBluetoothOffOrUnauthorizedIsARealProblemNotOutOfRange() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        startSync(h, oldest: 1, newest: 1)
        deliver(h, [1])
        confirmStop(h)
        let off = "Bluetooth is off or unavailable."
        let permission = "Bluetooth permission is off for Pendant Keeper. Turn it on in Settings › Pendant Keeper."
        h.radio.unavailable = off
        h.clock.date += 3600
        let lookups = h.radio.lookups.count
        var completions: [Bool] = []
        h.engine.backgroundRefresh { completions.append($0) }
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(h.radio.lookups.count, lookups)
        XCTAssertEqual(h.engine.message, off)
        XCTAssertEqual(completions, [false])
        XCTAssertEqual(services.state.failures, 1)
        XCTAssertEqual(services.state.retryAt, h.clock.date + 300)
        XCTAssertNil(services.state.lastUnreachable)

        // Permission revoked while a search waits: its timeout is not out of range either.
        h.radio.unavailable = nil
        h.clock.date = try XCTUnwrap(services.state.retryAt)
        h.engine.wakeAutomatic(.refresh)
        XCTAssertEqual(h.engine.phase, .finding)
        h.radio.unavailable = permission
        h.scheduler.fire()
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(h.engine.message, permission)
        XCTAssertEqual(services.state.failures, 2)
        XCTAssertNil(services.state.lastUnreachable)
    }

    func testRadioPowerProblemsAreSettledStatesOnly() async {
        XCTAssertEqual(KeeperRadioPower.unauthorized.problem, KeeperRadioPower.permissionOff)
        XCTAssertEqual(KeeperRadioPower.poweredOff.problem, KeeperRadioPower.off)
        XCTAssertEqual(KeeperRadioPower.unsupported.problem, KeeperRadioPower.off)
        for transient in [KeeperRadioPower.unknown, .resetting, .poweredOn] { XCTAssertNil(transient.problem) }
    }

    /// Review finding (round 3): `didFailToConnect` dropped its error, so a system connection timeout before
    /// the link was a failure. Only that code says the recorder never answered.
    func testOnlyASystemConnectionTimeoutCountsAsUnreachable() async {
        XCTAssertEqual(KeeperConnectFailure(domain: "CBErrorDomain", code: 6), .unreachable)
        // unknown, notConnected, operationCancelled, peripheralDisconnected, connectionFailed, unknownDevice,
        // peerRemovedPairingInformation, encryptionTimedOut, tooManyLEPairedDevices.
        for code in [0, 3, 5, 7, 10, 12, 14, 15, 16] {
            XCTAssertEqual(KeeperConnectFailure(domain: "CBErrorDomain", code: code), .problem, "CBError \(code)")
        }
        // ATT insufficient authentication and encryption, and the same number in another domain.
        for code in [5, 6, 15] { XCTAssertEqual(KeeperConnectFailure(domain: "CBATTErrorDomain", code: code), .problem) }
        XCTAssertEqual(KeeperConnectFailure(domain: nil, code: nil), .problem)
    }

    /// Review finding (PR 10 round 3, P2): after an out-of-range check, four CBErrorDomain code-14 `didFailToConnect`
    /// callbacks on the standing reconnect each reissued the connect after 5 s and never reached the scheduler.
    /// Only a connection timeout keeps the standing connect armed. A real fault is reported and not reissued.
    func testStandingReconnectReissuesOnlyForATimeoutAndReportsRealFaults() async {
        func failed(_ domain: String?, _ code: Int?, _ detail: String? = nil) -> KeeperStandbyLoss {
            .decide(failed: true, reconnecting: false, domain: domain, code: code, detail: detail)
        }
        XCTAssertEqual(failed("CBErrorDomain", 6, "The connection has timed out."), .reconnect(delay: 5))
        XCTAssertEqual(failed("CBErrorDomain", 14, "Peer removed pairing information."),
                       .report("Could not connect to the Pendant. (Peer removed pairing information.)"))
        for code in [0, 3, 5, 7, 10, 12, 15, 16] {
            XCTAssertEqual(failed("CBErrorDomain", code), .report("Could not connect to the Pendant."), "CBError \(code)")
        }
        for code in [5, 6, 15] { XCTAssertEqual(failed("CBATTErrorDomain", code), .report(KeeperConnectFailure.message(nil))) }
        XCTAssertEqual(failed(nil, nil), .report("Could not connect to the Pendant."))
        // An established standing link that drops is unchanged: reconnect at once, or leave the system's reconnect.
        XCTAssertEqual(KeeperStandbyLoss.decide(failed: false, reconnecting: false, domain: "CBErrorDomain", code: 14, detail: nil),
                       .reconnect(delay: nil))
        XCTAssertEqual(KeeperStandbyLoss.decide(failed: false, reconnecting: true, domain: nil, code: nil, detail: nil), .awaitSystem)
    }

    /// Review finding (PR 10 round 3, P2): pairing failures on the standing reconnect left zero failures, no retry
    /// and the stale not-in-range marker. The engine now treats them as a real failure, once per backoff window.
    func testPairingFaultOnTheStandingReconnectBacksOffOnceAndWaitsForTheRetry() async throws {
        let services = AutomationSpy()
        let h = try unreachableHarness(services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        XCTAssertEqual(h.engine.message, SyncEngine.notInRange)
        let reason = KeeperConnectFailure.message("Peer removed pairing information.")
        h.clock.date += 5
        let lookups = h.radio.lookups.count
        h.radio.onConnection?(device, .failed(reason))
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(h.radio.lookups.count, lookups)
        XCTAssertEqual(h.engine.message, reason)
        XCTAssertEqual(services.state.failures, 1)
        let retry = h.clock.date + 300
        XCTAssertEqual(services.state.retryAt, retry)
        XCTAssertNil(services.state.lastUnreachable)
        XCTAssertEqual(h.radio.standing, device)
        XCTAssertEqual(h.scheduler.live?.seconds, 300, "The next check is timed for the retry")

        // The reviewer's four repeats, while that retry is pending, add no delay and start nothing.
        for _ in 0..<4 {
            h.clock.date += 5
            h.radio.onConnection?(device, .failed(reason))
        }
        XCTAssertEqual(services.state.failures, 1)
        XCTAssertEqual(services.state.retryAt, retry)
        XCTAssertEqual(h.radio.lookups.count, lookups)
        XCTAssertFalse(services.notifications.contains(.failures))
        // A return before the retry is held by the backoff.
        h.radio.onConnection?(device, .returned)
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(h.radio.lookups.count, lookups)

        // The retry starts the next attempt. Its own pairing error counts, and a standing fault during the new
        // retry does not count again.
        h.clock.date = retry
        h.scheduler.fire()
        XCTAssertEqual(h.engine.phase, .finding)
        XCTAssertEqual(h.radio.lookups.count, lookups + 1)
        h.radio.send(.found(device, "Synthetic"))
        h.radio.send(.failed(reason))
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(services.state.failures, 2)
        XCTAssertEqual(services.state.retryAt, h.clock.date + 600)
        h.clock.date += 5
        h.radio.onConnection?(device, .failed(reason))
        XCTAssertEqual(services.state.failures, 2)
        XCTAssertEqual(services.state.retryAt, h.clock.date - 5 + 600)

        // Once that retry has passed, a fault counts again.
        h.clock.date += 600
        h.radio.onConnection?(device, .failed(reason))
        XCTAssertEqual(services.state.failures, 3)
        XCTAssertEqual(services.state.retryAt, h.clock.date + 1200)
    }

    /// Review finding (PR 11 round 3, P2/P3): when the standing connect may start after a refused fault. The
    /// refusal is saved with its retry. A connect issued before the retry waits for it, a refusal before the retry
    /// holds the connect, only the refused recorder is affected, and an ordinary failure leaves standby free.
    func testStandbyStartWaitsForARefusedConnectsRetryAndHoldsAfterAnEarlyRefusal() async {
        let services = AutomationSpy()
        services.state.enabled = true
        services.state.qualified = true
        services.state.requestedPermission = true
        let auto = AutoSyncScheduler(services: services)
        let t0 = Date(timeIntervalSince1970: 1_796_083_200)
        let other = UUID()
        XCTAssertEqual(auto.standbyStart(for: device, now: t0), .now, "Nothing refused")
        auto.standbyFailed(recorder: device, now: t0)
        XCTAssertEqual(services.state.failures, 1)
        XCTAssertEqual(services.state.retryAt, t0 + 300)
        XCTAssertTrue(services.refreshEnabled)
        XCTAssertEqual(services.refreshNotBefore, t0 + 300, "The background refresh is requested for the retry")
        XCTAssertEqual(auto.standbyStart(for: device, now: t0), .after(300))
        XCTAssertEqual(auto.standbyStart(for: device, now: t0 + 1), .after(299), "Power-on or a relaunch waits the rest")
        XCTAssertEqual(auto.standbyStart(for: other, now: t0 + 1), .now, "Only the refused recorder")
        // Refused again before the retry: the system did not wait. Held, not counted and no alert, however often.
        for second in 1...5 {
            auto.standbyFailed(recorder: device, now: t0 + Double(second))
            XCTAssertEqual(auto.standbyStart(for: device, now: t0 + Double(second)), .held)
        }
        XCTAssertEqual(services.state.failures, 1)
        XCTAssertEqual(services.state.retryAt, t0 + 300)
        XCTAssertTrue(services.notifications.isEmpty)
        XCTAssertEqual(auto.standbyStart(for: device, now: t0 + 299.9), .held)
        XCTAssertEqual(auto.standbyStart(for: device, now: t0 + 300), .now, "Released at the retry")
        // A refusal at the retry counts and starts the next, longer window.
        auto.standbyFailed(recorder: device, now: t0 + 300)
        XCTAssertEqual(services.state.failures, 2)
        XCTAssertEqual(auto.standbyStart(for: device, now: t0 + 300), .after(600))
        XCTAssertEqual(services.refreshNotBefore, t0 + 900)
        // The recorder answering clears it.
        auto.deferredForNewPages(now: t0 + 301)
        XCTAssertEqual(auto.standbyStart(for: device, now: t0 + 301), .now)
        // A refusal while an ordinary failure's retry is pending is not counted, but its connect waits for that retry.
        auto.failed(now: t0 + 400)
        let ordinary = try? XCTUnwrap(services.state.retryAt)
        XCTAssertEqual(auto.standbyStart(for: device, now: t0 + 401), .now, "An ordinary failure leaves standby free")
        let failures = services.state.failures
        auto.standbyFailed(recorder: device, now: t0 + 401)
        XCTAssertEqual(services.state.failures, failures)
        XCTAssertEqual(auto.standbyStart(for: device, now: t0 + 401), ordinary.map { KeeperStandbyStart.after($0.timeIntervalSince(t0 + 401)) })
        auto.setEnabled(false)
        XCTAssertEqual(auto.standbyStart(for: device, now: t0 + 401), .now, "Off: no standby to hold")

        XCTAssertEqual(KeeperStandbyStart.after(300).startDelay(5), 300)
        XCTAssertEqual(KeeperStandbyStart.after(3).startDelay(5), 5)
        XCTAssertEqual(KeeperStandbyStart.after(3).startDelay(nil), 3)
        XCTAssertEqual(KeeperStandbyStart.now.startDelay(5), 5)
        XCTAssertNil(KeeperStandbyStart.now.startDelay(nil))
        XCTAssertEqual(KeeperStandbyStart.after(12).reissueAfterRefusal, 12)
        XCTAssertNil(KeeperStandbyStart.held.reissueAfterRefusal)
        XCTAssertNil(KeeperStandbyStart.now.reissueAfterRefusal)
    }

    /// An attempt that promotes a standing connect still waiting for a refused fault's retry restarts it, so the
    /// owner's Sync now is not held until the retry. A restart never waits on the cancelled request.
    func testAnAttemptRestartsAStandingConnectThatWaitsForARefusedRetry() async {
        XCTAssertEqual(KeeperLinkAction.awaitConnection.adjusted(restarting: false, delayedStandby: true), .restartPending)
        XCTAssertEqual(KeeperLinkAction.awaitConnection.adjusted(restarting: false, delayedStandby: false), .awaitConnection)
        XCTAssertEqual(KeeperLinkAction.awaitConnection.adjusted(restarting: true, delayedStandby: false), .connect,
                       "A cancelled request's stale connecting state")
        XCTAssertEqual(KeeperLinkAction.restartPending.adjusted(restarting: true, delayedStandby: true), .connect)
        XCTAssertEqual(KeeperLinkAction.restartPending.adjusted(restarting: false, delayedStandby: true), .restartPending)
        for action in [KeeperLinkAction.adopt, .drain, .ignore, .connect] {
            for restarting in [false, true] {
                for delayed in [false, true] {
                    XCTAssertEqual(action.adjusted(restarting: restarting, delayedStandby: delayed), action)
                }
            }
        }
    }

    /// Review finding (PR 11 round 3, P2): after a refused connect, no pending request was left with CoreBluetooth,
    /// so if iOS granted Keeper no timer or refresh, expiry alone could not reissue it. The connect is now reissued
    /// at once with a start delay to the retry. That system-owned request is the recorder's way back.
    func testARefusedStandingConnectIsLeftWithTheSystemToStartAtTheRetry() async throws {
        let services = AutomationSpy()
        let h = try unreachableHarness(services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.clock.date += 5
        h.radio.refuseStanding(KeeperConnectFailure.message("Peer removed pairing information."))
        let retry = try XCTUnwrap(services.state.retryAt)
        XCTAssertEqual(retry, h.clock.date + 300)
        XCTAssertEqual(h.radio.standingConnects, [300], "Reissued at once, for the system to start at the retry")
        XCTAssertFalse(h.radio.standingHeld)
        XCTAssertEqual(services.refreshNotBefore, retry, "The refresh is also requested for the retry")
        XCTAssertEqual(h.engine.phase, .idle)

        // iOS grants nothing more: no timer, no refresh. An hour after the retry the recorder answers that request.
        let lookups = h.radio.lookups.count
        h.clock.date = retry + 3600
        h.background.remainingBackgroundTime = 30
        h.radio.onConnection?(device, .returned)
        XCTAssertEqual(h.engine.phase, .finding)
        XCTAssertEqual(h.radio.lookups.count, lookups + 1)
        XCTAssertEqual(h.radio.freshLookups.last, false)
    }

    /// Review finding (PR 11 round 3, P2): with the connect reissued at once, a recorder that keeps refusing could
    /// fail and wake Keeper in a loop if iOS started the request early. A refusal before the retry holds the connect
    /// instead. It does not count, alert, search or reissue, and power-on and re-arms leave it down.
    func testARefusalBeforeTheRetryHoldsTheConnectInsteadOfLooping() async throws {
        let services = AutomationSpy()
        let h = try unreachableHarness(services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        services.state.requestedPermission = true
        let reason = KeeperConnectFailure.message("Peer removed pairing information.")
        h.clock.date += 5
        h.radio.refuseStanding(reason)
        let retry = try XCTUnwrap(services.state.retryAt)
        XCTAssertEqual(h.radio.standingConnects, [300])
        let lookups = h.radio.lookups.count
        for _ in 0..<5 {
            h.clock.date += 1
            h.radio.refuseStanding(reason)
            XCTAssertTrue(h.radio.standingHeld)
        }
        XCTAssertEqual(h.radio.standingConnects, [300], "Not reissued again before the retry")
        XCTAssertEqual(services.state.failures, 1)
        XCTAssertEqual(services.state.retryAt, retry)
        XCTAssertFalse(services.notifications.contains(.failures))
        XCTAssertEqual(services.refreshNotBefore, retry)
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(h.engine.message, reason)
        h.radio.poweredOnWhileStanding()
        h.engine.wakeAutomatic(.foreground)
        h.engine.backgroundRefresh { _ in }
        h.radio.onConnection?(device, .returned)
        XCTAssertTrue(h.radio.standingHeld)
        XCTAssertEqual(h.radio.standingConnects, [300])
        XCTAssertEqual(h.radio.lookups.count, lookups)
        XCTAssertEqual(h.engine.phase, .idle)
    }

    /// Review finding (PR 11, P3, revised in round 3): Bluetooth power-on reissued the refused standing connect
    /// with 299 s of its pairing backoff left. A connect issued then still waits for the retry, and the foreground
    /// and a refresh before the retry keep the pending request.
    func testRefusedStandingConnectNeverStartsBeforeTheRetry() async throws {
        let services = AutomationSpy()
        let h = try unreachableHarness(services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.clock.date += 5
        h.radio.refuseStanding(KeeperConnectFailure.message("Peer removed pairing information."))
        let retry = try XCTUnwrap(services.state.retryAt)
        XCTAssertEqual(retry, h.clock.date + 300)
        let lookups = h.radio.lookups.count
        h.clock.date = retry - 299
        h.radio.poweredOnWhileStanding()
        XCTAssertEqual(h.radio.standingConnects, [300, 299], "Bluetooth returning during the backoff")
        h.clock.date = retry - 1
        h.engine.wakeAutomatic(.foreground)
        var outcomes: [Bool] = []
        h.engine.backgroundRefresh { outcomes.append($0) }
        XCTAssertEqual(outcomes, [true])
        XCTAssertEqual(h.radio.standingConnects, [300, 299], "A re-arm keeps the pending request")
        XCTAssertFalse(h.radio.standingHeld)
        XCTAssertEqual(h.radio.lookups.count, lookups)
        XCTAssertEqual(h.engine.phase, .idle)
    }

    /// Review finding (PR 11, P2): after a refusal left the standing connect down, the retry fired with 12 s of
    /// background time. The attempt was deferred, the connect stayed down and no timer was live, so the recorder's
    /// return could not wake Keeper. A connect is now down only when held after an early refusal. Whichever path
    /// observes the retry reissues it, whether or not it can search.
    func testHeldStandingConnectIsReissuedByWhicheverWakeFollowsTheRetry() async throws {
        let reason = KeeperConnectFailure.message("Peer removed pairing information.")
        for path in ["timer", "refresh", "foreground", "power-on"] {
            let services = AutomationSpy()
            let h = try unreachableHarness(services)
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            h.clock.date += 5
            h.radio.refuseStanding(reason)
            let retry = try XCTUnwrap(services.state.retryAt)
            XCTAssertEqual(retry, h.clock.date + 300)
            h.clock.date += 1
            h.radio.refuseStanding(reason)
            XCTAssertTrue(h.radio.standingHeld)
            XCTAssertEqual(h.radio.standingConnects, [300], path)
            XCTAssertNotNil(h.scheduler.live, path)
            let lookups = h.radio.lookups.count

            // The retry is observed with too little time to search.
            h.clock.date = retry
            h.background.remainingBackgroundTime = 12
            switch path {
            case "timer": h.scheduler.fire()
            case "refresh": h.engine.backgroundRefresh { _ in }
            case "foreground": h.engine.wakeAutomatic(.foreground)
            default: h.radio.poweredOnWhileStanding()
            }
            XCTAssertEqual(h.radio.standingConnects, [300, nil], "\(path) reissues the standing connect")
            XCTAssertFalse(h.radio.standingHeld, path)
            XCTAssertEqual(h.radio.lookups.count, lookups, "\(path): 12 s leaves no time to search")
            XCTAssertEqual(h.engine.phase, .idle)
            XCTAssertEqual(h.radio.standing, device)

            // The reissued connect completing is the recorder's return, and it syncs with enough time.
            h.clock.date += 30
            h.background.remainingBackgroundTime = 30
            h.radio.onConnection?(device, .returned)
            XCTAssertEqual(h.engine.phase, .finding, path)
            XCTAssertEqual(h.radio.lookups.count, lookups + 1, path)
            XCTAssertEqual(h.radio.freshLookups.last, false)
        }
    }

    /// Review finding (PR 11 round 3, P3): a relaunch restored the retry but not the refusal, so a new engine and
    /// adapter issued an immediate connect with 299 s left. The refusal is saved with the scheduler state. An
    /// ordinary failure still leaves standby free, and state saved before the refusal existed decodes.
    func testARelaunchHonorsASavedRefusalButNotAnOrdinaryFailure() async throws {
        let reason = KeeperConnectFailure.message("Peer removed pairing information.")
        for refusals in [0, 1, 2] {
            let services = AutomationSpy()
            let h = try unreachableHarness(services)
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            h.clock.date += 5
            // No refusal: an ordinary attempt's failure, which leaves the standing connect free.
            if refusals == 0 { h.engine.automation?.failed(now: h.clock.date) }
            for _ in 0..<refusals { h.radio.refuseStanding(reason) }
            let retry = try XCTUnwrap(services.state.retryAt)
            h.clock.date = retry - 299
            let saved = try JSONEncoder().encode(services.state)
            let relaunched = AutomationSpy()
            relaunched.state = try JSONDecoder().decode(AutoSyncScheduler.State.self, from: saved)
            let radio = FakeRadio()
            let engine = SyncEngine(radio: radio, store: SyncJournalStore(directory: h.archiveRoot.deletingLastPathComponent(),
                                                                         policy: TestFilePolicy()),
                                    library: h.engine.library, work: ImmediateWork(), background: FakeBackground(),
                                    scheduler: h.scheduler, automation: AutoSyncScheduler(services: relaunched))
            engine.launch()
            XCTAssertEqual(radio.standing, device, "\(refusals)")
            XCTAssertEqual(engine.phase, .idle)
            XCTAssertTrue(radio.lookups.isEmpty)
            XCTAssertEqual(relaunched.state.failures, 1)
            switch refusals {
            case 0:
                XCTAssertEqual(radio.standingStart(), .now, "An ordinary failure leaves standby free")
                XCTAssertNil(relaunched.refreshNotBefore)
            case 1:
                XCTAssertEqual(radio.standingStart(), .after(299), "The relaunched connect waits for the saved retry")
                XCTAssertEqual(relaunched.refreshNotBefore, retry, "Not 30 minutes out")
            default:
                XCTAssertEqual(radio.standingStart(), .held, "Refused before the retry: still held after a relaunch")
                XCTAssertEqual(relaunched.refreshNotBefore, retry)
            }
            radio.poweredOnWhileStanding()
            XCTAssertEqual(radio.standingConnects, refusals == 2 ? [] : [refusals == 1 ? 299 : nil])

            // State saved before the refusal existed decodes, as no refusal.
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? [String: Any])
            object.removeValue(forKey: "refusal")
            let legacy = try JSONDecoder().decode(AutoSyncScheduler.State.self,
                                                  from: JSONSerialization.data(withJSONObject: object))
            let legacyServices = AutomationSpy()
            legacyServices.state = legacy
            XCTAssertEqual(legacy.retryAt, retry)
            XCTAssertEqual(legacy.failures, 1)
            XCTAssertEqual(AutoSyncScheduler(services: legacyServices).standbyStart(for: device, now: h.clock.date), .now)
        }
    }

    /// Review finding (round 3): a system connection timeout before `.linked` recorded a failure, scheduled a
    /// five-minute retry, and held the recorder's return one second later.
    func testSystemConnectionTimeoutBeforeTheLinkIsOutOfRange() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        startSync(h, oldest: 1, newest: 1)
        deliver(h, [1])
        confirmStop(h)
        h.clock.date += 1800
        var completions: [Bool] = []
        h.engine.backgroundRefresh { completions.append($0) }
        h.radio.send(.found(device, "Synthetic"))
        XCTAssertEqual(h.engine.phase, .connecting)
        h.radio.send(.unreachable("The Pendant didn’t answer the connection request."))
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(completions, [true])
        XCTAssertEqual(h.engine.message, SyncEngine.notInRange)
        XCTAssertEqual(services.state.failures, 0)
        XCTAssertNil(services.state.retryAt)
        XCTAssertEqual(services.state.lastUnreachable, h.clock.date)
        XCTAssertEqual(h.radio.standing, device)
        // One second later the standing connect completes. That is the recorder's return, and it syncs.
        h.clock.date += 1
        let lookups = h.radio.lookups.count
        h.radio.onConnection?(device, .connected)
        XCTAssertEqual(h.engine.phase, .finding)
        XCTAssertEqual(h.radio.lookups.count, lookups + 1)
    }

    /// The reviewer's control: a pairing error before the link still backs off and holds the next connection.
    /// A system timeout reported after the physical link is a real failure too.
    func testPairingErrorAndPostLinkTimeoutStillBackOff() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        startSync(h, oldest: 1, newest: 1)
        deliver(h, [1])
        confirmStop(h)
        h.clock.date += 1800
        var completions: [Bool] = []
        h.engine.backgroundRefresh { completions.append($0) }
        h.radio.send(.found(device, "Synthetic"))
        h.radio.send(.failed("Could not connect to the Pendant. (Peer removed pairing information.)"))
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(completions, [false])
        XCTAssertEqual(services.state.failures, 1)
        XCTAssertEqual(services.state.retryAt, h.clock.date + 300)
        XCTAssertNil(services.state.lastUnreachable)
        h.clock.date += 1
        h.radio.onConnection?(device, .connected)
        XCTAssertEqual(h.engine.phase, .idle)

        h.clock.date = try XCTUnwrap(services.state.retryAt)
        h.engine.wakeAutomatic(.refresh)
        h.radio.send(.found(device, "Synthetic"))
        h.radio.link()
        h.radio.send(.unreachable("The Pendant didn’t answer the connection request."))
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(services.state.failures, 2)
        XCTAssertEqual(services.state.retryAt, h.clock.date + 600)
        XCTAssertNil(services.state.lastUnreachable)
    }

    /// Review finding (round 3): on a cold restore of a connected recorder, an overlapping refresh replaced the
    /// pending launch wake and its expiry cleared it, so the archive opened with zero lookups.
    func testRefreshExpiryKeepsAColdRestoreWakeWhileTheArchiveOpens() async throws {
        for link in [KeeperStandbyLink.adopted, .connected] {
            let services = AutomationSpy()
            let h = try unreachableHarness(services)
            defer { try? FileManager.default.removeItem(at: h.root) }
            h.close()
            h.clock.date += 2
            let store = SyncJournalStore(directory: h.archiveRoot.deletingLastPathComponent(), policy: TestFilePolicy())
            let work = BufferedWork()
            let radio = FakeRadio()
            let root = h.archiveRoot
            let engine = SyncEngine(radio: radio, store: store, library: nil, work: work, openArchive: { available in
                try KeeperArchive(root: root, protectedDataAvailable: available, policy: TestFilePolicy())
            }, scheduler: h.scheduler, automation: AutoSyncScheduler(services: services))
            defer { engine.library?.archive.close() }
            work.hold = true
            engine.launch()
            radio.onConnection?(device, link)
            XCTAssertTrue(radio.lookups.isEmpty)
            var completions: [Bool] = []
            engine.backgroundRefresh { completions.append($0) }
            engine.expireRefresh()
            XCTAssertEqual(completions, [false])
            XCTAssertTrue(radio.lookups.isEmpty)
            work.drain()
            XCTAssertEqual(radio.lookups, [device], "\(link)")
            XCTAssertEqual(engine.phase, .finding, "\(link)")
        }
    }

    /// Review finding (round 3): readings of 11.0001 s and then 10.9999 s let the first allow the attempt and the
    /// second expire it before radio.find. The return was spent and lastCheck advanced with zero lookups.
    func testOneBudgetReadingDecidesAndTimesTheReturnSearch() async throws {
        let services = AutomationSpy()
        let h = try unreachableHarness(services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let missed = h.clock.date
        h.clock.date += 3
        let lookups = h.radio.lookups.count
        // The reviewer's readings: the first leaves a 0.0001 s search, too short to say anything about range.
        // The wake is kept, nothing is recorded, and only one reading is taken.
        h.background.readings = [11.0001, 10.9999]
        h.radio.onConnection?(device, .connected)
        XCTAssertEqual(h.radio.lookups.count, lookups)
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(h.background.readings, [10.9999], "One reading per decision")
        XCTAssertEqual(services.state.lastCheck, missed)
        XCTAssertEqual(services.state.lastUnreachable, missed)
        XCTAssertNil(h.background.expiration)

        // The next wake with a usable search window spends the saved return, even an interval wake before spacing.
        // The deadline uses the same reading.
        h.background.readings = [16.5, 4]
        h.engine.wakeAutomatic(.interval)
        XCTAssertEqual(h.radio.lookups.count, lookups + 1, "The return is spent only on a dispatched search")
        XCTAssertEqual(h.engine.phase, .finding)
        XCTAssertEqual(h.background.readings, [4], "One reading per decision")
        XCTAssertEqual(services.state.lastCheck, missed)
        XCTAssertEqual(h.scheduler.live?.seconds ?? -1, 5.5, accuracy: 1e-6)
        // That search runs out of background time before any link. It searched long enough to count as a check.
        h.scheduler.fire()
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(services.state.lastUnreachable, h.clock.date)
        XCTAssertEqual(services.state.failures, 0)

        // A first reading just below the minimum window defers the wake without recording a check.
        h.clock.date += 3
        let deferred = h.radio.lookups.count
        let checked = services.state.lastCheck
        h.background.readings = [15.9999, 30]
        h.radio.onConnection?(device, .connected)
        XCTAssertEqual(h.radio.lookups.count, deferred)
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(services.state.lastCheck, checked)
        XCTAssertNil(h.background.expiration)
        h.engine.wakeAutomatic(.interval)
        XCTAssertEqual(h.radio.lookups.count, deferred + 1)
        XCTAssertEqual(h.engine.phase, .finding)
    }

    func testChargingAndOptionalDailyAudioSummaryCountOnlyNewAudio() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let packet = Data([0xb8]) + Data(repeating: 1, count: 39)
        let audio = message(3, message(2, message(4, packet) + scalar(11, 1)))
        let buffer = scalar(2, 3) + scalar(5, 1) + message(6, scalar(1, 1_750_000_000_000) + audio)
        for _ in 0..<2 {
            startSync(h, oldest: 1, newest: 1)
            deliver(h, [1], override: [1: buffer])
            confirmStop(h)
        }
        XCTAssertEqual(services.chargingRequests, 1)
        XCTAssertEqual(services.state.audioSeconds, 0.02, accuracy: 0.0001)
        XCTAssertTrue(services.summaries.isEmpty)
        let auto = try XCTUnwrap(h.engine.automation)
        auto.setDailyEnabled(true, now: h.clock.date)
        auto.addedAudio(seconds: 123, now: h.clock.date)
        auto.addedAudio(seconds: 60, now: h.clock.date + 86400)
        auto.setDailyEnabled(false, now: h.clock.date + 86400)
        XCTAssertEqual(services.summaries, [0, 2, 1, nil])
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

#if SWIFT_PACKAGE
@MainActor
private final class StorageSyncFixture {
    let h: Harness
    var writes: [UInt32] = []
    let high: UInt32 = 100

    init(root: URL? = nil, work: any ArchiveWork = ImmediateWork()) throws {
        h = try Harness(root: root, work: work, services: AutomationSpy())
        let clock = h.clock
        h.engine.makeFreeing = { library, notify in
            KeeperFreeing(testCoordinator: try StorageFreeingCoordinator(
                archive: library.archive, policy: PhoneStoragePolicy(), verifyAudio: { $0.classification == .audio },
                prepareBackup: {}, notify: notify, date: { clock.date }, uptime: { clock.date.timeIntervalSince1970 }))
        }
        h.radio.storageWriter = { [weak self] token in
            guard let self, let generation = h.radio.generation, let recorder = h.radio.connects.last else {
                throw StorageFreeingError.wrongConnection
            }
            let scope = try PageScope(device: recorder.uuidString, session: 3, epoch: KeeperArchive.epoch)
            try KeeperWriteBoundary.send(token, scope: scope, connection: generation, index: 123) { packet in
                XCTAssertThrowsError(try KeeperWriteBoundary.send(packet, index: 123) { _ in XCTFail("Raw ACK escaped") })
                writes.append(token.upTo)
            }
            XCTAssertThrowsError(try KeeperWriteBoundary.send(token, scope: scope, connection: generation, index: 124) { _ in
                XCTFail("The token was spent twice")
            })
        }
        h.engine.setStorageForeground(true)
        h.engine.setProtectedDataAvailable(true)
        h.engine.launch()
    }

    func until(_ message: String, _ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(6))
        while !predicate() {
            guard ContinuousClock.now < deadline else {
                XCTFail("\(message): phase \(h.engine.phase), \(h.engine.message), \(h.engine.storageFreeingNotice ?? "")")
                throw CocoaError(.userCancelled)
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    func reply(oldest: UInt32, newest: UInt32? = nil, request: UInt32? = nil) {
        let id = request ?? UInt32(h.radio.commands.count)
        let upper = newest ?? high
        h.radio.send(.payload(status(oldest: oldest, newest: upper, request: id,
                                     free: 1024 - UInt64(upper - oldest + 1), total: 1024)))
    }

    func connect(_ recorder: UUID = device) {
        if h.engine.phase == .choosing {
            h.radio.send(.found(recorder, "Synthetic"))
            h.engine.choose(recorder)
        } else {
            XCTAssertEqual(h.radio.lookups.last, recorder)
            h.radio.send(.found(recorder, "Synthetic"))
        }
        h.radio.ready()
    }

    func deliverAndStop(oldest: UInt32, deliveredThrough: UInt32? = nil, stopNewest: UInt32? = nil) {
        XCTAssertEqual(h.engine.phase, .receiving)
        let pages = (oldest...(deliveredThrough ?? high)).map { index in
            let packet = Data([0xb8]) + Data(repeating: UInt8(index), count: 39)
            let audio = message(3, scalar(1, 0) + message(2, message(4, packet) + scalar(11, 1)))
            return scalar(2, 3) + scalar(4, UInt64(index)) + scalar(5, UInt64(index))
                + message(6, scalar(1, 1_750_000_000_000) + audio)
        }
        h.radio.send(.payload(notification(pages)))
        XCTAssertEqual(h.engine.phase, .stopping)
        h.radio.send(.wrote(.stopBatch))
        reply(oldest: oldest, newest: stopNewest)
    }

    func initialSync() async throws {
        h.engine.syncNow()
        connect()
        reply(oldest: 1)
        deliverAndStop(oldest: 1)
        try await until("age verification") { self.h.engine.phase == .idle }
        XCTAssertTrue(writes.isEmpty)
        XCTAssertFalse(h.engine.storageTrialPassed)
        h.clock.date += 86401
    }

    func waitForGET(after count: Int) async throws -> UInt32 {
        try await until("fresh GET") { self.h.radio.commands.count > count && self.h.radio.commands.last == .status }
        return UInt32(h.radio.commands.count)
    }

    func reachPrewrite(oldest: UInt32, trial: Bool) async throws -> UInt32 {
        if trial { h.engine.startStorageTrial() } else { h.engine.wakeAutomatic(.foreground) }
        connect()
        reply(oldest: oldest)
        deliverAndStop(oldest: oldest)
        let n = h.radio.commands.count
        return try await waitForGET(after: n)
    }

    func passFirstTrial() async throws {
        try await initialSync()
        let pre = try await reachPrewrite(oldest: 1, trial: true)
        h.radio.send(.statusWritten(pre))
        reply(oldest: 1)
        try await until("trial submission") { self.writes == [32] }
        h.radio.send(.storageFreeWritten)
        let post = try await waitForGET(after: Int(pre))
        h.radio.send(.statusWritten(post))
        reply(oldest: 33)
        try await until("trial observation") { self.h.engine.phase == .receiving }
        deliverAndStop(oldest: 33)
        try await until("qualified") { self.h.engine.phase == .idle && self.h.engine.storageTrialPassed }
    }
}

@MainActor
final class StorageSyncIntegrationTests: XCTestCase, @unchecked Sendable {
    func testSwitchingRecordersScopesTrialAndAutomaticFreeing() async throws {
        let f = try StorageSyncFixture()
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let engine = f.h.engine
        try await f.passFirstTrial()
        let other = UUID()
        engine.chooseDifferentPendant()
        f.connect(other)
        XCTAssertFalse(engine.storageTrialPassed)
        f.reply(oldest: 1)
        f.deliverAndStop(oldest: 1)
        try await f.until("other recorder ready for trial") { engine.phase == .idle }
        XCTAssertTrue(engine.canStartStorageTrial)

        // Even mature pages on the second recorder cannot use the first recorder's pass.
        f.h.clock.date += 86401
        engine.syncNow()
        f.connect(other)
        f.reply(oldest: 1)
        f.deliverAndStop(oldest: 1)
        try await f.until("ordinary sync finished") { engine.phase == .idle }
        XCTAssertEqual(f.writes, [32])
        engine.setAutomaticStorageFreeing(false)
        engine.setAutomaticStorageFreeing(true)
        XCTAssertFalse(engine.ownerWantsStorageFreeing)

        engine.chooseDifferentPendant()
        f.connect(device)
        XCTAssertTrue(engine.storageTrialPassed)
        f.reply(oldest: 33)
        f.deliverAndStop(oldest: 33)
        try await f.until("qualified recorder ready") { engine.phase == .idle }
        XCTAssertFalse(engine.canStartStorageTrial)
        XCTAssertFalse(engine.ownerWantsStorageFreeing)
        engine.setAutomaticStorageFreeing(true)
        XCTAssertTrue(engine.ownerWantsStorageFreeing)
        XCTAssertEqual(f.writes, [32])
    }

    func testRecordingGrowthDuringSyncDefersFreeingButUnexplainedDeliveryLocksIt() async throws {
        let f = try StorageSyncFixture()
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let engine = f.h.engine
        try await f.passFirstTrial()

        f.h.clock.date += 601
        let prior = engine.automation?.state.lastVerified
        let priorAlert = engine.storageFreeingAlert
        engine.wakeAutomatic(.foreground)
        f.connect()
        f.reply(oldest: 33)
        f.deliverAndStop(oldest: 33, deliveredThrough: 101, stopNewest: 101)
        XCTAssertEqual(engine.phase, .idle)
        XCTAssertEqual(engine.storageFreeingAlert, priorAlert)
        XCTAssertTrue(engine.storageTrialPassed)
        XCTAssertFalse(engine.storagePending)
        XCTAssertEqual(f.writes, [32])
        XCTAssertEqual(engine.lastOutcome?.outsideWindow, 1)
        XCTAssertEqual(engine.automation?.state.lastVerified, prior)
        XCTAssertEqual(engine.automation?.state.lastCheck, f.h.clock.date)
        XCTAssertEqual(engine.automation?.state.failures, 0)

        engine.wakeAutomatic(.foreground)
        f.connect()
        f.reply(oldest: 33, newest: 101)
        XCTAssertEqual(engine.phase, .receiving)
        // Page 103 cannot be explained by the STOP status, even with growth to 102.
        f.deliverAndStop(oldest: 33, deliveredThrough: 103, stopNewest: 102)
        XCTAssertTrue(engine.storageFreeingAlert?.contains("locked") == true)
        XCTAssertFalse(engine.storageTrialPassed)
        XCTAssertFalse(engine.storagePending)
        XCTAssertEqual(f.writes, [32])
    }

    func testRecordingGrowthAtFollowingTrialStopStillLocksTheSubmittedTrial() async throws {
        let f = try StorageSyncFixture()
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let engine = f.h.engine
        try await f.initialSync()
        let pre = try await f.reachPrewrite(oldest: 1, trial: true)
        f.h.radio.send(.statusWritten(pre))
        f.reply(oldest: 1)
        try await f.until("trial submission") { f.writes == [32] }
        f.h.radio.send(.storageFreeWritten)
        let post = try await f.waitForGET(after: Int(pre))
        f.h.radio.send(.statusWritten(post))
        f.reply(oldest: 33)
        try await f.until("trial observation") { engine.phase == .receiving }
        f.deliverAndStop(oldest: 33, stopNewest: 101)
        try await f.until("post-write discrepancy settled") { engine.phase == .idle && !engine.storagePending }
        XCTAssertTrue(engine.storageFreeingAlert?.contains("locked") == true)
        XCTAssertFalse(engine.storageTrialPassed)
        XCTAssertEqual(f.writes, [32])
    }

    func testDisconnectDefersSyncAndReconciliationUntilFreeingJobUnwinds() async throws {
        for submitted in [false, true] {
            let f = try StorageSyncFixture()
            defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
            let engine = f.h.engine
            try await f.initialSync()
            let request = try await f.reachPrewrite(oldest: 1, trial: true)
            if submitted {
                f.h.radio.send(.statusWritten(request))
                f.reply(oldest: 1)
                try await f.until("pending write") { engine.storagePending }
            }
            let lookups = f.h.radio.lookups.count
            f.h.radio.drop()
            XCTAssertEqual(engine.phase, .idle)
            XCTAssertFalse(engine.canSync)
            engine.syncNow()
            engine.wakeAutomatic(.foreground)
            XCTAssertEqual(f.h.radio.lookups.count, lookups)
            try await f.until("queued wake") { engine.phase == .finding }
            XCTAssertEqual(f.h.radio.lookups.count, lookups + 1)
            XCTAssertEqual(f.h.radio.freshLookups.last, submitted)
            XCTAssertEqual(f.writes, submitted ? [32] : [])
        }
    }

    func testMaintenanceExcludesDeletionThroughExpirationAndRefusesReservedConnection() async throws {
        let queue = BufferedWork()
        let f = try StorageSyncFixture(work: queue)
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let engine = f.h.engine
        try await f.initialSync()
        XCTAssertEqual(engine.storageRevision, 1)
        queue.hold = true
        var maintenanceReturned = false
        let job = Task {
            defer { maintenanceReturned = true }
            return try await engine.backgroundStorageMaintenance(until: .distantFuture)
        }
        try await f.until("maintenance claimed the archive") { engine.maintainingStorage }
        XCTAssertFalse(engine.canStartStorageTrial)
        engine.startStorageTrial()
        let priorWrites = f.h.radio.commands
        engine.syncNow()
        XCTAssertEqual(f.h.radio.commands, priorWrites)
        job.cancel()
        await Task.yield()
        XCTAssertFalse(maintenanceReturned)
        XCTAssertTrue(engine.maintainingStorage)
        queue.drain()
        let completed = try await job.value
        XCTAssertFalse(completed)
        XCTAssertFalse(engine.maintainingStorage)
        XCTAssertTrue(engine.canStartStorageTrial)
        _ = try await f.reachPrewrite(oldest: 1, trial: true)
        let duringPlan = try await engine.backgroundStorageMaintenance(until: .distantFuture)
        XCTAssertFalse(duringPlan)
        XCTAssertFalse(engine.maintainingStorage)
        XCTAssertTrue(f.writes.isEmpty)
        f.h.radio.drop()
    }

    func testTrialAndAutomaticSyncUseLiveTokensAndReconcileWithoutResending() async throws {
        var fixture: StorageSyncFixture? = try StorageSyncFixture()
        let root = fixture!.h.root
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            let f = try XCTUnwrap(fixture)
            try await f.initialSync()
            // Even a mature, complete ordinary sync cannot write before the supervised trial.
            f.h.engine.syncNow()
            f.connect()
            f.reply(oldest: 1)
            f.deliverAndStop(oldest: 1)
            try await f.until("locked sync") { f.h.engine.phase == .idle }
            XCTAssertTrue(f.writes.isEmpty)
            let request = try await f.reachPrewrite(oldest: 1, trial: true)
            let generation = f.h.radio.generation
            f.reply(oldest: 1, request: request - 1)
            f.reply(oldest: 1)
            XCTAssertTrue(f.writes.isEmpty)
            f.h.radio.send(.statusWritten(request))
            try await f.until("trial submission") { f.writes == [32] }
            XCTAssertFalse(f.h.engine.storageTrialPassed)
            XCTAssertTrue(f.h.engine.storagePending)
            XCTAssertEqual(f.h.radio.commands.count, Int(request))
            f.h.radio.send(.storageFreeWritten)
            let post = try await f.waitForGET(after: Int(request))
            f.h.radio.send(.statusWritten(post))
            f.reply(oldest: 33)
            try await f.until("suffix observation") { f.h.engine.phase == .receiving }
            XCTAssertNotNil(f.h.engine.journal.active)
            f.deliverAndStop(oldest: 33)
            try await f.until("supervised confirmation") { f.h.engine.phase == .idle }
            XCTAssertEqual(generation, f.h.radio.generation)
            XCTAssertTrue(f.h.engine.storageTrialPassed)
            XCTAssertFalse(f.h.engine.storagePending)
            let cancelled = try await f.reachPrewrite(oldest: 33, trial: false)
            f.h.engine.setAutomaticStorageFreeing(false)
            f.h.radio.send(.statusWritten(cancelled))
            f.reply(oldest: 33)
            try await f.until("kill switch") { f.h.engine.phase == .idle }
            XCTAssertEqual(f.writes, [32])
            XCTAssertFalse(f.h.engine.ownerWantsStorageFreeing)
            XCTAssertFalse(f.h.engine.storagePending)
            f.h.engine.setAutomaticStorageFreeing(true)
            f.h.clock.date += 601
            let next = try await f.reachPrewrite(oldest: 33, trial: false)
            f.h.radio.send(.statusWritten(next))
            f.reply(oldest: 33)
            try await f.until("automatic submission") { f.writes == [32, 36] }
            f.h.radio.drop()
            try await f.until("disconnected") { f.h.engine.phase == .idle }
            XCTAssertTrue(f.h.engine.storagePending)
            f.h.close()
        }
        fixture = nil
        await Task.yield()
        // Restore a remembered selection that differs from the durable pending ACK.
        let other = UUID()
        let store = SyncJournalStore(directory: root.appending(path: "Support"), policy: TestFilePolicy())
        _ = try store.load()
        try store.remember(.init(id: other, name: "Other synthetic recorder"))
        let resumed = try StorageSyncFixture(root: root)
        defer { resumed.h.close() }
        XCTAssertTrue(resumed.h.engine.storagePending)
        XCTAssertEqual(resumed.h.engine.pendant?.id, other)
        XCTAssertFalse(resumed.h.engine.canStartStorageTrial)
        XCTAssertFalse(resumed.h.engine.storageTrialPassed)
        XCTAssertEqual(resumed.h.engine.phase, .finding)
        resumed.h.radio.send(.found(other, "Other synthetic recorder"))
        XCTAssertTrue(resumed.h.radio.connects.isEmpty)
        XCTAssertTrue(resumed.h.radio.commands.isEmpty)
        resumed.connect()
        let request = try await resumed.waitForGET(after: 0)
        resumed.h.radio.send(.statusWritten(request))
        resumed.reply(oldest: 37)
        try await resumed.until("relaunch reconciliation") { !resumed.h.engine.storagePending }
        XCTAssertTrue(resumed.writes.isEmpty)
        XCTAssertEqual(resumed.h.radio.commands, [.status])
        XCTAssertEqual(resumed.h.radio.connects, [device])
        XCTAssertTrue(resumed.h.engine.canStartStorageTrial)
    }

    func testRelaunchStopsInterruptedTrialObservationBeforeCheckingPendingIntent() async throws {
        let f = try StorageSyncFixture()
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        try await f.initialSync()
        let pre = try await f.reachPrewrite(oldest: 1, trial: true)
        f.h.radio.send(.statusWritten(pre))
        f.reply(oldest: 1)
        try await f.until("submission") { !f.writes.isEmpty }
        f.h.radio.send(.storageFreeWritten)
        let post = try await f.waitForGET(after: Int(pre))
        f.h.radio.send(.statusWritten(post))
        f.reply(oldest: 33)
        try await f.until("observation journaled") { f.h.engine.phase == .receiving }
        XCTAssertEqual(f.h.engine.journal.active?.batchMayBeActive, true)
        // Snapshot the durable files at the instant both journals are pending.
        let copy = f.h.root.deletingLastPathComponent().appending(path: UUID().uuidString)
        try FileManager.default.copyItem(at: f.h.root, to: copy)
        defer { try? FileManager.default.removeItem(at: copy) }
        f.h.radio.drop()
        let reopened = try StorageSyncFixture(root: copy)
        defer { reopened.h.close() }
        reopened.connect()
        XCTAssertEqual(reopened.h.radio.commands, [.stopBatch])
        reopened.h.radio.send(.wrote(.stopBatch))
        reopened.reply(oldest: 33)
        try await reopened.until("cleanup then reconciliation") { reopened.h.engine.phase == .finding }
        reopened.connect()
        let id = try await reopened.waitForGET(after: 2)
        reopened.h.radio.send(.statusWritten(id))
        reopened.reply(oldest: 33)
        try await reopened.until("interrupted observation locked") { reopened.h.engine.phase == .idle }
        XCTAssertEqual(reopened.h.radio.commands, [.stopBatch, .status, .status])
        XCTAssertFalse(reopened.h.engine.storageTrialPassed)
        XCTAssertFalse(reopened.h.engine.storagePending)
        XCTAssertTrue(reopened.writes.isEmpty)
    }

    func testMalformedMatchingStatusAbortsBeforeSubmission() async throws {
        let f = try StorageSyncFixture()
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        try await f.initialSync()
        let request = try await f.reachPrewrite(oldest: 1, trial: true)
        f.h.radio.send(.statusWritten(request))
        f.h.radio.send(.payload(offStatus(request: request))) // Correlated OFF, missing the required storage state.
        try await f.until("invalid status locked") { f.h.engine.phase == .idle && f.h.engine.storageFreeingAlert != nil }
        XCTAssertTrue(f.writes.isEmpty)
        XCTAssertFalse(f.h.engine.storageTrialPassed)
        XCTAssertFalse(f.h.engine.storagePending)
    }

    func testUnsolicitedPageOnReservedConnectionLocksAndPreservesBytes() async throws {
        let f = try StorageSyncFixture()
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        try await f.initialSync()
        let request = try await f.reachPrewrite(oldest: 1, trial: true)
        let unexpected = notification([page(101)])
        f.h.radio.send(.payload(unexpected))
        f.h.radio.send(.statusWritten(request))
        f.reply(oldest: 1)
        try await f.until("anomaly stopped trial") { f.h.engine.phase == .idle }
        XCTAssertTrue(f.writes.isEmpty)
        XCTAssertFalse(f.h.engine.storageTrialPassed)
        XCTAssertTrue(f.h.engine.storageFreeingAlert?.contains("101") == true)
        let evidence = try FileManager.default.contentsOfDirectory(at: f.h.archiveRoot.appending(path: "unverified"),
                                                                   includingPropertiesForKeys: nil)
        XCTAssertTrue(try evidence.contains { try Data(contentsOf: $0) == unexpected })
    }

    /// Review finding (PR 10 round 3, P2): with a storage request pending, a 12 s grant started a reconciliation
    /// search with about 1 s to look, and a 10 s grant started none, yet both pushed the next reconciliation five
    /// minutes out. The recorder's return a second later, with 30 s granted, then started nothing.
    func testShortGrantDefersReconciliationWithoutPushingItBack() async throws {
        for grant: Double in [12, 10, 15.9999] {
            let f = try StorageSyncFixture()
            defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
            let h = f.h
            try await f.initialSync()
            let request = try await f.reachPrewrite(oldest: 1, trial: true)
            h.radio.send(.statusWritten(request))
            f.reply(oldest: 1)
            try await f.until("pending request") { h.engine.storagePending }
            h.radio.drop()
            try await f.until("storage job relinquished the connection") { h.engine.canSync || h.engine.phase == .finding }
            if h.engine.phase == .finding { h.engine.backgroundTimeExpiring() }
            XCTAssertEqual(h.engine.phase, .idle)
            XCTAssertTrue(h.engine.storagePending)
            XCTAssertEqual(h.radio.standing, device)

            h.clock.date += 301
            h.background.remainingBackgroundTime = grant
            let writes = f.writes
            let lookups = h.radio.lookups.count
            h.engine.backgroundRefresh { _ in }
            XCTAssertEqual(h.radio.lookups.count, lookups, "\(grant) s leaves under five seconds to search")
            XCTAssertEqual(h.engine.phase, .idle)
            XCTAssertNil(h.background.expiration, "The background assertion is released")

            // The return a second later, with time to search, checks the original recorder before any sync.
            h.clock.date += 1
            h.background.remainingBackgroundTime = 30
            h.radio.onConnection?(device, .returned)
            XCTAssertEqual(h.radio.lookups.count, lookups + 1, "\(grant)")
            XCTAssertEqual(h.engine.phase, .finding)
            XCTAssertEqual(h.radio.lookups.last, device)
            XCTAssertEqual(h.radio.freshLookups.last, true, "A reconciliation search, not a sync")
            XCTAssertEqual(h.engine.message, "Checking the previous storage-free request…")
            XCTAssertEqual(h.scheduler.live?.seconds, 19, "The deadline uses the same single reading")

            // That search runs out of time. The five-minute spacing applies only now that one has started.
            h.scheduler.fire()
            XCTAssertEqual(h.engine.phase, .idle)
            h.clock.date += 1
            h.engine.wakeAutomatic(.reconnect)
            XCTAssertEqual(h.radio.lookups.count, lookups + 1)
            XCTAssertEqual(f.writes, writes)
            XCTAssertTrue(h.engine.storagePending)
        }
    }

    /// Review finding (PR 11, P2, and the Codex thread "Honor standby-failure backoff during pending
    /// reconciliation"): with a storage request pending, a pairing fault's backoff did not hold the automatic check.
    /// With no earlier check, no timer was armed and a refresh one second later searched. With a check due one
    /// second later and the retry 600 s out, the reconciliation timer fired after 1 s and searched. The owner's
    /// Sync now is not held.
    func testAutomaticReconciliationWaitsOutARealFaultBackoff() async throws {
        let f = try StorageSyncFixture()
        let h = f.h
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        try await f.initialSync()
        let request = try await f.reachPrewrite(oldest: 1, trial: true)
        h.radio.send(.statusWritten(request))
        f.reply(oldest: 1)
        try await f.until("pending request") { h.engine.storagePending }
        h.radio.drop()
        try await f.until("relinquished connection") { h.engine.canSync || h.engine.phase == .finding }
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertNil(h.scheduler.live, "No check has run, so none is spaced")
        let services = try XCTUnwrap(h.engine.automation)
        let reason = KeeperConnectFailure.message("Peer removed pairing information.")
        let writes = f.writes

        // No earlier check: the retry times the next one.
        h.radio.refuseStanding(reason)
        let firstRetry = try XCTUnwrap(services.state.retryAt)
        XCTAssertEqual(firstRetry, h.clock.date + 300)
        XCTAssertEqual(h.scheduler.live?.seconds, 300)
        h.clock.date += 1
        let lookups = h.radio.lookups.count
        h.engine.backgroundRefresh { _ in }
        h.engine.wakeAutomatic(.reconnect)
        XCTAssertEqual(h.radio.lookups.count, lookups, "Automatic checks wait for the retry")
        XCTAssertEqual(h.engine.phase, .idle)

        // The owner's Sync now checks at once.
        h.engine.syncNow()
        XCTAssertEqual(h.engine.phase, .finding)
        XCTAssertEqual(h.radio.lookups.count, lookups + 1)
        XCTAssertEqual(h.radio.freshLookups.last, true, "A reconciliation search")
        h.engine.cancel()
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(h.scheduler.live?.seconds, 300, "Five minutes after that check, after the retry")

        // A check due in 1 s and a new fault with its retry 600 s out: the later one times the next check.
        h.clock.date += 299
        h.radio.refuseStanding(reason)
        let retry = try XCTUnwrap(services.state.retryAt)
        XCTAssertEqual(retry, h.clock.date + 600)
        XCTAssertEqual(h.scheduler.live?.seconds, 600)
        h.clock.date += 1
        h.engine.wakeAutomatic(.interval)
        h.engine.backgroundRefresh { _ in }
        XCTAssertEqual(h.radio.lookups.count, lookups + 1, "The due check waits for the retry")

        // At the retry the timer checks the pending request, before any sync.
        h.clock.date = retry
        h.scheduler.fire()
        XCTAssertEqual(h.engine.phase, .finding)
        XCTAssertEqual(h.radio.lookups.count, lookups + 2)
        XCTAssertEqual(h.radio.freshLookups.last, true)
        XCTAssertEqual(h.engine.message, "Checking the previous storage-free request…")
        XCTAssertEqual(f.writes, writes)
        XCTAssertTrue(h.engine.storagePending)
    }

    /// Review finding (PR 11, P3): a refresh deferred for a short grant was spent twice when archive readiness
    /// started the check. The reconciliation search consumed it in `wake`, but `refreshSummary` kept it, so an
    /// ordinary sync search followed the check. Both paths now spend it on the one search.
    func testArchiveReadinessSpendsADeferredWakeOnlyOnce() async throws {
        for viaSummary in [false, true] {
            let f = try StorageSyncFixture()
            let h = f.h
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            try await f.initialSync()
            let request = try await f.reachPrewrite(oldest: 1, trial: true)
            h.radio.send(.statusWritten(request))
            f.reply(oldest: 1)
            try await f.until("pending request") { h.engine.storagePending }
            h.radio.drop()
            try await f.until("relinquished connection") { h.engine.canSync || h.engine.phase == .finding }
            if h.engine.phase == .finding { h.engine.backgroundTimeExpiring() }
            h.clock.date += 301
            let searches = h.radio.lookups.count
            h.background.remainingBackgroundTime = 12
            var outcomes: [Bool] = []
            h.engine.backgroundRefresh { outcomes.append($0) }
            XCTAssertEqual(outcomes, [true])
            XCTAssertEqual(h.radio.lookups.count, searches)
            h.background.remainingBackgroundTime = 30
            if viaSummary { h.engine.refreshSummary() } else { h.engine.wakeAutomatic(.interval) }
            XCTAssertEqual(h.radio.lookups.count, searches + 1)
            XCTAssertEqual(h.radio.freshLookups.last, true)
            let n = h.radio.commands.count
            f.connect()
            let status = try await f.waitForGET(after: n)
            h.radio.send(.statusWritten(status))
            f.reply(oldest: 1)
            try await f.until("reconciliation completed") {
                !h.engine.storagePending && (h.engine.canSync || h.engine.phase == .finding)
            }
            XCTAssertEqual(h.radio.lookups.count, searches + 1, "viaSummary \(viaSummary): one search for one wake")
            XCTAssertEqual(h.engine.phase, .idle)
        }
    }

    /// Review finding (PR 11 round 3, P3): when archive readiness deferred the pending reconciliation, the same
    /// callback went on to `wake` with the deferred refresh and read the remaining time again. Readings of 12 s then
    /// 11 s were both consumed, and readings of 12 s then 30 s started a search in that callback. The deferral is
    /// handled once, and the wake is kept for the next run with enough time.
    func testArchiveReadinessReadsADeferredReconciliationGrantOnce() async throws {
        for readings: [TimeInterval] in [[12, 11, 10], [12, 30, 30]] {
            let f = try StorageSyncFixture()
            let h = f.h
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            try await f.initialSync()
            let request = try await f.reachPrewrite(oldest: 1, trial: true)
            h.radio.send(.statusWritten(request))
            f.reply(oldest: 1)
            try await f.until("pending request") { h.engine.storagePending }
            h.radio.drop()
            try await f.until("relinquished connection") { h.engine.canSync || h.engine.phase == .finding }
            if h.engine.phase == .finding { h.engine.backgroundTimeExpiring() }
            h.clock.date += 301
            let searches = h.radio.lookups.count
            h.background.remainingBackgroundTime = 12
            h.engine.backgroundRefresh { _ in }
            XCTAssertEqual(h.radio.lookups.count, searches)
            h.background.readings = readings
            h.engine.refreshSummary()
            XCTAssertEqual(h.background.readings, Array(readings.dropFirst()), "\(readings): one reading per callback")
            XCTAssertEqual(h.radio.lookups.count, searches, "\(readings): the callback that deferred starts no search")
            XCTAssertEqual(h.engine.phase, .idle)
            // The kept wake checks the pending request on the next run with enough time.
            h.background.readings = []
            h.background.remainingBackgroundTime = 30
            h.engine.wakeAutomatic(.interval)
            XCTAssertEqual(h.radio.lookups.count, searches + 1, "\(readings)")
            XCTAssertEqual(h.radio.freshLookups.last, true, "A reconciliation search")
            XCTAssertEqual(h.engine.message, "Checking the previous storage-free request…")
        }
    }
}
#endif
