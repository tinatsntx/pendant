import Foundation
import Observation
#if SWIFT_PACKAGE
@_spi(KeeperStorageFreeing) @testable import PendantCore
#else
import PendantCore
#endif
import XCTest
#if canImport(Glibc)
import Glibc
#endif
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
    private(set) var searches: [KeeperLookup] = []
    var searchForeground = false
    var searchState = KeeperSearchState.scanning
    private(set) var connects: [UUID] = []
    private(set) var connected = false
    private(set) var connecting = false
    private(set) var cancellations = 0
    private(set) var retirements = 0
    var restored: (UUID, KeeperLinkState)?
    var restorationActions: [KeeperLinkAction] = []
    func restore(_ id: UUID, state: KeeperLinkState) {
        restored = (id, state)
        if let lookup = searches.last, let fresh = freshLookups.last {
            adoptRestored(wanted: lookup.wanted, fresh: fresh)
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
    func standby(_ id: UUID?, connected: @escaping (UUID, KeeperStandbyLink) -> Void) {
        standing = id
        onConnection = connected
    }
    func find(_ lookup: KeeperLookup, fresh: Bool) {
        searches.append(lookup)
        lookups.append(lookup.cachedID)
        freshLookups.append(fresh)
        adoptRestored(wanted: lookup.wanted, fresh: fresh)
    }
    func connect(_ id: UUID) { connects.append(id); connecting = true }
    /// Added to every request ID, so a test can reproduce the IDs a real recorder echoed.
    var requestBase: UInt32 = 0
    var lastRequest: UInt32 { requestBase + UInt32(commands.count) }
    /// A command whose GATT write throws once, as when the link fails mid-write.
    // Use a separate request range for clock writes so replay scripts can
    // keep their existing status IDs. Record the position in the command log.
    var failClock = false
    var clockResponse = WriteResponse.success
    var replyToClock = true
    private(set) var clocks: [(position: Int, packet: Data)] = []
    func writeClock(milliseconds: UInt64, register: (UInt32) -> Void) throws {
        guard connected, !failClock else { throw CoreError.conflict }
        let id = UInt32.max - UInt32(clocks.count)
        let packet = try KeeperWriteBoundary.clockPacket(milliseconds: milliseconds, index: id)
        try KeeperWriteBoundary.send(packet, index: id, clockMilliseconds: milliseconds) {
            clocks.append((commands.count, $0))
        }
        register(id)
        switch clockResponse {
        case .success: event?(.clockWritten)
        case .failure: event?(.clockWriteFailed); return
        case .held: break
        }
        if replyToClock { event?(.payload(message(6, scalar(1, UInt64(id))))) }
    }

    var failingWrite: KeeperCommand?
    func write(_ command: KeeperCommand) throws -> UInt32 {
        guard connected else { throw CoreError.conflict }
        if command == failingWrite { failingWrite = nil; throw CoreError.conflict }
        beforeWrite?(command)
        commands.append(command)
        if command == .startBatch { startResponsePending = true }
        return lastRequest
    }
    /// How the Pendant answers the START write. As with `KeeperBluetooth`, the GATT write response arrives later
    /// than the write: `.success` as `.wrote(.startBatch)` and `.failure` as `.failed`, each just before the next
    /// event or notification a test delivers. `.held` waits for `respondToStart`.
    enum WriteResponse { case success, failure, held }
    var startResponse = WriteResponse.success
    private(set) var startResponsePending = false
    func respondToStart(_ response: WriteResponse? = nil) {
        guard startResponsePending else { return }
        startResponsePending = false
        switch response ?? startResponse {
        case .success: event?(.wrote(.startBatch))
        case .failure: event?(.failed("Pendant write failed: synthetic write error."))
        case .held: startResponsePending = true
        }
    }
    private func deliverDueStartResponse() {
        if startResponse != .held { respondToStart() }
    }
    /// The connection's fragment reassembler, as in `KeeperBluetooth`. Only `notify` feeds it.
    private var assembler = FragmentReassembler(allowUnindexedSingle: true)
    private(set) var partialDiscards = 0
    private(set) var droppedPartials: [FragmentReassembler.Unfinished] = []
    @discardableResult func discardPartialMessages() -> [FragmentReassembler.Unfinished] {
        partialDiscards += 1
        let dropped = closedPartials + assembler.discardUnfinished()
        closedPartials = []
        droppedPartials += dropped
        return dropped
    }
    var unfinishedMessages: [FragmentReassembler.Unfinished] { closedPartials + assembler.unfinished }
    /// As in `KeeperBluetooth`: open messages a closed link dropped, until the engine is told of them.
    private var closedPartials: [FragmentReassembler.Unfinished] = []
    private var currentNotificationConsumed = false
    func consumeCurrentNotification() { currentNotificationConsumed = true }
    /// One GATT notification through the connection's reassembler, mirroring `KeeperBluetooth`: the raw
    /// `.notified` count first, before the reassembler sees it, then whatever the reassembler made of it.
    func notify(_ packet: Data) {
        deliverDueStartResponse()
        currentNotificationConsumed = false
        event?(.notified(packet.count))
        guard connected, !currentNotificationConsumed else { currentNotificationConsumed = false; return }
        do {
            guard let message = try assembler.receive(packet) else { return }
            event?(.payload(message))
        } catch {
            event?(.invalidPayload(packet, "Invalid Pendant fragment (\(error)). \(Fragment.headerDescription(packet))"))
        }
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
        clear()
    }
    private func clear() {
        startResponsePending = false
        connecting = false
        connected = false
        closedPartials += assembler.discardUnfinished()
        assembler = FragmentReassembler(allowUnindexedSingle: true)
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
    func send(_ e: KeeperRadioEvent) {
        if case .wrote(.startBatch) = e { startResponsePending = false } else { deliverDueStartResponse() }
        event?(e)
    }
    /// Simulates the link dropping without a disconnect request from the app.
    func drop(detail: String? = nil) {
        clear()
        event?(.disconnected(nil, detail: detail))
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

/// Records whether each backup-exclusion call (part of every durable diagnostics write) ran on the main thread.
private final class ThreadRecordingPolicy: KeeperFilePolicy, @unchecked Sendable {
    private let lock = NSLock()
    private var mainThread: [Bool] = []
    private var fail = false
    var calls: [Bool] { lock.withLock { mainThread } }
    var failing: Bool {
        get { lock.withLock { fail } }
        set { lock.withLock { fail = newValue } }
    }
    var journalProtection: Data.WritingOptions { [] }
    func excludeFromBackup(_ directory: URL) throws {
        let shouldFail = lock.withLock { () -> Bool in
            mainThread.append(Thread.isMainThread)
            return fail
        }
        if shouldFail { throw CocoaError(.fileWriteNoPermission) }
    }
}

/// A file policy whose backup exclusion can be made to fail, so a durable write fails, without a lock-up.
private final class SwitchablePolicy: KeeperFilePolicy, @unchecked Sendable {
    private let lock = NSLock()
    private var fail = false
    var failing: Bool {
        get { lock.withLock { fail } }
        set { lock.withLock { fail = newValue } }
    }
    var journalProtection: Data.WritingOptions { [] }
    func excludeFromBackup(_ directory: URL) throws {
        if failing { throw CocoaError(.fileWriteNoPermission) }
    }
}

@MainActor private final class BufferedWork: ArchiveWork {
    var hold = false
    var nextError: Error?
    private var pending: [() -> Void] = []
    var pendingCount: Int { pending.count }
    func submit<T: Sendable>(_ operation: @escaping @Sendable () throws -> T,
                             then: @escaping @MainActor @Sendable (Result<T, Error>) -> Void) {
        let run = { [failure = nextError] in
            then(Result {
                if let failure { throw failure }
                return try operation()
            })
        }
        nextError = nil
        if hold { pending.append(run) } else { run() }
    }
    func drain() {
        while !pending.isEmpty { runNext() }
        hold = false
    }
    func runNext() { pending.removeFirst()() }
}

/// Holds the next operation submitted (an export) apart from the rest, as if the export ran beside them: a sync can
/// then reach its stop while the export still reads the archive. `hold` buffers the others, as `BufferedWork` does.
@MainActor private final class ExportHeldWork: ArchiveWork {
    var holdNext = false
    var hold = false
    private var held: (() -> Void)?
    private var pending: [() -> Void] = []
    func submit<T: Sendable>(_ operation: @escaping @Sendable () throws -> T,
                             then: @escaping @MainActor @Sendable (Result<T, Error>) -> Void) {
        let run = { then(Result(catching: operation)) }
        if holdNext { holdNext = false; held = run } else if hold { pending.append(run) } else { run() }
    }
    func drain() {
        while !pending.isEmpty { pending.removeFirst()() }
        hold = false
    }
    func release() { let run = held; held = nil; run?() }
}

private struct ImmediateWork: ArchiveWork {
    @MainActor func submit<T: Sendable>(_ operation: @escaping @Sendable () throws -> T,
                                        then: @escaping @MainActor @Sendable (Result<T, Error>) -> Void) {
        then(Result(catching: operation))
    }
}

@MainActor private final class FailureSwitch { var failing = false }

/// Fails chosen durable writes: the sync journal's (its temporary file's backup exclusion) or the archive's capture-time
/// provenance mark, a write every first capture of a sync makes once its mark is missing.
private final class FaultPolicy: KeeperFilePolicy, @unchecked Sendable {
    private let lock = NSLock()
    private var journal = false
    private var provenance = false
    var failJournal: Bool {
        get { lock.withLock { journal } }
        set { lock.withLock { journal = newValue } }
    }
    var failProvenance: Bool {
        get { lock.withLock { provenance } }
        set { lock.withLock { provenance = newValue } }
    }
    var journalProtection: Data.WritingOptions { [] }
    func excludeFromBackup(_ directory: URL) throws {
        // The journal's temporary file, prepared inside `Support` (the archive's own folder there is not failed).
        if failJournal, directory.deletingLastPathComponent().lastPathComponent == "Support",
           directory.lastPathComponent != "Archive" { throw CocoaError(.fileWriteNoPermission) }
        if failProvenance, directory.path.contains("/" + KeeperArchive.provenanceFolder + "/") {
            throw CocoaError(.fileWriteNoPermission)
        }
    }
}

/// Fails only the chosen write inside `Support`, before its rename: the journal, the recorder's file or a setting.
private final class NthWritePolicy: KeeperFilePolicy, @unchecked Sendable {
    private let lock = NSLock()
    private var left = 0
    /// The number of the write to fail, counted from now. 0 fails none, and it is 0 again once the write failed.
    var failing: Int {
        get { lock.withLock { left } }
        set { lock.withLock { left = newValue } }
    }
    var journalProtection: Data.WritingOptions { [] }
    func excludeFromBackup(_ directory: URL) throws {
        guard directory.deletingLastPathComponent().lastPathComponent == "Support",
              directory.lastPathComponent != "Archive" else { return }
        try lock.withLock {
            guard left > 0 else { return }
            left -= 1
            if left == 0 { throw CocoaError(.fileWriteNoPermission) }
        }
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
    /// Like UIKit's assertion: a no-op while one is held, so the first handler stays in effect.
    func begin(expiration: @escaping @MainActor () -> Void) {
        guard self.expiration == nil else { return }
        self.expiration = expiration
    }
    func end() { expiration = nil }
}

@MainActor
private final class AutomationSpy: KeeperAutomationServices {
    var isInBackground = false
    var state = AutoSyncScheduler.State()
    var notifications: [AutoSyncScheduler.Alert] = []
    var permissionRequests = 0
    var chargingRequests = 0
    var refreshEnabled = false
    var summaries: [Int?] = []
    var reopenReminders: [TimeInterval?] = []

    func load() -> AutoSyncScheduler.State { state }
    func save(_ state: AutoSyncScheduler.State) { self.state = state }
    func requestNotifications() { permissionRequests += 1 }
    func notify(_ alert: AutoSyncScheduler.Alert) { notifications.append(alert) }
    func setRefreshEnabled(_ enabled: Bool) { refreshEnabled = enabled }
    func scheduleProcessing() { chargingRequests += 1 }
    func dailySummary(minutes: Int?, day: Date) { summaries.append(minutes) }
    func setReopenReminder(after delay: TimeInterval?) { reopenReminders.append(delay) }
}

@MainActor
private struct Harness {
    let root: URL
    let radio = FakeRadio()
    let scheduler = ManualScheduler()
    var clock: Clock { scheduler.clock }
    let background = FakeBackground()
    let engine: SyncEngine

    let store: SyncJournalStore

    /// `afterJournalWrite` is installed before the engine loads the journal, so it sees every write of this launch.
    /// `cold` launches as `SyncEngine.live` does: no archive yet, opened on `work`.
    init(root: URL? = nil, policy: any KeeperFilePolicy = TestFilePolicy(), work: any ArchiveWork = ImmediateWork(),
         services: AutomationSpy? = nil, diagnosticsWork: any ArchiveWork = ImmediateWork(),
         afterJournalWrite: ((SyncJournal) -> Void)? = nil, cold: Bool = false,
         revokePermit: (@MainActor () throws -> Void)? = nil, reusing existing: KeeperArchive? = nil) throws {
        let base = root ?? FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "PendantKeeper-" + UUID().uuidString)
        self.root = base
        let clock = scheduler.clock
        let archiveRoot = base.appending(path: "Support/Archive")
        let library: KeeperArchive?
        let openArchive: (@Sendable (Bool) throws -> KeeperArchive)?
        if cold {
            library = nil
            openArchive = { available in
                try KeeperArchive(root: archiveRoot, protectedDataAvailable: available, policy: policy, now: { clock.date })
            }
        } else {
            library = try existing ?? KeeperArchive(root: archiveRoot, protectedDataAvailable: true, policy: policy, now: { clock.date })
            openArchive = nil
        }
        let journalStore = SyncJournalStore(directory: base.appending(path: "Support"), policy: policy, now: { clock.date })
        #if SWIFT_PACKAGE
        journalStore.afterCommit = afterJournalWrite
        #endif
        store = journalStore
        engine = SyncEngine(radio: self.radio, store: journalStore,
                            library: library, work: work, openArchive: openArchive, background: self.background, scheduler: scheduler,
                            automation: services.map { AutoSyncScheduler(services: $0) }, diagnosticsWork: diagnosticsWork,
                            revokePermit: revokePermit)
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

/// By default the free-page count agrees with the bounds: one occupied slot per reported index.
private func status(oldest: UInt32, newest: UInt32, request: UInt32?, mode: UInt64? = 0, hasAllFields: Bool? = true,
                    free: UInt64? = nil, total: UInt64 = 100_000, session: UInt32 = 3, recordingMode: UInt64? = nil) -> Data {
    let free = free ?? total - (newest >= oldest ? UInt64(newest - oldest) + 1 : 0)
    let storage = scalar(1, UInt64(oldest)) + scalar(2, UInt64(newest)) + scalar(3, UInt64(session)) + scalar(4, free) + scalar(5, total)
    var content = message(5, storage)
    if let mode { content += scalar(6, mode) }
    if let recordingMode { content += message(7, scalar(1, recordingMode)) }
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

/// Printable text spread over enough different bytes to trigger the legacy heuristic.
private func syntheticDeviceLog() -> Data {
    let text = Data((32...126).map(UInt8.init))
    return message(10, message(1, text + text))
}

// MARK: - Flow helpers

@MainActor
private func startSync(_ h: Harness, oldest: UInt32, newest: UInt32, free: UInt64? = nil, total: UInt64 = 100_000,
                       session: UInt32 = 3, timeOutClock: Bool = false, file: StaticString = #filePath, line: UInt = #line) {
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
    h.radio.send(.payload(status(oldest: oldest, newest: newest, request: UInt32(h.radio.commands.count), free: free, total: total,
                                 session: session)))
    if timeOutClock {
        XCTAssertEqual(h.engine.phase, .checkingStatus, file: file, line: line)
        h.scheduler.fire()
    }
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
    @MainActor
    func testClockAfterValidOffBeforeStartOncePerLinkAndFailureIsNonfatal() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        for turn in 0...3 {
            h.radio.failClock = turn == 3
            h.radio.clockResponse = turn == 1 ? .failure : .success
            h.radio.replyToClock = turn == 0
            startSync(h, oldest: 1, newest: 3, timeOutClock: turn == 2)
            XCTAssertEqual(h.radio.clocks.map(\.position), Array([1, 5, 9].prefix(turn + 1)))
            if turn == 0 {
                let expected = try CommandPolicy.setTime(milliseconds: UInt64(h.clock.date.timeIntervalSince1970 * 1000))
                    .encode(messageIndex: .max, requestID: UInt64(UInt32.max))
                XCTAssertEqual(h.radio.clocks.first?.packet, expected)
            }
            deliver(h, [1, 2, 3])
            confirmStop(h)
            XCTAssertEqual(h.engine.lastOutcome?.received, 3)
            let events = h.engine.diagnostics.bluetoothEvents ?? []
            XCTAssertEqual(events.filter { $0.detail == "Pendant clock write failed." }.count, [0, 1, 1, 2][turn])
            XCTAssertEqual(events.filter { $0.detail.contains("No Pendant clock reply") }.count, turn >= 2 ? 1 : 0)
        }
    }

    /// During a pause whose clock changed, the Pendant's clock stays, and the rest of the sync is as with a clock write.
    /// With nothing known, no such pause, or after Resume, the clock is set.
    func testClockIsLeftAloneOnlyWhileThePauseSaysSo() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        let skipped = "Skipped Pendant clock update for this sync."
        var sent: [[KeeperCommand]] = []
        for (turn, answer) in [nil, false, true, false].enumerated() {
            var asked: [Date] = []
            if let answer { h.engine.leavesPendantClock = { asked.append($0); return answer } }
            let before = h.radio.commands.count, clocks = h.radio.clocks.count
            startSync(h, oldest: 1, newest: 3)
            deliver(h, [1, 2, 3])
            confirmStop(h)
            sent.append(Array(h.radio.commands[before...]))
            XCTAssertEqual(asked.count, answer == nil ? 0 : 1)
            XCTAssertEqual(h.radio.clocks.count - clocks, answer == true ? 0 : 1, "sync \(turn)")
            XCTAssertEqual(h.engine.phase, .idle)
            XCTAssertEqual(h.engine.lastOutcome?.received, 3)
            XCTAssertEqual((h.engine.diagnostics.bluetoothEvents ?? []).filter { $0.detail == skipped }.count, turn >= 2 ? 1 : 0)
        }
        XCTAssertEqual(sent[0], [.status, .startBatch, .stopBatch, .status])
        XCTAssertEqual(Set(sent.map { "\($0)" }).count, 1)
        XCTAssertFalse(skipped.localizedCaseInsensitiveContains("pause"))
    }

    /// The iPhone's clock can change between picking the time and asking: what is asked about is what is sent.
    func testTheClockQuestionIsAboutTheTimeSent() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        let picked = h.clock.date
        var asked: [Date] = []
        h.engine.leavesPendantClock = { date in
            asked.append(date)
            h.clock.date = picked.addingTimeInterval(1)
            return false
        }
        startSync(h, oldest: 1, newest: 3)
        XCTAssertEqual(asked, [picked])
        let expected = try CommandPolicy.setTime(milliseconds: UInt64(picked.timeIntervalSince1970 * 1000))
            .encode(messageIndex: .max, requestID: UInt64(UInt32.max))
        XCTAssertEqual(h.radio.clocks.map(\.packet), [expected])
    }

    func testClockWaitCancelsOnEndEvenIfTheReplyAndTimerArriveLater() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.radio.replyToClock = false
        h.engine.syncNow()
        h.radio.send(.found(device, "Synthetic"))
        h.engine.choose(device)
        h.radio.ready()
        h.radio.send(.payload(status(oldest: 1, newest: 2, request: h.radio.lastRequest)))
        XCTAssertEqual(h.radio.clocks.count, 1)
        let event = h.radio.event
        let timer = try XCTUnwrap(h.scheduler.live)
        h.engine.cancel()
        XCTAssertTrue(timer.cancelled)
        event?(.payload(message(6, scalar(1, UInt64(UInt32.max)))))
        timer.action()
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(h.radio.commands, [.status])
        XCTAssertNil(h.engine.journal.active)
    }

    func testClockSkipsInvalidPhoneTimeAndRecoversMissingWriteCallbackOnFreshLink() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        h.clock.date = Date(timeIntervalSince1970: 1_577_836_799)
        startSync(h, oldest: 1, newest: 1)
        XCTAssertTrue(h.radio.clocks.isEmpty)
        deliver(h, [1])
        confirmStop(h)
        h.clock.date = Date(timeIntervalSince1970: 1_796_083_200)
        h.radio.clockResponse = .held
        h.engine.syncNow()
        h.radio.send(.found(device, "Synthetic"))
        h.radio.ready()
        h.radio.send(.payload(status(oldest: 1, newest: 2, request: h.radio.lastRequest)))
        XCTAssertEqual(h.engine.phase, .checkingStatus, "reply alone cannot complete a pending GATT write")
        XCTAssertEqual(h.radio.commands.last, .status)
        let stale = h.radio.event
        h.scheduler.fire()
        XCTAssertEqual(h.engine.phase, .finding)
        h.radio.send(.found(device, "Synthetic"))
        h.radio.ready()
        h.radio.send(.payload(status(oldest: 1, newest: 2, request: h.radio.lastRequest)))
        XCTAssertEqual(h.radio.clocks.count, 1)
        XCTAssertEqual(h.radio.commands.last, .startBatch)
        stale?(.clockWritten)
        XCTAssertNil(h.engine.journal.active?.startConfirmed)
        deliver(h, [1, 2])
        confirmStop(h)
        XCTAssertEqual(h.engine.lastOutcome?.received, 2)
    }

    func testMissingClockWriteRespectsStopAndLockOnDisconnectOrTimeout() async throws {
        for stop in [true, false] {
            for timeout in [true, false] {
                let h = try Harness()
                defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
                h.engine.launch()
                h.radio.delaysDisconnect = true
                h.radio.clockResponse = .held
                h.engine.syncNow()
                h.radio.send(.found(device, "Synthetic"))
                h.engine.choose(device)
                h.radio.ready()
                h.radio.send(.payload(status(oldest: 1, newest: 2, request: h.radio.lastRequest)))
                XCTAssertEqual(h.radio.clocks.count, 1)
                h.scheduler.fire()
                XCTAssertEqual(h.engine.phase, .disconnecting)
                if stop { h.engine.cancel() } else { h.engine.setProtectedDataAvailable(false) }
                if timeout { h.scheduler.fire() } else { h.radio.drop() }
                XCTAssertEqual(h.engine.phase, .idle)
                XCTAssertEqual(h.radio.lookups.count, 1)
                XCTAssertEqual(h.radio.commands, [.status])
            }
        }
    }

    func testLiveReadingsDuringConfirmedDownloadOnly() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        h.engine.setStorageForeground(true)
        let link = PendantLinkStatus()
        link.readAccess = { [weak engine = h.engine] in engine?.pendantLinkAccess ?? .blocked }
        var samples: [PendantLinkSchedule.Due] = []
        link.request = { due in samples.append(due); return due }
        let now = h.clock.date
        startSync(h, oldest: 1, newest: 3)
        link.linked()
        link.tick(now: now)
        XCTAssertTrue(samples.isEmpty, "START outstanding")
        h.radio.send(.wrote(.startBatch))
        link.tick(now: now)
        XCTAssertTrue(samples.isEmpty, "no pages yet")
        deliver(h, [1])
        XCTAssertFalse(h.engine.linkReadsAllowed, "background automation must still wait for idle")
        let generation = try XCTUnwrap(h.radio.generation)
        XCTAssertEqual(link.readAccess(), .receiving(recorder: device, generation: generation))
        link.tick(now: now)
        XCTAssertEqual(samples, [.init(signal: true, battery: true)])
        link.battery(Data([78]))
        link.signal(-57)
        XCTAssertEqual(link.batteryLabel, "78%")
        XCTAssertEqual(link.signalLabel, "Strong (−57 dBm)")
        link.tick(now: now + 5)
        XCTAssertEqual(samples.count, 1)
        link.tick(now: now + 15)
        XCTAssertEqual(samples.last, .init(signal: true, battery: false))
        h.engine.setStorageForeground(false)
        link.tick(now: now + 120)
        XCTAssertEqual(samples.count, 2)
        h.engine.setStorageForeground(true)
        link.tick(now: now + 120)
        XCTAssertEqual(samples.count, 3)
        XCTAssertEqual(samples.last, .init(signal: true, battery: true))
        deliver(h, [2, 3])
        XCTAssertEqual(h.engine.phase, .stopping)
        link.tick(now: now + 250)
        XCTAssertEqual(samples.count, 3)
        confirmStop(h)
        XCTAssertEqual(h.radio.commands, [.status, .startBatch, .stopBatch, .status])
        XCTAssertEqual(h.engine.lastOutcome?.received, 3)
    }

    func testReturningToForegroundRestartsScansOnlyWhenProtectedAccessChanges() async throws {
        final class Consumer: ArchiveConsumer {
            var notifications = 0
            func archiveDidChange(archive: KeeperArchive) { notifications += 1 }
        }
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let library = try XCTUnwrap(h.engine.library)
        let consumer = Consumer()
        library.addConsumer(consumer)

        h.engine.returnToForeground(protectedDataAvailable: true)
        h.engine.returnToForeground(protectedDataAvailable: true)
        XCTAssertEqual(consumer.notifications, 0)
        XCTAssertTrue(h.engine.canSync)

        h.engine.setProtectedDataAvailable(false)
        XCTAssertFalse(h.engine.canSync)
        h.engine.returnToForeground(protectedDataAvailable: true)
        XCTAssertEqual(consumer.notifications, 1)
        XCTAssertTrue(h.engine.canSync)
    }

    func testColdArchiveOpensBeforeDateUpdateButDefersScheduling() async throws {
        let work = BufferedWork()
        work.hold = true
        let h = try Harness(work: work, cold: true)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let scope = try PageScope(device: device.uuidString, session: 3, epoch: KeeperArchive.epoch)
        let legacy = try Archive(root: h.archiveRoot, backupRoot: nil)
        try legacy.capture(storageBuffer: page(1, stamp: 1_700_000_000_000), scope: scope, index: 1, day: "2023-11-14")
        legacy.close()
        try FileManager.default.removeItem(at: h.archiveRoot.appending(path: "clock-holds"))
        var scheduled = false
        h.engine.onArchiveNeedsScheduling = { library in
            XCTAssertEqual(RecordingTime.trustedDate(in: library.root, scope: scope, index: 1),
                           Date(timeIntervalSince1970: 1_700_000_000))
            scheduled = true
        }
        h.engine.launch()
        XCTAssertFalse(try RecordingTime.backfillComplete(in: h.archiveRoot))
        XCTAssertFalse(h.engine.archiveReady)
        XCTAssertFalse(scheduled)
        work.runNext()
        XCTAssertFalse(try RecordingTime.backfillComplete(in: h.archiveRoot))
        XCTAssertFalse(h.engine.archiveReady)
        work.runNext()
        XCTAssertTrue(h.engine.canSync)
        XCTAssertFalse(h.engine.archiveOpening)
        XCTAssertFalse(try RecordingTime.backfillComplete(in: h.archiveRoot))
        XCTAssertFalse(scheduled)
        work.drain()
        XCTAssertTrue(h.engine.archiveReady)
        XCTAssertTrue(scheduled)
    }

    private func seedDateUpdate(_ h: Harness, pages: UInt32 = 1) throws {
        let scope = try PageScope(device: device.uuidString, session: 3, epoch: KeeperArchive.epoch)
        let legacy = try Archive(root: h.archiveRoot, backupRoot: nil)
        defer { legacy.close() }
        for i in 1...pages {
            try legacy.capture(storageBuffer: page(i), scope: scope, index: i, day: "2025-06-15")
        }
        try FileManager.default.removeItem(at: h.archiveRoot.appending(path: "clock-holds/backfill-v1"))
    }

    func testProtectedArchiveFaultsHaveNoGenericRetry() async throws {
        for (fault, reason) in [
            (ArchiveFault.integrity, "Keeper could not verify the archive."),
            (.legacyWriter, "An earlier version left a lock that Keeper cannot safely clear."),
            (.conflictingReplay, "Keeper found conflicting data or files in the archive’s quarantine folder.")
        ] {
            let h = try Harness(cold: true)
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            try Archive(root: h.archiveRoot, backupRoot: nil).close()
            try Data(fault.rawValue.utf8).write(to: h.archiveRoot.appending(path: ".fault"))
            try Data("Synthetic detail".utf8).write(to: h.archiveRoot.appending(path: ".last-fault.txt"))
            h.engine.launch()
            XCTAssertTrue(h.engine.archiveStoppedForProtection)
            XCTAssertNil(h.engine.archiveRetryLabel)
            h.engine.retryArchivePreparation()
            XCTAssertEqual(h.engine.archiveSetupMessage, reason)
            XCTAssertEqual(h.engine.lastFaultDetail, "Synthetic detail")
            XCTAssertFalse(h.engine.diskFull || h.engine.ioFaulted || h.engine.archivePausedUnlocked)
            XCTAssertFalse(h.engine.archiveReady)
        }
    }

    func testDiskFullRetrySwitchesFaultBeforeSummaryRefresh() async throws {
        let work = BufferedWork()
        let h = try Harness(work: work, cold: true)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        try Archive(root: h.archiveRoot, backupRoot: nil).close()
        try Data("diskFull".utf8).write(to: h.archiveRoot.appending(path: ".fault"))
        try FileManager.default.createDirectory(at: h.archiveRoot.appending(path: ".writer-lock"),
                                                withIntermediateDirectories: false)
        h.engine.launch()
        XCTAssertTrue(h.engine.diskFull)
        work.hold = true
        h.engine.retryAfterFreeingSpace()
        XCTAssertTrue(h.engine.recoveringArchive)
        work.runNext()
        XCTAssertFalse(h.engine.recoveringArchive)
        XCTAssertFalse(h.engine.diskFull)
        XCTAssertTrue(h.engine.archiveStoppedForProtection)
        let pending = work.pendingCount
        h.engine.retryAfterFreeingSpace()
        XCTAssertEqual(work.pendingCount, pending)
        work.drain()
        XCTAssertEqual(h.engine.library?.state, .faulted(.legacyWriter))
    }

    func testDiskFullRetryExplainsInsufficientSpaceAndRetriesAfterReturning() async throws {
        let work = BufferedWork()
        let h = try Harness(work: work, cold: true)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        try Archive(root: h.archiveRoot, backupRoot: nil).close()
        try Data("diskFull".utf8).write(to: h.archiveRoot.appending(path: ".fault"))
        h.engine.launch()
        for error: Error in [CocoaError(.fileWriteOutOfSpace), POSIXError(.ENOSPC)] {
            work.nextError = error
            h.engine.retryAfterFreeingSpace()
            XCTAssertTrue(h.engine.diskFull)
            XCTAssertEqual(h.engine.libraryProblem, "There still isn’t enough free space on this iPhone. Free more space, then retry.")
            XCTAssertEqual(h.engine.syncStatusMessage, h.engine.libraryProblem)
        }
        h.engine.returnToForeground(protectedDataAvailable: true)
        XCTAssertNil(h.engine.libraryProblem)
        XCTAssertTrue(h.engine.diskFull)
        h.engine.retryArchivePreparation()
        XCTAssertTrue(h.engine.archiveReady)
        XCTAssertFalse(h.engine.diskFull)
        XCTAssertFalse(h.engine.syncStatusMessage.contains("free space"))
    }

    func testGenericRetryClearsAnExistingFaultAfterRecoveryWriteFails() async throws {
        for fault in ["diskFull", "io"] {
            let work = BufferedWork()
            let h = try Harness(work: work, cold: true)
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            try Archive(root: h.archiveRoot, backupRoot: nil).close()
            try Data(fault.utf8).write(to: h.archiveRoot.appending(path: ".fault"))
            let blocker = h.archiveRoot.appending(path: "recovery")
            try Data([0]).write(to: blocker)
            h.engine.launch()
            if fault == "diskFull" { h.engine.retryAfterFreeingSpace() } else { h.engine.retryAfterIOFault() }
            let problem = try XCTUnwrap(h.engine.libraryProblem)
            XCTAssertTrue(problem.hasPrefix("Archive recovery failed:"))
            XCTAssertEqual(h.engine.archiveRetryLabel, fault == "diskFull" ? "Retry after freeing iPhone space" : "Recover library")
            XCTAssertTrue(h.engine.diskFull || h.engine.ioFaulted)
            try FileManager.default.removeItem(at: blocker)
            work.hold = true
            h.engine.retryArchivePreparation()
            XCTAssertTrue(h.engine.recoveringArchive)
            XCTAssertNil(h.engine.libraryProblem)
            work.drain()
            XCTAssertTrue(h.engine.archiveReady)
            XCTAssertNotEqual(h.engine.syncStatusMessage, problem)
        }
    }

    func testDiskFullRetryIndexFailureAllowsRetryOpeningLibrary() async throws {
        let work = BufferedWork()
        let h = try Harness(work: work, cold: true)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        try Archive(root: h.archiveRoot, backupRoot: nil).close()
        try Data("diskFull".utf8).write(to: h.archiveRoot.appending(path: ".fault"))
        let blocker = h.archiveRoot.appending(path: "unverified")
        try Data([0]).write(to: blocker)
        var schedules = 0
        h.engine.onArchiveNeedsScheduling = { _ in schedules += 1 }
        h.engine.launch()
        work.hold = true
        h.engine.retryAfterFreeingSpace()
        work.runNext()
        XCTAssertEqual(h.engine.library?.state, .ready)
        XCTAssertFalse(h.engine.diskFull)
        XCTAssertFalse(h.engine.archiveReady)
        XCTAssertNotNil(h.engine.libraryProblem)
        XCTAssertEqual(h.engine.archiveRetryLabel, "Retry opening library")
        XCTAssertEqual(schedules, 0)
        let pending = work.pendingCount
        h.engine.retryAfterFreeingSpace()
        XCTAssertEqual(work.pendingCount, pending)
        try FileManager.default.removeItem(at: blocker)
        h.engine.retryArchivePreparation()
        work.drain()
        XCTAssertNil(h.engine.libraryProblem)
        XCTAssertTrue(h.engine.archiveReady)
        XCTAssertEqual(schedules, 1)
    }

    func testDiskFullRetrySchedulesOnceWithCompletedDates() async throws {
        let work = BufferedWork()
        let h = try Harness(work: work, cold: true)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let archive = try Archive(root: h.archiveRoot, backupRoot: nil)
        let scope = try PageScope(device: device.uuidString, session: 3, epoch: KeeperArchive.epoch)
        try archive.capture(storageBuffer: page(1), scope: scope, index: 1, day: "2025-06-15")
        archive.close()
        XCTAssertTrue(try RecordingTime.backfillComplete(in: h.archiveRoot))
        try Data("diskFull".utf8).write(to: h.archiveRoot.appending(path: ".fault"))
        var schedules = 0
        h.engine.onArchiveNeedsScheduling = { [weak engine = h.engine] _ in
            XCTAssertTrue(engine?.archiveReady == true && engine?.recordingDatesComplete == true)
            schedules += 1
        }
        h.engine.launch()
        XCTAssertTrue(h.engine.diskFull)
        XCTAssertEqual(schedules, 0)
        work.hold = true
        h.engine.retryAfterFreeingSpace()
        h.engine.retryAfterFreeingSpace()
        XCTAssertEqual(work.pendingCount, 1)
        work.drain()
        h.engine.refreshSummary()
        XCTAssertTrue(h.engine.archiveReady)
        XCTAssertEqual(schedules, 1)
    }

    func testDateUpdateDoesNotCoverFaultRecovery() async throws {
        for fault in ["io", "diskFull"] {
            let work = BufferedWork()
            let h = try Harness(work: work, cold: true)
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            try seedDateUpdate(h)
            try Data(fault.utf8).write(to: h.archiveRoot.appending(path: ".fault"))
            var schedules = 0
            h.engine.onArchiveNeedsScheduling = { _ in schedules += 1 }
            h.engine.launch()
            XCTAssertTrue(h.engine.ioFaulted || h.engine.diskFull)
            XCTAssertFalse(h.engine.showsRecordingUpdate)
            h.engine.setProtectedDataAvailable(false)
            XCTAssertTrue(h.engine.showsRecordingUpdate)
            h.engine.setProtectedDataAvailable(true)
            XCTAssertFalse(h.engine.showsRecordingUpdate)
            work.hold = true
            if fault == "io" { h.engine.retryAfterIOFault() } else { h.engine.retryAfterFreeingSpace() }
            while work.pendingCount > 0 && !h.engine.archiveReady { work.runNext() }
            XCTAssertTrue(h.engine.showsRecordingUpdate)
            XCTAssertEqual(RecentSpeechObserver.access(engine: h.engine, available: true), .blocked)
            XCTAssertEqual(schedules, 0)
            work.drain()
            XCTAssertTrue(try RecordingTime.backfillComplete(in: h.archiveRoot))
            XCTAssertEqual(schedules, 1)
            XCTAssertFalse(h.engine.showsRecordingUpdate)
        }
    }

    func testDateUpdateIgnoresLateExpiryAfterForegroundReturn() async throws {
        for libraryExpiry in [false, true] {
            let work = BufferedWork()
            work.hold = true
            let h = try Harness(work: work, cold: true)
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            try seedDateUpdate(h)
            h.engine.launch()
            h.engine.enteredBackground()
            work.drain()
            XCTAssertFalse(h.engine.recordingDates.complete)
            work.hold = true
            h.engine.setStorageForeground(true)
            h.engine.returnToForeground(protectedDataAvailable: true)
            if libraryExpiry { h.engine.pauseRecordingUpdate() } else { h.engine.backgroundTimeExpiring() }
            work.drain()
            XCTAssertNil(h.engine.recordingUpdatePause)
            XCTAssertTrue(try RecordingTime.backfillComplete(in: h.archiveRoot))
        }
    }

    func testDateUpdatePublishesThrottledCountOnPause() async throws {
        let work = BufferedWork()
        work.hold = true
        let h = try Harness(work: work, cold: true)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        try seedDateUpdate(h, pages: 100)
        h.engine.launch()
        while work.pendingCount > 0 && h.engine.recordingDates.done == 0 { work.runNext() }
        work.runNext()
        let done = h.engine.recordingDates.done
        XCTAssertLessThan(h.engine.displayedRecordingDates.done, done)
        h.engine.pauseRecordingUpdate()
        XCTAssertEqual(h.engine.displayedRecordingDates.done, done)
        work.drain()
        XCTAssertEqual(h.engine.displayedRecordingDates.done, done)
    }

    func testDateUpdateThrottlesDisplayButNotDiagnosticOrFinalCounts() async throws {
        let work = BufferedWork()
        work.hold = true
        let h = try Harness(work: work, cold: true)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        try seedDateUpdate(h, pages: 160)
        h.engine.launch()
        while work.pendingCount > 0 && h.engine.recordingDates.done == 0 { work.runNext() }
        let first = h.engine.displayedRecordingDates.done
        let invalidated = Progress(totalUnitCount: 1)
        _ = withObservationTracking {
            RecentSpeechObserver.access(engine: h.engine, available: true)
        } onChange: { invalidated.cancel() }
        work.runNext()
        let current = h.engine.recordingDates.done
        XCTAssertGreaterThan(current, first)
        XCTAssertEqual(h.engine.displayedRecordingDates.done, first)
        XCTAssertTrue(KeeperDiagnosticReport.build(engine: h.engine).contains("Recording dates: \(current)/160 pages"))
        h.clock.date -= 60
        work.runNext()
        XCTAssertEqual(h.engine.displayedRecordingDates.done, h.engine.recordingDates.done)
        h.clock.date += 0.25
        work.runNext()
        XCTAssertEqual(h.engine.displayedRecordingDates.done, h.engine.recordingDates.done)
        XCTAssertFalse(invalidated.isCancelled)
        work.drain()
        XCTAssertTrue(invalidated.isCancelled)
        XCTAssertTrue(h.engine.recordingDates.complete)
        XCTAssertEqual(h.engine.displayedRecordingDates.done, 160)
    }

    func testDateUpdateYieldsToFreeingSyncStopLockAndExpiryWhileReadersWait() async throws {
        let work = BufferedWork()
        work.hold = true
        let h = try Harness(work: work, cold: true)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let scope = try PageScope(device: device.uuidString, session: 3, epoch: KeeperArchive.epoch)
        let legacy = try Archive(root: h.archiveRoot, backupRoot: nil)
        for i: UInt32 in 1...100 {
            try legacy.capture(storageBuffer: page(i, stamp: 1_700_000_000_000), scope: scope, index: i, day: "2023-11-14")
        }
        legacy.close()
        try FileManager.default.removeItem(at: h.archiveRoot.appending(path: "clock-holds"))
        try h.store.remember(.init(id: device, name: "Synthetic Pendant"))
        h.engine.reloadJournal()
        h.engine.setStorageForeground(true)
        var schedules = 0
        h.engine.onArchiveNeedsScheduling = { _ in schedules += 1 }
        h.engine.launch()
        while work.pendingCount > 0 && h.engine.recordingDates.done == 0 { work.runNext() }
        let partial = h.engine.recordingDates.done
        XCTAssertTrue((1...32).contains(partial))
        XCTAssertFalse(try RecordingTime.backfillComplete(in: h.archiveRoot))
        XCTAssertEqual(schedules, 0)
        XCTAssertFalse(h.engine.recordingDates.complete)
        XCTAssertTrue(h.engine.canFreeArchivedBacklog)
        XCTAssertTrue(h.engine.canToggleAutoFreeAfterSync)
        XCTAssertFalse(h.engine.canRunStorageMaintenanceNow)
        XCTAssertEqual(RecentSpeechObserver.access(engine: h.engine, available: true), .blocked)
        h.engine.freeArchivedPendantStorage()
        XCTAssertTrue(h.engine.isFreeingBacklog)
        work.drain()
        XCTAssertEqual(h.engine.recordingDates.done, partial)
        work.hold = true
        h.engine.cancel()
        XCTAssertEqual(h.engine.phase, .idle)
        work.hold = false
        startSync(h, oldest: 101, newest: 102)
        work.drain()
        XCTAssertEqual(h.engine.recordingDates.done, partial)
        deliver(h, [101])
        h.engine.cancel()
        work.hold = true
        confirmStop(h)
        h.engine.setProtectedDataAvailable(false)
        work.drain()
        XCTAssertFalse(try RecordingTime.backfillComplete(in: h.archiveRoot))
        XCTAssertEqual(h.engine.recordingDates.done, partial)
        work.hold = true
        h.engine.setProtectedDataAvailable(true)
        while work.pendingCount > 0 && h.engine.recordingDates.done == partial { work.runNext() }
        XCTAssertGreaterThan(h.engine.recordingDates.done, partial)
        h.engine.setStorageForeground(false)
        h.engine.backgroundTimeExpiring()
        let paused = h.engine.recordingDates.done
        work.drain()
        XCTAssertEqual(h.engine.recordingDates.done, paused)
        XCTAssertNotNil(h.engine.recordingUpdatePause)
        XCTAssertFalse(try RecordingTime.backfillComplete(in: h.archiveRoot))
        XCTAssertEqual(schedules, 0)
        work.hold = true
        h.engine.returnToForeground(protectedDataAvailable: true)
        let (entered, signal) = AsyncStream<Void>.makeStream()
        var returned = false
        let reader = Task {
            signal.finish()
            try await h.engine.waitForRecordingUpdate()
            _ = try await h.engine.archiveForProcessing()
            returned = true
        }
        for await _ in entered {}
        XCTAssertFalse(returned)
        work.drain()
        try await reader.value
        XCTAssertTrue(returned)
        XCTAssertEqual(schedules, 1)
        XCTAssertEqual(h.engine.recordingDates.done, 101)
        XCTAssertTrue(try RecordingTime.backfillComplete(in: h.archiveRoot))
        for i: UInt32 in 1...100 {
            XCTAssertEqual(RecordingTime.trustedDate(in: h.archiveRoot, scope: scope, index: i),
                           Date(timeIntervalSince1970: 1_700_000_000))
        }
    }

    func testAutoFreeStartsAfterVerifiedSyncBeforeDateUpdateFinishes() async throws {
        let work = BufferedWork()
        work.hold = true
        let h = try Harness(work: work, cold: true)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let scope = try PageScope(device: device.uuidString, session: 3, epoch: KeeperArchive.epoch)
        let legacy = try Archive(root: h.archiveRoot, backupRoot: nil)
        try legacy.capture(storageBuffer: page(1), scope: scope, index: 1, day: "2025-06-15")
        legacy.close()
        try FileManager.default.removeItem(at: h.archiveRoot.appending(path: "clock-holds"))
        try h.store.remember(.init(id: device, name: "Synthetic Pendant"))
        h.engine.reloadJournal()
        h.engine.setStorageForeground(true)
        h.engine.launch()
        while !h.engine.archiveReady && work.pendingCount > 0 { work.runNext() }
        XCTAssertFalse(try RecordingTime.backfillComplete(in: h.archiveRoot))
        h.engine.setAutoFreeAfterSync(true)
        work.hold = false
        startSync(h, oldest: 2, newest: 67, free: 935, total: 1000)
        work.drain()
        deliver(h, Array(2...66))
        XCTAssertEqual(h.engine.phase, .stopping)
        h.radio.send(.wrote(.stopBatch))
        h.radio.send(.payload(status(oldest: 2, newest: 67, request: h.radio.lastRequest, free: 935, total: 1000)))
        XCTAssertTrue(h.engine.isFreeingBacklog)
        XCTAssertFalse(try RecordingTime.backfillComplete(in: h.archiveRoot))
        h.engine.cancel()
        let deadline = ContinuousClock.now + .seconds(10)
        while h.engine.isBusy && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertFalse(h.engine.isBusy)
        XCTAssertTrue(try RecordingTime.backfillComplete(in: h.archiveRoot))
    }

    func testDateUpdateErrorLeavesSyncReadyAndRetryFinishes() async throws {
        let h = try Harness(cold: true)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let scope = try PageScope(device: device.uuidString, session: 3, epoch: KeeperArchive.epoch)
        let legacy = try Archive(root: h.archiveRoot, backupRoot: nil)
        try legacy.capture(storageBuffer: page(1), scope: scope, index: 1, day: "2025-06-15")
        legacy.close()
        let marker = h.archiveRoot.appending(path: "clock-holds/backfill-v1")
        try Data("invalid".utf8).write(to: marker)
        var schedules = 0
        h.engine.onArchiveNeedsScheduling = { _ in schedules += 1 }
        h.engine.launch()
        XCTAssertTrue(h.engine.canSync)
        XCTAssertEqual(h.engine.library?.state, .ready)
        XCTAssertNotNil(h.engine.recordingUpdateError)
        XCTAssertEqual(schedules, 0)
        do { _ = try await h.engine.archiveForProcessing(); XCTFail("Partial library escaped") }
        catch KeeperArchiveError.notIndexed {}
        try FileManager.default.removeItem(at: marker)
        h.engine.retryRecordingUpdate()
        XCTAssertTrue(try RecordingTime.backfillComplete(in: h.archiveRoot))
        XCTAssertNil(h.engine.recordingUpdateError)
        XCTAssertEqual(schedules, 1)
    }

    func testColdUnlockWaitsForBackfillEvenWithLockedWorkQueued() async throws {
        for overlap in [false, true] {
            let work = BufferedWork()
            let h = try Harness(work: work, cold: true)
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            let scope = try PageScope(device: device.uuidString, session: 3, epoch: KeeperArchive.epoch)
            let legacy = try Archive(root: h.archiveRoot, backupRoot: nil)
            try legacy.capture(storageBuffer: page(1, stamp: 1_700_000_000_000), scope: scope, index: 1, day: "2023-11-14")
            legacy.close()
            try FileManager.default.removeItem(at: h.archiveRoot.appending(path: "clock-holds"))
            var scheduled = 0
            h.engine.onArchiveNeedsScheduling = { library in
                scheduled += 1
                XCTAssertNotNil(RecordingTime.trustedDate(in: library.root, scope: scope, index: 1))
            }
            h.engine.setProtectedDataAvailable(false)
            work.hold = true
            h.engine.launch()
            work.runNext()
            if !overlap {
                work.drain()
                XCTAssertFalse(h.engine.archiveOpening)
                work.hold = true
            }
            h.engine.setProtectedDataAvailable(true)
            if overlap { work.runNext() }
            XCTAssertTrue(h.engine.archiveOpening)
            XCTAssertFalse(h.engine.archiveReady)
            XCTAssertFalse(try RecordingTime.backfillComplete(in: h.archiveRoot))
            XCTAssertEqual(scheduled, 0)
            let (entered, signal) = AsyncStream<Void>.makeStream()
            var returned = false
            let waiter = Task {
                signal.finish()
                let library = try await h.engine.archiveForProcessing()
                returned = true
                return library
            }
            for await _ in entered {}
            XCTAssertFalse(returned)
            work.drain()
            let library = try await waiter.value
            XCTAssertTrue(library === h.engine.library)
            XCTAssertTrue(try RecordingTime.backfillComplete(in: library.root))
            XCTAssertTrue(h.engine.archiveReady)
            XCTAssertFalse(h.engine.archiveOpening)
            XCTAssertEqual(scheduled, 1)
        }
    }

    func testColdArchiveEnablesSyncAfterPreparationBeforeSummary() async throws {
        let work = BufferedWork()
        work.hold = true
        let h = try Harness(work: work, cold: true)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }

        h.engine.launch()
        XCTAssertFalse(h.engine.canSync)
        XCTAssertEqual(h.engine.syncStatusMessage, "Opening the recording archive…")
        XCTAssertEqual(work.pendingCount, 1)
        work.runNext()

        XCTAssertNotNil(h.engine.library)
        XCTAssertFalse(h.engine.canSync)
        XCTAssertEqual(h.engine.syncStatusMessage, "Preparing archive files and backup settings…")
        XCTAssertEqual(work.pendingCount, 1)
        work.runNext()

        XCTAssertTrue(h.engine.canSync)
        XCTAssertEqual(work.pendingCount, 1)
        work.drain()
        XCTAssertTrue(h.engine.canSync)
        XCTAssertEqual(h.engine.summary.state, "ready")
    }

    func testRetryArchivePreparationResumesLibraryStartupAfterBackupError() async throws {
        final class Flags: BackupResourceFlags, @unchecked Sendable {
            let lock = NSLock()
            private var rejectMigration = true
            func allowMigration() { lock.withLock { rejectMigration = false } }
            func setExcluded(_ excluded: Bool, at url: URL) throws {
                if lock.withLock({ rejectMigration }), url.lastPathComponent == ".raw-layout-v2" {
                    throw CocoaError(.fileWriteNoPermission)
                }
            }
        }
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        let flags = Flags()
        let work = BufferedWork()
        let policy = KeeperArchiveBackupPolicy(support: root.appending(path: "Support"),
                                               documents: root.appending(path: "Documents"), flags: flags)
        let h = try Harness(root: root, policy: policy, work: work, cold: true)
        defer { h.close(); try? FileManager.default.removeItem(at: root) }
        var scheduled = 0
        h.engine.onArchiveNeedsScheduling = { _ in scheduled += 1 }
        h.engine.launch()
        XCTAssertNotNil(h.engine.library)
        XCTAssertNotNil(h.engine.libraryProblem)
        XCTAssertFalse(h.engine.canSync)
        XCTAssertEqual(scheduled, 0)

        flags.allowMigration()
        work.hold = true
        h.engine.retryArchivePreparation()
        h.engine.retryArchivePreparation()
        XCTAssertEqual(work.pendingCount, 1)
        XCTAssertEqual(h.engine.archiveSetupMessage, "Preparing archive files and backup settings…")
        work.drain()

        XCTAssertNil(h.engine.libraryProblem)
        XCTAssertTrue(h.engine.canSync)
        XCTAssertEqual(scheduled, 1)
    }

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
        // Bounded by time, not by a count of yields, so a loaded machine still gets there.
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while work.pendingCount < 2, ContinuousClock.now < deadline { await Task.yield() }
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
        // An identifiable page kept as evidence still shows the Pendant is sending.
        XCTAssertFalse(h.scheduler.live === firstPageTimer)
        XCTAssertEqual(h.engine.progress?.delivered, 1)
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
        XCTAssertEqual(h.radio.clocks.map(\.position), [3], "no clock during cleanup")
        let outcome = try XCTUnwrap(h.engine.lastOutcome)
        XCTAssertEqual(outcome.result, .complete)
        XCTAssertEqual(outcome.replayed, 5)
        XCTAssertEqual(outcome.newPages, 15)
        XCTAssertFalse(h.engine.recoveryNeeded)
    }

    @MainActor
    func testInterruptedSyncSearchesNearbyAfterSavedConnectionMisses() async throws {
        for checkOnly in [true, false] {
            let first = try Harness()
            defer { try? FileManager.default.removeItem(at: first.root) }
            startSync(first, oldest: 1, newest: 3)
            deliver(first, [1])
            XCTAssertNil(first.engine.interruptedSyncMessage)
            first.close()
            let h = try Harness(root: first.root)
            defer { h.close() }
            let original = try XCTUnwrap(h.engine.journal.active?.id)
            XCTAssertTrue(h.engine.interruptedSyncMessage?.contains("Stop interrupted sync") == true)
            if checkOnly { h.engine.checkOnFreshConnection() } else { h.engine.stopInterruptedSync() }
            h.radio.send(.found(device, "Saved"))
            XCTAssertEqual(h.engine.interruptedSyncMessage, "Connecting…")
            let stale = try XCTUnwrap(h.radio.event)
            if checkOnly { h.radio.drop() } else { h.scheduler.fire() }
            // A nil lookup skips the saved peripheral. The engine still requires the journal's exact ID.
            XCTAssertEqual(h.radio.lookups, [device, nil])
            XCTAssertEqual(h.radio.searches, [.saved(device), .nearbyOriginal(device)])
            XCTAssertEqual(h.radio.retirements, 1)
            XCTAssertEqual(h.radio.freshLookups, [true, true])
            XCTAssertEqual(h.engine.phase, .finding)
            XCTAssertEqual(h.engine.interruptedSyncMessage, "Searching nearby for your original Pendant…")
            XCTAssertEqual(h.engine.diagnostics.bluetoothEvents?.last?.detail, h.engine.interruptedSyncMessage)
            XCTAssertEqual(h.scheduler.live?.seconds, h.engine.timing.find)
            stale(.found(device, "Old request"))
            stale(.ready)
            h.radio.send(.found(UUID(), "Saved"))
            XCTAssertEqual(h.radio.connects, [device])
            XCTAssertTrue(h.radio.commands.isEmpty)
            XCTAssertEqual(h.engine.journal.active?.id, original)
            h.radio.send(.found(device, "Original"))
            XCTAssertEqual(h.radio.connects, [device, device])
            h.radio.link()
            XCTAssertTrue(h.engine.interruptedSyncMessage?.contains("Bluetooth connected") == true)
            h.radio.send(.ready)
            if !checkOnly { h.radio.send(.wrote(.stopBatch)) }
            XCTAssertEqual(h.radio.commands, checkOnly ? [.status] : [.stopBatch, .status])
            let request = h.radio.lastRequest
            stale(.payload(offStatus(request: request)))
            h.radio.send(.payload(offStatus(request: request + 1)))
            XCTAssertTrue(h.engine.recoveryNeeded)
            h.radio.send(.payload(offStatus(request: request)))
            XCTAssertFalse(h.engine.recoveryNeeded)
            XCTAssertNil(h.engine.interruptedSyncMessage)
            XCTAssertEqual(h.engine.phase, .idle)
            XCTAssertEqual(h.engine.summary.pages, 1)
        }
    }

    @MainActor
    func testOnlyForegroundRecoveryCanFindTheOriginalWithoutAnAdvertisedService() async throws {
        for lookup in [KeeperLookup.choose, .saved(device), .nearbyOriginal(device)] {
            XCTAssertTrue(lookup.requiresAdvertisedService(foreground: false))
            XCTAssertEqual(lookup.requiresAdvertisedService(foreground: true), lookup != .nearbyOriginal(device))
        }
        let nearby = KeeperLookup.nearbyOriginal(device)
        XCTAssertNil(nearby.cachedID)
        XCTAssertEqual(nearby.wanted, device)
        XCTAssertEqual(KeeperLinkAction.decide(recorder: UUID(), wanted: nearby.wanted,
                                              state: .connected, fresh: true), .ignore)
        for power in [KeeperRadioPower.unknown, .resetting] {
            XCTAssertTrue(power.canWaitForSearch(nearby, connecting: false))
            XCTAssertTrue(power.canWaitForSearch(.saved(device), connecting: false))
            XCTAssertFalse(power.canWaitForSearch(nearby, connecting: true))
            XCTAssertFalse(power.canWaitForSearch(.choose, connecting: false))
        }
        for power in [KeeperRadioPower.poweredOff, .unauthorized, .unsupported, .poweredOn] {
            XCTAssertFalse(power.canWaitForSearch(nearby, connecting: false))
        }
    }

    @MainActor
    func testRecoveryReportsWhatTheRadioSawWithoutClearingTheJournal() async throws {
        for (scan, reason) in [(KeeperSearchState.waitingForBluetooth, "didn’t become ready"),
                               (.scanning, "No Bluetooth signals"), (.heardOtherSignal, "other Bluetooth signals")] {
            let first = try Harness()
            defer { try? FileManager.default.removeItem(at: first.root) }
            startSync(first, oldest: 1, newest: 3)
            first.close()
            let h = try Harness(root: first.root)
            defer { h.close() }
            let original = try XCTUnwrap(h.engine.journal.active?.id)
            h.engine.launch()
            h.radio.send(.found(device, "Saved"))
            h.scheduler.fire()
            XCTAssertEqual(h.radio.searches, [.saved(device), .nearbyOriginal(device)])
            h.engine.setStorageForeground(true)
            XCTAssertTrue(h.radio.searchForeground)
            h.engine.setStorageForeground(false)
            XCTAssertFalse(h.radio.searchForeground)
            h.radio.searchState = scan
            h.scheduler.fire()
            XCTAssertTrue(h.engine.interruptedSyncMessage?.contains(reason) == true)
            XCTAssertTrue(h.engine.diagnostics.bluetoothEvents?.last?.detail.contains(reason) == true)
            XCTAssertEqual(h.radio.searches.count, 2)
            XCTAssertEqual(h.engine.phase, .idle)
            XCTAssertEqual(h.engine.journal.active?.id, original)
            XCTAssertTrue(h.radio.commands.isEmpty)
        }
    }

    @MainActor
    func testNearbyRecoveryEndsWithoutClearingTheTransfer() async throws {
        for cancel in [true, false] {
            let first = try Harness()
            defer { try? FileManager.default.removeItem(at: first.root) }
            startSync(first, oldest: 1, newest: 3)
            first.close()
            let h = try Harness(root: first.root)
            defer { h.close() }
            let original = try XCTUnwrap(h.engine.journal.active?.id)
            h.engine.stopInterruptedSync()
            h.radio.send(.found(device, "Saved"))
            h.radio.send(.unreachable("No answer"))
            XCTAssertEqual(h.engine.diagnostics.bluetoothEvents?.filter { $0.detail == "No answer" }.count, 1)
            XCTAssertEqual(h.radio.lookups, [device, nil])
            let stale = try XCTUnwrap(h.radio.event)
            if cancel { h.engine.cancel() } else { h.scheduler.fire() }
            stale(.found(device, "Late"))
            stale(.ready)
            XCTAssertEqual(h.engine.phase, .idle)
            XCTAssertEqual(h.radio.lookups.count, 2)
            XCTAssertEqual(h.radio.connects, [device])
            XCTAssertTrue(h.radio.commands.isEmpty)
            XCTAssertEqual(h.engine.journal.active?.id, original)
            XCTAssertTrue(h.engine.recoveryNeeded)
            if !cancel {
                XCTAssertTrue(h.engine.interruptedSyncMessage?.contains("couldn’t find your original Pendant nearby") == true)
            }
            h.engine.reloadJournal()
            XCTAssertTrue(h.engine.interruptedSyncMessage?.hasPrefix("The last sync was interrupted") == true)
        }
    }

    @MainActor
    func testBluetoothOffDuringRecoveryDoesNotStartDiscovery() async throws {
        let first = try Harness()
        defer { try? FileManager.default.removeItem(at: first.root) }
        startSync(first, oldest: 1, newest: 3)
        first.close()
        let h = try Harness(root: first.root)
        defer { h.close() }
        h.engine.launch()
        h.radio.send(.found(device, "Saved"))
        h.radio.poweredOn = false
        h.radio.disconnect()
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertTrue(h.engine.interruptedSyncMessage?.contains("Bluetooth is off") == true)
        XCTAssertEqual(h.radio.lookups, [device])
        XCTAssertEqual(h.radio.retirements, 0)
        XCTAssertTrue(h.radio.commands.isEmpty)
        XCTAssertTrue(h.engine.recoveryNeeded)
    }

    @MainActor
    func testRecoverySearchNeverRepeatsOrFollowsAConnectedStatusProbe() async throws {
        for linked in [false, true] {
            let first = try Harness()
            defer { try? FileManager.default.removeItem(at: first.root) }
            startSync(first, oldest: 1, newest: 3)
            first.close()
            let h = try Harness(root: first.root)
            defer { h.close() }
            h.engine.checkOnFreshConnection()
            h.radio.send(.found(device, "Saved"))
            if linked {
                h.radio.link()
            } else {
                h.scheduler.fire()
                h.radio.send(.found(device, "Original"))
            }
            h.scheduler.fire()
            XCTAssertEqual(h.radio.lookups, linked ? [device] : [device, nil])
            XCTAssertEqual(h.engine.phase, .idle)
            XCTAssertTrue(h.engine.recoveryNeeded)
            XCTAssertTrue(h.radio.commands.isEmpty)
        }
    }

    @MainActor
    func testLaunchStopsInterruptedBatchAutomatically() async throws {
        let first = try Harness()
        defer { try? FileManager.default.removeItem(at: first.root) }
        try first.store.remember(.init(id: device, name: "Test Pendant"))
        first.engine.reloadJournal()
        first.engine.setAutoFreeAfterSync(true)
        startSync(first, oldest: 0, newest: 19)
        first.close()
        let h = try Harness(root: first.root)
        defer { h.close() }
        h.engine.launch()
        XCTAssertTrue(h.engine.autoFreeAfterSync)
        XCTAssertFalse(h.engine.canToggleAutoFreeAfterSync)
        XCTAssertEqual(h.radio.lookups, [device])
        h.radio.send(.found(device, "Test Pendant"))
        h.radio.ready()
        XCTAssertFalse(h.engine.canToggleAutoFreeAfterSync)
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
    func testReportedRecordingModeDoesNotStartOrChangeCommands() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.syncNow()
        h.radio.send(.found(device, "Test Pendant"))
        h.engine.choose(device)
        h.radio.ready()
        h.radio.send(.payload(status(oldest: 0, newest: 9, request: 42, recordingMode: 1)))
        XCTAssertNil(h.engine.recordingAtCheck)
        XCTAssertEqual(h.radio.commands, [.status])
        h.radio.send(.payload(status(oldest: 0, newest: 9, request: 1, recordingMode: 2)))
        XCTAssertEqual(h.engine.recordingAtCheck?.label, "Listening")
        XCTAssertEqual(h.radio.commands, [.status, .startBatch])
        let report = KeeperDiagnosticReport.build(engine: h.engine, audioCoverage: [:])
        XCTAssertTrue(report.contains("Recording mode at check: Listening"))
    }

    @MainActor
    func testStatusWithoutCorrelatedOffNeverStartsBatch() async throws {
        let refused: [(String, (UInt32) -> Data)] = [
            // A known downloads-on mode gets one STOP (DownloadsOnRecoveryTests). An unknown mode is refused as before.
            ("unknown mode 4", { status(oldest: 0, newest: 9, request: $0, mode: 4) }),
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
            XCTAssertTrue(h.radio.clocks.isEmpty, name)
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
            // Every page arrived, so the batch ends at once and says why the page is still missing.
            XCTAssertEqual(h.engine.phase, .stopping)
            XCTAssertEqual(h.engine.progress?.received, 0)
            XCTAssertEqual(h.engine.library?.archive.entries.count, 0)
            confirmStop(h)
            XCTAssertEqual(h.engine.lastOutcome?.result, .incomplete)
            XCTAssertTrue(h.engine.lastOutcome?.note.contains("1 could not be verified") == true)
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
        // Trailing bytes that name no page are evidence, not activity.
        h.radio.send(.payload(Data([0x80])))
        XCTAssertTrue(h.scheduler.live === deadline)
        XCTAssertEqual(h.radio.commands, [.status, .startBatch])
        // The last required index arrives only as unverified evidence: stop now with an accurate reason.
        h.radio.send(.payload(notification([scalar(5, 101)]) + Data([0x80])))
        XCTAssertEqual(h.radio.commands, [.status, .startBatch, .stopBatch])
        confirmStop(h)
        XCTAssertEqual(h.engine.lastOutcome?.result, .incomplete)
        XCTAssertEqual(h.engine.lastOutcome?.missingRanges, [.init(first: 101, last: 101)])
        XCTAssertFalse(h.engine.lastOutcome?.note.contains("stopped sending") == true)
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
    func testProtectedStorageUnavailableWhileWritePendingContinuesOpenArchiveSync() async throws {
        let work = BufferedWork()
        let h = try Harness(work: work)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 1, newest: 3)
        work.hold = true
        deliver(h, [1])
        XCTAssertEqual(h.engine.progress?.received, 0)
        h.engine.setProtectedDataAvailable(false)
        XCTAssertEqual(h.engine.phase, .receiving)
        XCTAssertEqual(h.radio.commands.last, .startBatch)
        work.drain()
        XCTAssertEqual(h.engine.progress?.received, 1)
        XCTAssertFalse(h.engine.canSync)
        deliver(h, [2, 3])
        XCTAssertEqual(h.radio.commands.last, .stopBatch)
        confirmStop(h)
        XCTAssertFalse(h.engine.recoveryNeeded)
        XCTAssertEqual(h.engine.lastOutcome?.received, 3)
        XCTAssertEqual(h.engine.lastOutcome?.result, .complete)
        XCTAssertFalse(h.engine.canSync)
    }

    func testProtectedWriteFailureOnRealQueueStopsWithoutPublishingSuccess() async throws {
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
        await fulfillment(of: [writing], timeout: 30)
        h.engine.setProtectedDataAvailable(false)
        XCTAssertEqual(h.engine.phase, .receiving)
        resume.signal()
        await drain(work)
        await drain(work)
        XCTAssertEqual(h.engine.phase, .stopping)
        confirmStop(h)
        await drain(work)
        XCTAssertFalse(h.engine.recoveryNeeded)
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

    func testManualRetryCancelsQueuedWindowChecksUntilIdle() async throws {
        let work = BufferedWork()
        let h = try Harness(work: work)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 100, newest: 102)
        deliver(h, [100])
        h.radio.drop()
        h.radio.send(.found(device, "Original"))
        h.radio.ready()
        work.hold = true
        confirmStop(h)
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(h.engine.lastOutcome?.missingRanges, [.init(first: 100, last: 102)])

        h.engine.refreshSummary()
        work.runNext()
        work.runNext()
        XCTAssertEqual(work.pendingCount, 1, "Only one coverage check is queued for the saved window")
        guard work.pendingCount == 1 else { return }
        h.engine.syncNow()
        h.radio.send(.found(device, "Original"))
        h.radio.ready()
        work.runNext()
        XCTAssertEqual(h.engine.lastOutcome?.missingRanges, [.init(first: 100, last: 102)])
        XCTAssertEqual(h.engine.phase, .checkingStatus)

        h.engine.cancel()
        work.drain()
        XCTAssertEqual(h.engine.lastOutcome?.missingRanges, [.init(first: 101, last: 102)])
        XCTAssertEqual(h.engine.lastOutcome?.needsCoverageReconciliation, false)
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
        // As `SyncEngine.live`: the permit revoker lets the interrupted batch's hold fail closed before the archive opens.
        let engine = SyncEngine(radio: radio, store: SyncJournalStore(directory: archiveRoot.deletingLastPathComponent(), policy: policy),
                                library: nil, work: work, openArchive: { _ in
            try KeeperArchive(root: archiveRoot, protectedDataAvailable: true, policy: policy)
        }, revokePermit: { try KeeperFreeing.revokePermit(in: archiveRoot) })
        XCTAssertEqual(engine.journal.active?.holdLocked, true, "START was never confirmed: the hold locked at launch")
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
    func testProcessingExtendsAutomaticSpeechWithoutAButtonOrDuplicateWriter() async {
        for shortFirst in [true, false] {
            let budget = RecentSpeechBudget()
            var finishes: [Bool] = []
            XCTAssertTrue(budget.adopt { finishes.append($0) })
            XCTAssertFalse(budget.adopt { _ in XCTFail("Duplicate processing delivery") })
            if shortFirst {
                XCTAssertFalse(budget.expireShort())
                XCTAssertTrue(finishes.isEmpty)
                XCTAssertTrue(budget.expireProcessing())
            } else {
                XCTAssertFalse(budget.expireProcessing())
                XCTAssertTrue(budget.expireShort())
            }
            budget.finish(true)
            XCTAssertEqual(finishes, [false])
            XCTAssertFalse(budget.expireProcessing())
        }
        let live = RecentSpeechBudget()
        var saved: [Bool] = []
        XCTAssertTrue(live.adopt { saved.append($0) })
        XCTAssertFalse(live.expireShort())
        live.finish(true)
        XCTAssertFalse(live.expireProcessing())
        XCTAssertFalse(live.adopt { _ in XCTFail() })
        XCTAssertEqual(saved, [true])

        let returning = RecentSpeechBudget()
        XCTAssertTrue(returning.adopt { saved.append($0) })
        XCTAssertFalse(returning.expireShort())
        XCTAssertFalse(returning.rearmShort(), "Still covered by processing")
        XCTAssertTrue(returning.expireProcessing())
        XCTAssertTrue(returning.rearmShort(), "App is active again")
        XCTAssertFalse(returning.rearmShort())
        XCTAssertTrue(returning.expireShort(), "Next switch must stop an uncovered writer")
        returning.finish(false)
        XCTAssertFalse(returning.rearmShort())
        XCTAssertEqual(saved, [true, false])
    }

    func testOverlappingSchedulingAndSpeechShareOnlyTheCurrentArchiveRead() async throws {
        let scans = AutomaticSpeechRead<Int>()
        let (gate, release) = AsyncStream<Void>.makeStream()
        var reads = 0
        let first = Task { @MainActor in
            try await scans.read(generation: 1) {
                reads += 1
                for await _ in gate { break }
                try Task.checkCancellation()
                return 11
            }
        }
        while reads == 0 { await Task.yield() }
        var joining = false
        let writer = Task { @MainActor in
            joining = true
            return try await scans.read(generation: 1) { reads += 1; return -1 }
        }
        while !joining { await Task.yield() }
        first.cancel()
        let changed = try await scans.read(generation: 2) { reads += 1; return 22 }
        XCTAssertEqual(changed, 22)
        release.finish()
        let value = try await writer.value
        XCTAssertEqual(value, 11)
        do { _ = try await first.value; XCTFail("Cancelled scheduling used a result") }
        catch is CancellationError {}
        XCTAssertEqual(reads, 2)
        let retry = try await scans.read(generation: 2) { reads += 1; return 33 }
        XCTAssertEqual(retry, 33)
        XCTAssertEqual(reads, 3)
    }

    func testSpeechUsesCommittedPagesDuringLongReplayButNeverOpensTheRadioGate() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        let frames = Dictionary(uniqueKeysWithValues: (UInt32(1)...33).map { ($0, realPage($0, session: 3)) })
        h.engine.setStorageForeground(true)
        try h.store.remember(.init(id: device, name: "Test Pendant"))
        let library = try XCTUnwrap(h.engine.library)
        for i in UInt32(1)...32 { _ = try library.ingest(try XCTUnwrap(frames[i]), device: device) }
        h.engine.reloadJournal()
        h.engine.refreshSummary()
        h.engine.setAutoFreeAfterSync(true)
        XCTAssertTrue(h.engine.autoFreeAfterSync)
        startSync(h, oldest: 1, newest: 95_232, total: 95_232)
        func access() -> RecentSpeechObserver.Work.Access {
            RecentSpeechObserver.access(engine: h.engine, available: true)
        }
        XCTAssertEqual(access(), .betweenClips)
        deliver(h, Array(1...31), override: frames)
        XCTAssertEqual(access(), .betweenClips)
        deliver(h, [32], override: frames)
        XCTAssertEqual(h.engine.phase, .receiving)
        XCTAssertEqual(access(), .ready)
        XCTAssertFalse(h.engine.linkReadsAllowed)
        XCTAssertEqual(RecentSpeechObserver.access(engine: h.engine, available: false), .blocked)
        deliver(h, [33], override: frames)
        XCTAssertEqual(access(), .betweenClips, "An actual archive mutation closes the replay exception")
        h.engine.setProtectedDataAvailable(false)
        XCTAssertEqual(access(), .blocked)
        XCTAssertFalse(h.engine.linkReadsAllowed)
    }

    func testInterruptedReplayRequiresFreshDuplicateEvidenceAfterRestart() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        h.engine.setStorageForeground(true)
        try h.store.remember(.init(id: device, name: "Synthetic"))
        let library = try XCTUnwrap(h.engine.library)
        let frames = Dictionary(uniqueKeysWithValues: (UInt32(1)...32).map { ($0, realPage($0, session: 3)) })
        for number in UInt32(1)...32 { _ = try library.ingest(try XCTUnwrap(frames[number]), device: device) }
        h.engine.reloadJournal()
        h.engine.refreshSummary()
        h.engine.setAutoFreeAfterSync(true)
        startSync(h, oldest: 1, newest: 50)
        deliver(h, Array(1...32), override: frames)
        XCTAssertTrue(h.engine.localSpeechDuringReplay)
        h.engine.cancel()
        XCTAssertFalse(h.engine.localSpeechDuringReplay)
        confirmStop(h)
        startSync(h, oldest: 1, newest: 50)
        h.radio.send(.wrote(.startBatch))
        XCTAssertFalse(h.engine.localSpeechDuringReplay, "A new START cannot reuse the prior replay")
        deliver(h, Array(1...31), override: frames)
        XCTAssertFalse(h.engine.localSpeechDuringReplay)
        deliver(h, [32], override: frames)
        XCTAssertTrue(h.engine.localSpeechDuringReplay)
    }

    func testSpeechYieldsIfALongReplayLaterLeavesTheWindowOrBecomesMalformed() async throws {
        for malformed in [false, true] {
            let h = try Harness()
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            h.engine.launch()
            h.engine.setStorageForeground(true)
            try h.store.remember(.init(id: device, name: "Synthetic"))
            let library = try XCTUnwrap(h.engine.library)
            let frames = Dictionary(uniqueKeysWithValues: (UInt32(1)...35).map { ($0, realPage($0, session: 3)) })
            for number in UInt32(1)...35 { _ = try library.ingest(try XCTUnwrap(frames[number]), device: device) }
            h.engine.reloadJournal()
            h.engine.refreshSummary()
            h.engine.setAutoFreeAfterSync(true)
            startSync(h, oldest: 2, newest: 50)
            deliver(h, Array(2...33), override: frames)
            XCTAssertTrue(h.engine.localSpeechDuringReplay)
            if malformed {
                h.radio.send(.payload(notification([try XCTUnwrap(frames[34])]) + Data([0x80])))
                XCTAssertEqual(h.engine.progress?.malformedNotifications, 1)
            } else {
                // An out-of-range page may itself be a valid saved duplicate.
                deliver(h, [1], override: frames)
                XCTAssertEqual(h.engine.progress?.outsideWindow, 1)
            }
            XCTAssertFalse(h.engine.localSpeechDuringReplay)
            deliver(h, [35], override: frames)
            XCTAssertFalse(h.engine.localSpeechDuringReplay)
            XCTAssertFalse(h.engine.linkReadsAllowed)
        }
    }

    func testSpeechRearmsAfterSyncAndUnlockWithoutAView() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        var deliveries: [RecentSpeechObserver.Work.Access] = []
        final class Availability { var unlocked = true }
        let phone = Availability()
        let observer = RecentSpeechObserver(read: {
            .init(access: RecentSpeechObserver.access(engine: h.engine, available: phone.unlocked), archive: 0, retry: 0)
        }, changed: { deliveries.append($0) })
        defer { withExtendedLifetime(observer) {} }
        func waitForDelivery(_ count: Int) async throws {
            for _ in 0..<100 where deliveries.count < count { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertEqual(deliveries.count, count)
        }
        XCTAssertEqual(deliveries, [.ready])
        startSync(h, oldest: 1, newest: 2)
        try await waitForDelivery(2)
        XCTAssertEqual(deliveries.last, .betweenClips)
        deliver(h, [1, 2])
        confirmStop(h)
        try await waitForDelivery(3)
        XCTAssertEqual(deliveries.last, .ready)
        phone.unlocked = false
        h.engine.setProtectedDataAvailable(false)
        try await waitForDelivery(4)
        XCTAssertEqual(deliveries.last, .blocked)
        phone.unlocked = true
        h.engine.setProtectedDataAvailable(true)
        try await waitForDelivery(5)
        XCTAssertEqual(deliveries, [.ready, .betweenClips, .ready, .blocked, .ready])
        XCTAssertEqual(RecentSpeechObserver.access(engine: h.engine, available: false), .blocked)
    }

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

    /// Review of PR #28, round 14, finding 5: while locked, a scan that read every page feeds the run as
    /// on `main`, which finishes its work and asks for no further wake; only a locked scan with a page
    /// it could not read is refused, and that run asks again, as on `main`.
    func testALockedScanThatReadEveryPageFinishesWithoutAnotherWake() async throws {
        XCTAssertTrue(KeeperTranscriptionScan.mayTranscribe(locked: true, unreadablePage: false))
        XCTAssertTrue(KeeperTranscriptionScan.mayTranscribe(locked: false, unreadablePage: true))
        XCTAssertTrue(KeeperTranscriptionScan.mayTranscribe(locked: false, unreadablePage: false))
        XCTAssertFalse(KeeperTranscriptionScan.mayTranscribe(locked: true, unreadablePage: true))
        for unreadablePage in [false, true] {
            var queued = 1
            var requests = 0
            do {
                try await KeeperChargingRun.perform(work: {
                    guard KeeperTranscriptionScan.mayTranscribe(locked: true, unreadablePage: unreadablePage) else {
                        throw CocoaError(.fileReadNoPermission)
                    }
                    queued = 0
                }, needsCharging: { queued > 0 }, request: { requests += 1 })
                XCTAssertFalse(unreadablePage)
            } catch {
                XCTAssertTrue(unreadablePage)
            }
            XCTAssertEqual(queued, unreadablePage ? 1 : 0)
            XCTAssertEqual(requests, unreadablePage ? 1 : 0)
        }
    }

    /// The privacy index's verdict on a scan, as `KeeperMedia.beginScan`'s finish returns it.
    private enum Verdict: Equatable { case accepted, superseded(newer: [String]), rejected }

    /// Review of 7dd4031, Codex finding 1: transcription always works from its own scan, as on `main`.
    /// A newer scan that could not read the last page (two pages where the run's own scan read three)
    /// never reaches the queue, whatever the privacy index says about the run's scan.
    func testTranscriptionAlwaysUsesItsOwnScan() async throws {
        let own = ["dev:1:e1:10:0 10:12:3"]
        let newerShorter = ["dev:1:e1:10:0 10:11:2"]
        for verdict in [Verdict.accepted, .superseded(newer: newerShorter), .rejected] {
            for locked in [false, true] {
                var finished: [[String]?] = []
                let used = try await KeeperTranscriptionScan.scan(
                    read: { own }, finish: { snapshot -> Verdict in finished.append(snapshot); return verdict },
                    locked: { locked }, unreadablePage: { _ in false })
                XCTAssertEqual(used, own, "\(verdict), locked \(locked)")
                XCTAssertEqual(finished, [own])
            }
        }
    }

    /// `main`'s lock rule, unchanged: locked with an unreadable page throws, and the scan is finished as
    /// failed so it never publishes. A failed read is finished as failed; a cancelled one is abandoned.
    func testAScanTheLockRuleRefusesIsNeverPublished() async throws {
        enum Failure: Error { case read }
        var finished: [[String]?] = []
        do {
            _ = try await KeeperTranscriptionScan.scan(
                read: { ["dev:1:e1:10:0 10:11:2"] }, finish: { snapshot -> Verdict in finished.append(snapshot); return .accepted },
                locked: { true }, unreadablePage: { _ in true })
            XCTFail("A locked scan with an unreadable page was used")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileReadNoPermission)
        }
        XCTAssertEqual(finished, [nil])
        let unlocked = try await KeeperTranscriptionScan.scan(
            read: { ["dev:1:e1:10:0 10:11:2"] }, finish: { snapshot -> Verdict in finished.append(snapshot); return .accepted },
            locked: { false }, unreadablePage: { _ in true })
        XCTAssertEqual(unlocked, ["dev:1:e1:10:0 10:11:2"])
        do {
            _ = try await KeeperTranscriptionScan.scan(
                read: { () throws -> [String] in throw Failure.read },
                finish: { snapshot -> Verdict in finished.append(snapshot); return .accepted },
                locked: { false }, unreadablePage: { _ in false })
            XCTFail("A failed read was used")
        } catch Failure.read {}
        do {
            _ = try await KeeperTranscriptionScan.scan(
                read: { () throws -> [String] in throw CancellationError() },
                finish: { snapshot -> Verdict in finished.append(snapshot); return .accepted },
                locked: { false }, unreadablePage: { _ in false })
            XCTFail("A cancelled read was used")
        } catch is CancellationError {}
        XCTAssertEqual(finished, [nil, ["dev:1:e1:10:0 10:11:2"], nil])
    }

    /// Review of 7dd4031, Codex finding 2: a scan the privacy index reports superseded (an old page was
    /// offloaded while it ran) still refreshes the queue with its own recordings and asks for a charging
    /// run, as on `main`, so a new recording is never left unscheduled.
    func testASupersededScanStillRefreshesTheQueueAndRequestsCharging() async throws {
        let own = ["dev:1:e1:10:0 10:12:3", "dev:1:e1:20:0 20:21:2"]
        for verdict in [Verdict.accepted, .superseded(newer: []), .rejected] {
            var refreshed: [[String]] = []
            var requests = 0
            try await KeeperTranscriptionScan.schedule(
                scan: {
                    try await KeeperTranscriptionScan.scan(read: { own }, finish: { _ in verdict },
                                                           locked: { false }, unreadablePage: { _ in false })
                },
                refreshQueue: { refreshed.append($0) }, needsCharging: { true }, request: { requests += 1 })
            XCTAssertEqual(refreshed, [own], "\(verdict)")
            XCTAssertEqual(requests, 1, "\(verdict)")
        }
        var requests = 0
        try await KeeperTranscriptionScan.schedule(scan: { ["a"] }, refreshQueue: { _ in }, needsCharging: { false },
                                                   request: { requests += 1 })
        XCTAssertEqual(requests, 0)
    }
}

@MainActor
final class AutoSyncTests: XCTestCase, @unchecked Sendable {
    /// A previously qualified recorder goes out of range during a real automatic batch.
    private func streaming(_ h: Harness) {
        h.engine.launch()
        startSync(h, oldest: 1, newest: 1)
        deliver(h, [1])
        confirmStop(h)
        h.engine.wakeAutomatic(.foreground)
        h.radio.restore(device, state: .connected)
        h.radio.send(.payload(status(oldest: 1, newest: 6, request: h.radio.lastRequest)))
        deliver(h, [1, 2])
        XCTAssertEqual(h.engine.phase, .receiving)
        XCTAssertEqual(h.engine.journal.active?.startConfirmed, true)
        XCTAssertEqual(h.engine.journal.active?.held, false)
    }

    func testWalkAwayDuringAutomaticSyncReturnsThroughFreshOffAndPreflight() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        streaming(h)
        let batch = try XCTUnwrap(h.engine.journal.active?.id)
        let stale = h.radio.event
        h.radio.drop(detail: "CBError 6: The connection timed out.")
        XCTAssertEqual(h.engine.phase, .finding)
        h.radio.send(.found(device, "Original"))
        h.radio.send(.unreachable("Lost range"))
        XCTAssertTrue(h.engine.recoveryNeeded)
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(h.radio.standing, device)
        XCTAssertNil(services.state.lastAutomatic)
        let count = h.radio.commands.count
        h.radio.onConnection?(UUID(), .returned)
        h.radio.onConnection?(device, .adopted)
        XCTAssertEqual(h.engine.phase, .idle)
        h.clock.date += 5
        let returned = try XCTUnwrap(h.radio.onConnection)
        returned(device, .connected)
        guard h.engine.phase == .finding else { return XCTFail("The original came back but recovery never started") }
        XCTAssertEqual(h.radio.searches.last, .saved(device))
        XCTAssertEqual(h.radio.freshLookups.last, true)
        h.radio.send(.found(UUID(), "Other"))
        XCTAssertEqual(h.engine.phase, .finding)
        h.radio.restore(device, state: .disconnected)
        h.radio.ready()
        h.radio.send(.wrote(.stopBatch))
        let off = h.radio.lastRequest
        stale?(.payload(offStatus(request: off)))
        h.radio.send(.payload(offStatus(request: off - 1)))
        h.radio.send(.payload(offStatus(request: off, mode: 1)))
        XCTAssertEqual(h.engine.journal.active?.id, batch)
        XCTAssertTrue(h.engine.recoveryNeeded)
        XCTAssertEqual(Array(h.radio.commands.dropFirst(count)), [.stopBatch, .status])
        h.radio.send(.payload(offStatus(request: off)))
        XCTAssertEqual(h.engine.lastOutcome?.result, .interrupted)
        XCTAssertNil(services.state.lastAutomatic)
        XCTAssertFalse(h.engine.recoveryNeeded)
        guard h.engine.phase == .finding else { return XCTFail("Awaiting a new search for normal sync") }
        h.radio.restore(device, state: .connected)
        XCTAssertEqual(h.radio.commands.last, .status)
        h.radio.send(.payload(status(oldest: 1, newest: 7, request: h.radio.lastRequest)))
        XCTAssertEqual(h.engine.phase, .receiving)
        XCTAssertEqual(h.engine.journal.active?.origin, .automatic)
        XCTAssertNotEqual(h.engine.journal.active?.id, batch)
        deliver(h, [1, 2, 3, 4, 5, 6, 7])
        confirmStop(h)
        XCTAssertEqual(h.engine.summary.pages, 7)
        XCTAssertEqual(services.state.lastAutomatic, h.clock.date)
        returned(device, .returned)
        XCTAssertEqual(h.engine.phase, .idle, "An old standby callback must not interrupt the new one")
    }

    func testBluetoothUnavailableAfterPartialMessageResumesAutomaticallyWithStorageStillLocked() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        streaming(h)
        // Simulate a configured but unavailable coordinator. The lock must
        // stay in the journal even after fresh STOP confirmation.
        h.engine.makeFreeing = { _, _ in throw StorageFreeingError.unavailable }
        XCTAssertTrue(h.engine.todayTransferStatus?.contains("already saved") == true)
        h.radio.notify(scalar(1, 45) + scalar(2, 0) + scalar(3, 2) + message(4, Data([1, 2, 3])))
        XCTAssertFalse(h.radio.unfinishedMessages.isEmpty)
        h.radio.unavailable = KeeperRadioPower.off
        h.radio.drop()
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertTrue(h.engine.recoveryNeeded)
        XCTAssertTrue(h.engine.todayTransferStatus?.contains("retry automatically") == true)
        XCTAssertTrue(h.engine.journal.storageLockPending != nil)
        XCTAssertEqual(services.state.failures, 0)
        let requests = h.radio.searches.count
        h.engine.wakeAutomatic(.foreground)
        XCTAssertEqual(h.radio.searches.count, requests)
        h.radio.unavailable = nil
        h.radio.onConnection?(device, .returned)
        XCTAssertEqual(h.radio.standing, nil)
        XCTAssertEqual(h.radio.searches.count, requests + 1)
        h.radio.restore(device, state: .disconnected)
        h.radio.ready()
        confirmStop(h)
        XCTAssertEqual(h.engine.phase, .finding)
        XCTAssertTrue(h.engine.journal.storageLockPending != nil)
        XCTAssertTrue(services.state.enabled)
    }

    func testManualFreeRequiresSyncInsteadOfSilentlyCancellingWithPendingFiles() async throws {
        let h = try Harness(services: AutomationSpy())
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.setStorageForeground(true)
        h.engine.launch()
        let window = { status(oldest: 1, newest: 66, request: h.radio.lastRequest) }
        startSync(h, oldest: 1, newest: 66)
        deliver(h, Array(1...66))
        h.radio.send(.wrote(.stopBatch))
        h.radio.send(.payload(window()))
        XCTAssertTrue(h.engine.canFreeArchivedBacklog)
        let folder = h.archiveRoot.appending(path: "recovery/pending")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for _ in 0..<2 {
            try Data([1]).write(to: folder.appending(path: "\(UUID().uuidString)-.pending-\(UUID().uuidString)"))
        }
        h.engine.refreshSummary()
        let commands = h.radio.commands
        XCTAssertFalse(h.engine.canFreeArchivedBacklog)
        XCTAssertTrue(h.engine.manualFreeBlock?.contains("2 pending archive files") == true)
        XCTAssertFalse(h.engine.syncToVerifyCopies)
        h.engine.setAutoFreeAfterSync(true)
        XCTAssertTrue(h.engine.syncToVerifyCopies)
        XCTAssertFalse(h.engine.canFreeArchivedBacklog)
        // A confirmation that was already on screen cannot silently switch to another operation.
        h.engine.freeArchivedPendantStorage()
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(h.engine.message, h.engine.manualFreeBlock)
        XCTAssertEqual(h.radio.commands, commands)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 2)

        // A recent unchanged status cannot prove the interrupted writes. An
        // automatic check must collect a real batch before it can verify them.
        h.clock.date += 60
        h.engine.wakeAutomatic(.foreground)
        h.radio.send(.found(device, "Synthetic"))
        h.radio.ready()
        h.radio.send(.payload(window()))
        XCTAssertEqual(Array(h.radio.commands.dropFirst(commands.count)), [.status, .startBatch])
        XCTAssertEqual(h.engine.phase, .receiving)
    }

    @MainActor
    func testInterruptedSavesAreSeparateFromSkippedFilesAndStayInBackups() async {
        var summary = ArchiveSummary()
        summary.recoveredPendingFiles = 2
        XCTAssertEqual(summary.skippedFileCount, 0)
        XCTAssertFalse(summary.hasNonPendingEvidence)
        XCTAssertTrue(summary.hasEvidence)
        XCTAssertTrue(summary.canExport)
        summary.conflictFiles = 1
        summary.unverifiedFiles = 4
        summary.quarantinedFiles = 3
        XCTAssertEqual(summary.skippedFileCount, 8)
        XCTAssertTrue(summary.hasNonPendingEvidence)
    }

    @MainActor
    func testPendingFilesExplainRepeatedCopiesWithoutChangingAutoFree() async throws {
        let h = try Harness(services: AutomationSpy())
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        startSync(h, oldest: 1, newest: 1)
        deliver(h, [1])
        confirmStop(h)
        h.engine.setAutoFreeAfterSync(true)
        XCTAssertNil(h.engine.autoFreeEvidenceNotice)
        let folder = h.archiveRoot.appending(path: "recovery/pending")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data([1]).write(to: folder.appending(path: "example"))
        h.engine.refreshSummary()
        XCTAssertTrue(h.engine.autoFreeEvidenceNotice?.contains("One interrupted file still needs verification") == true)
        XCTAssertEqual(h.engine.interruptedCopies?.copies, [.unmatched])
        let commands = h.radio.commands
        h.engine.inspectInterruptedCopies()
        XCTAssertEqual(h.engine.interruptedCopies?.matched, 0)
        XCTAssertNotNil(h.engine.lastCopyInspection)
        XCTAssertEqual(h.radio.commands, commands, "A local inspection must never start a sync or reclaim storage")
        XCTAssertTrue(h.engine.autoFreeAfterSync)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appending(path: "example").path))
        h.engine.setAutoFreeAfterSync(false)
        XCTAssertNil(h.engine.autoFreeEvidenceNotice)
    }

    func testManualRecoveryReleasesStandbyAndStatusOnlyRemainsStatusOnly() async throws {
        for checkOnly in [true, false] {
            let h = try Harness(services: AutomationSpy())
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            streaming(h)
            h.radio.drop()
            h.scheduler.fire()
            XCTAssertEqual(h.radio.standing, device)
            let stale = h.radio.onConnection
            let before = h.radio.commands.count
            if checkOnly { h.engine.checkOnFreshConnection() } else { h.engine.stopInterruptedSync() }
            XCTAssertNil(h.radio.standing)
            XCTAssertTrue(h.engine.automation?.state.enabled == true)
            stale?(device, .returned)
            h.radio.restore(device, state: .disconnected)
            h.radio.ready()
            if checkOnly {
                h.radio.send(.payload(offStatus(request: h.radio.lastRequest)))
                XCTAssertEqual(Array(h.radio.commands.dropFirst(before)), [.status])
            } else {
                confirmStop(h)
                XCTAssertEqual(Array(h.radio.commands.dropFirst(before)), [.stopBatch, .status])
            }
            XCTAssertEqual(h.engine.phase, .idle)
            XCTAssertFalse(h.engine.recoveryNeeded)
            XCTAssertNil(h.engine.syncInterruptionNotice)
            XCTAssertEqual(h.radio.standing, device)
        }
    }

    func testServiceInterruptionCanUseTheFirstReturnWithoutBackoff() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        streaming(h)
        h.radio.send(.disconnected("Bluetooth service interrupted"))
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertTrue(h.engine.recoveryNeeded)
        XCTAssertEqual(services.state.failures, 0)
        XCTAssertNil(services.state.retryAt)
        h.radio.onConnection?(device, .connected)
        XCTAssertEqual(h.engine.phase, .finding)
    }

    func testSecondDropAfterReturnAndMissCannotStartAnotherImmediateCycle() async throws {
        let h = try Harness(services: AutomationSpy())
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        streaming(h)
        h.radio.drop()
        h.scheduler.fire()
        h.radio.onConnection?(device, .returned)
        h.radio.restore(device, state: .disconnected)
        h.radio.ready()
        confirmStop(h)
        h.radio.restore(device, state: .connected)
        h.radio.send(.payload(status(oldest: 1, newest: 7, request: h.radio.lastRequest)))
        deliver(h, [1, 2])
        h.radio.drop()
        h.scheduler.fire()
        XCTAssertTrue(h.engine.recoveryNeeded)
        let count = h.radio.searches.count
        h.radio.onConnection?(device, .returned)
        XCTAssertEqual(h.radio.searches.count, count)
        XCTAssertEqual(h.engine.phase, .idle)
        h.clock.date += AutoSyncScheduler.appSwitchSpacing
        h.scheduler.fire()
        XCTAssertEqual(h.radio.searches.count, count + 1)
    }

    func testExpiryAfterLinkBeforeReadyKeepsRecoveryWithoutFault() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        streaming(h)
        h.radio.drop()
        h.radio.restore(device, state: .disconnected)
        h.radio.link()
        XCTAssertEqual(h.engine.phase, .connecting)
        h.engine.backgroundTimeExpiring()
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertTrue(h.engine.recoveryNeeded)
        XCTAssertEqual(services.state.failures, 0)
        XCTAssertNil(services.state.retryAt)
    }

    func testTransientDropResumesOnceThenBacksOffAndNeverStartsFromACancelledRecovery() async throws {
        for action in ["continue", "disable", "expire", "cancel"] {
            let services = AutomationSpy()
            let h = try Harness(services: services)
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            streaming(h)
            h.radio.drop()
            h.radio.restore(device, state: .disconnected)
            h.radio.ready()
            if action == "disable" { h.engine.setAutomaticEnabled(false) }
            if action == "expire" { h.background.expiration?() }
            if action == "cancel" { h.engine.cancel() }
            confirmStop(h)
            XCTAssertFalse(h.engine.recoveryNeeded)
            if action == "expire" {
                XCTAssertEqual(services.state.failures, 0)
                XCTAssertNil(services.state.retryAt)
            }
            if action == "continue" {
                XCTAssertEqual(h.engine.phase, .finding)
                h.radio.restore(device, state: .connected)
                h.radio.send(.payload(status(oldest: 1, newest: 7, request: h.radio.lastRequest)))
                deliver(h, [1, 2, 3])
                h.radio.drop()
                h.radio.restore(device, state: .disconnected)
                h.radio.ready()
                confirmStop(h)
                XCTAssertNotNil(services.state.retryAt)
            }
            XCTAssertEqual(h.engine.phase, .idle, action)
            XCTAssertNil(services.state.lastAutomatic)
        }
    }

    func testShortReturnWakeWaitsForEnoughTimeAndCleanupExpiryKeepsTheGate() async throws {
        let h = try Harness(services: AutomationSpy())
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        streaming(h)
        h.radio.drop()
        h.scheduler.fire()
        h.background.remainingBackgroundTime = 2
        h.radio.onConnection?(device, .returned)
        XCTAssertEqual(h.engine.phase, .idle)
        h.background.remainingBackgroundTime = 25
        var results: [Bool] = []
        h.engine.backgroundRefresh { results.append($0) }
        XCTAssertEqual(h.engine.phase, .finding)
        h.engine.expireRefresh()
        XCTAssertEqual(results, [false])
        XCTAssertTrue(h.engine.recoveryNeeded)
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(h.radio.standing, device)
        XCTAssertEqual(h.engine.automation?.state.failures, 0)
        XCTAssertNil(h.engine.automation?.state.retryAt)
    }

    func testReturnMissSpacesRepeatedLinksAndFinishesSkippedRefresh() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        streaming(h)
        services.isInBackground = true
        h.radio.drop()
        h.scheduler.fire()
        var results: [Bool] = []
        let searches = h.radio.searches.count
        h.engine.backgroundRefresh { results.append($0) }
        XCTAssertEqual(results, [true], "A scheduled skip must release the refresh immediately")
        XCTAssertEqual(h.radio.searches.count, searches)
        h.radio.onConnection?(device, .connected)
        XCTAssertEqual(h.engine.phase, .finding)
        h.scheduler.fire()
        XCTAssertEqual(h.engine.phase, .idle)
        let count = h.radio.searches.count
        h.radio.onConnection?(device, .connected)
        h.radio.onConnection?(device, .returned)
        XCTAssertEqual(h.radio.searches.count, count)
        XCTAssertEqual(h.engine.phase, .idle)
        let interval = try XCTUnwrap(h.scheduler.live?.seconds)
        XCTAssertEqual(interval, AutoSyncScheduler.appSwitchSpacing)
        h.clock.date += interval
        h.scheduler.fire()
        XCTAssertEqual(h.radio.searches.count, count + 1)
    }

    func testLockedReturnNeedsDurableRetirementBeforeAnotherCopy() async throws {
        for fail in [false, true] {
            let policy = FaultPolicy()
            let h = try Harness(policy: policy, services: AutomationSpy())
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            streaming(h)
            let original = try XCTUnwrap(h.engine.journal.active?.id)
            h.engine.setProtectedDataAvailable(false)
            h.radio.drop()
            h.scheduler.fire()
            h.radio.onConnection?(device, .returned)
            XCTAssertEqual(h.engine.phase, .finding)
            h.radio.restore(device, state: .disconnected)
            h.radio.ready()
            policy.failJournal = fail
            let searches = h.radio.searches.count
            confirmStop(h)
            if fail {
                XCTAssertTrue(h.engine.recoveryNeeded)
                XCTAssertEqual(h.engine.journal.active?.id, original)
                XCTAssertEqual(h.radio.searches.count, searches)
                XCTAssertEqual(h.engine.phase, .idle)
            } else {
                XCTAssertEqual(h.engine.lastOutcome?.id, original)
                XCTAssertNil(h.engine.journal.active)
                XCTAssertEqual(h.engine.phase, .finding)
                h.radio.restore(device, state: .connected)
                h.radio.send(.payload(status(oldest: 1, newest: 7, request: h.radio.lastRequest)))
                XCTAssertEqual(h.engine.phase, .receiving)
                XCTAssertFalse(h.engine.protectedDataAvailable)
            }
        }
    }

    func testImmediateRetryOfManualBatchKeepsManualOrigin() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        startSync(h, oldest: 1, newest: 1)
        deliver(h, [1])
        confirmStop(h)
        startSync(h, oldest: 1, newest: 5)
        deliver(h, [1, 2])
        h.radio.drop()
        h.radio.restore(device, state: .disconnected)
        h.radio.ready()
        confirmStop(h)
        XCTAssertEqual(h.engine.phase, .finding)
        h.radio.restore(device, state: .connected)
        h.radio.send(.payload(status(oldest: 1, newest: 7, request: h.radio.lastRequest)))
        XCTAssertEqual(h.engine.journal.active?.origin, .manual)
        deliver(h, [1, 2, 3, 4, 5, 6, 7])
        confirmStop(h)
        XCTAssertEqual(h.engine.lastOutcome?.origin, .manual)
        XCTAssertNil(services.state.lastAutomatic)
    }

    func testRecoveryTimerAfterMissRespectsOptOutAndBackoffAfterUnconfirmedStop() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        streaming(h)
        h.radio.drop()
        h.scheduler.fire()
        let delay = try XCTUnwrap(h.scheduler.live?.seconds)
        XCTAssertGreaterThanOrEqual(delay, 60)
        h.clock.date += delay
        h.scheduler.fire()
        XCTAssertEqual(h.engine.phase, .finding)
        h.radio.restore(device, state: .disconnected)
        h.radio.ready()
        h.scheduler.fire()
        XCTAssertTrue(h.engine.recoveryNeeded)
        XCTAssertEqual(services.state.failures, 1)
        h.radio.onConnection?(device, .returned)
        XCTAssertEqual(h.engine.phase, .idle)
        h.engine.setAutomaticEnabled(false)
        h.clock.date += 3600
        h.engine.wakeAutomatic(.foreground)
        XCTAssertTrue(h.engine.recoveryNeeded)
        XCTAssertNil(h.radio.standing)
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertTrue(h.engine.todayTransferStatus?.contains("Pendant › Sync") == true)
    }

    func testAutomaticAudioGetsTimeToTranscribeWithoutDelayingReconnectOrManualSync() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let audio = refreshAudioPages()
        h.engine.launch()
        startSync(h, oldest: 1, newest: 1)
        deliver(h, [1], override: audio)
        confirmStop(h)
        h.engine.wakeAutomatic(.foreground)
        h.radio.restore(device, state: .connected)
        h.radio.send(.payload(status(oldest: 1, newest: 4, request: h.radio.lastRequest)))
        deliver(h, [1, 2, 3, 4], override: audio)
        confirmStop(h)
        let saved = h.clock.date
        let policy = AutoSyncScheduler(services: services)
        let count = h.radio.lookups.count
        XCTAssertTrue(policy.leaveTimeForSpeech([.launch, .foreground, .unlock], recorder: device, now: saved + 119))
        XCTAssertFalse(policy.leaveTimeForSpeech([.foreground], recorder: UUID(), now: saved))
        XCTAssertFalse(policy.leaveTimeForSpeech([.foreground], recorder: device, now: saved - 1))
        XCTAssertFalse(policy.leaveTimeForSpeech([.unlock, .reconnect], recorder: device, now: saved))
        XCTAssertFalse(policy.leaveTimeForSpeech([.foreground], recorder: device, now: saved + 120))
        h.engine.returnToForeground(protectedDataAvailable: true)
        var refresh: [Bool] = []
        h.engine.backgroundRefresh { refresh.append($0) }
        XCTAssertEqual(refresh, [true])
        XCTAssertEqual(h.radio.lookups.count, count)
        XCTAssertEqual(services.state.lastCheck, saved)
        XCTAssertTrue(h.engine.linkReadsAllowed)
        _ = h.engine.syncNow()
        XCTAssertEqual(h.radio.lookups.count, count + 1)
        policy.succeeded(automatic: true, snapshot: try snapshot(), recorder: device, now: saved, skipped: false)
        XCTAssertFalse(policy.leaveTimeForSpeech([.foreground], recorder: device, now: saved))
    }

    func testSpeechWakeChecksOnlyOverdueSyncAndReleasesOnlyItsOwnSearch() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        startSync(h, oldest: 1, newest: 1)
        deliver(h, [1], override: refreshAudioPages())
        confirmStop(h)
        let count = h.radio.lookups.count
        let policy = try XCTUnwrap(h.engine.automation)
        services.isInBackground = true
        h.engine.checkAfterSpeech(id: UUID()) { XCTAssertTrue($0) }
        h.clock.date += policy.interval
        services.isInBackground = false
        h.engine.checkAfterSpeech(id: UUID()) { XCTAssertTrue($0) }
        XCTAssertEqual(h.radio.lookups.count, count)
        services.isInBackground = true
        h.background.remainingBackgroundTime = 30
        let id = UUID()
        var results: [Bool] = []
        h.engine.checkAfterSpeech(id: id) { results.append($0) }
        h.engine.checkAfterSpeech(id: UUID()) { XCTAssertTrue($0) }
        XCTAssertEqual(h.radio.lookups.count, count + 1)
        h.engine.expireRefresh(id: UUID())
        XCTAssertTrue(results.isEmpty)
        h.engine.expireRefresh(id: id)
        XCTAssertEqual(results, [false])
        policy.setEnabled(false)
        h.clock.date += 3600
        h.engine.checkAfterSpeech(id: UUID()) { XCTAssertTrue($0) }
        XCTAssertEqual(h.radio.lookups.count, count + 1)
    }

    func testUnchangedAutomaticChecksSendOnlyStatusWithoutExtendingTheVerification() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        startSync(h, oldest: 1, newest: 3)
        deliver(h, [1, 2, 3])
        h.radio.send(.wrote(.stopBatch))
        h.radio.send(.payload(status(oldest: 1, newest: 3, request: h.radio.lastRequest)))
        let verified = try XCTUnwrap(services.state.lastVerified)
        let history = h.engine.journal.history
        for elapsed: TimeInterval in [601, 1_200, 3_599, 3_600] {
            h.clock.date = verified + elapsed
            let before = h.radio.commands.count
            h.engine.wakeAutomatic(.foreground)
            h.radio.send(.found(device, "Synthetic"))
            h.radio.ready()
            let request = h.radio.lastRequest
            h.radio.send(.payload(status(oldest: 1, newest: 3, request: request - 1)))
            XCTAssertEqual(h.engine.phase, .checkingStatus)
            h.radio.send(.payload(status(oldest: 1, newest: 3, request: request)))
            if elapsed < 3_600 {
                XCTAssertEqual(Array(h.radio.commands.dropFirst(before)), [.status])
                XCTAssertEqual(h.engine.phase, .idle)
                XCTAssertEqual(services.state.lastVerified, verified)
                XCTAssertNil(services.state.lastAutomatic)
                XCTAssertEqual(services.state.lastCheck, h.clock.date)
                XCTAssertEqual(h.engine.journal.history, history)
                XCTAssertNil(h.engine.journal.active)
            } else {
                XCTAssertEqual(h.engine.phase, .receiving)
                deliver(h, [1, 2, 3])
                confirmStop(h)
            }
        }
    }

    func testAutomaticChecksSkipOnlyCompleteStopCoverage() async throws {
        enum Scenario: CaseIterable { case coveredGrowth, hole, conflict, sealed, changedSession, capacity, archiveChanged, manual }
        for scenario in Scenario.allCases {
            let services = AutomationSpy()
            let h = try Harness(services: services)
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            h.engine.launch()
            startSync(h, oldest: 1, newest: 1)
            deliver(h, [1])
            confirmStop(h)
            let verified = try XCTUnwrap(services.state.lastVerified)
            h.engine.setAutoFreeAfterSync(true)
            // 3 starts open. The final status says 1...4 are sealed and 5 is open.
            h.clock.date += 1_200
            h.engine.wakeAutomatic(.foreground)
            h.radio.send(.found(device, "Synthetic"))
            h.radio.ready()
            h.radio.send(.payload(status(oldest: 1, newest: 3, request: h.radio.lastRequest, free: 98, total: 100)))
            deliver(h, [1, 2])
            h.radio.send(.wrote(.stopBatch))
            deliver(h, scenario == .hole ? [4, 4] : [3, 4])
            if scenario == .conflict { deliver(h, [4], override: [4: page(4, stamp: 1_767_225_610_000)]) }
            h.radio.send(.payload(status(oldest: 1, newest: 5, request: h.radio.lastRequest, free: 96, total: 100)))
            XCTAssertEqual(h.engine.lastOutcome?.confirmedRecordingGrowth, true)
            if scenario == .conflict { XCTAssertEqual(h.engine.lastOutcome?.conflicts, 1) }
            h.clock.date += 1_200
            if scenario == .archiveChanged { KeeperArchive.archiveChanged() }
            let before = h.radio.commands.count
            if scenario == .manual { h.engine.syncNow() } else { h.engine.wakeAutomatic(.foreground) }
            h.radio.send(.found(device, "Synthetic"))
            h.radio.ready()
            h.radio.send(.payload(status(oldest: 1, newest: 5, request: h.radio.lastRequest,
                                         free: scenario == .sealed ? 95 : scenario == .capacity ? 97 : 96,
                                         total: scenario == .capacity ? 101 : 100, session: scenario == .changedSession ? 4 : 3)))
            if scenario == .coveredGrowth {
                XCTAssertEqual(Array(h.radio.commands.dropFirst(before)), [.status])
                XCTAssertEqual(h.engine.phase, .idle)
                XCTAssertEqual(services.state.lastVerified, verified)
            } else {
                XCTAssertEqual(h.engine.phase, .receiving, "\(scenario)")
                h.engine.cancel()
                confirmStop(h)
            }
        }
    }

    func testReopenReminderWorksWithManualOrAutomaticSync() async throws {
        let services = AutomationSpy()
        services.state.enabled = true
        services.state.qualified = true
        let policy = AutoSyncScheduler(services: services)
        let delay: TimeInterval = 6 * 3600
        let now = Date()

        policy.setReminderForeground(true)
        policy.setReminderForeground(false)
        XCTAssertTrue(services.reopenReminders.isEmpty)

        policy.setReminderForeground(true)
        policy.setReopenReminderEnabled(true)
        XCTAssertEqual(services.permissionRequests, 1)
        XCTAssertEqual(services.reopenReminders, [nil])
        policy.setReminderForeground(false)
        policy.setReminderForeground(false)
        policy.unreachable(now: now)
        policy.failed(now: now)
        XCTAssertEqual(services.reopenReminders, [nil, delay])

        policy.succeeded(automatic: true, snapshot: try snapshot(free: 98), recorder: device, now: now, skipped: true)
        XCTAssertEqual(services.reopenReminders, [nil, delay, delay])
        policy.setReminderForeground(true)
        XCTAssertEqual(services.reopenReminders, [nil, delay, delay, nil])

        policy.setEnabled(false)
        policy.setReminderForeground(false)
        XCTAssertEqual(services.reopenReminders, [nil, delay, delay, nil, delay])
        policy.setEnabled(true)
        policy.setReopenReminderEnabled(false)
        XCTAssertEqual(services.reopenReminders, [nil, delay, delay, nil, delay, nil])
    }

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
        // Two occupied slots for pages 1...2. A sample that contradicts its own bounds is never cached (round-2 review).
        let sample = try snapshot(free: 98)
        func decide(_ trigger: AutoSyncScheduler.Trigger, at date: Date, ready: Bool = true, busy: Bool = false,
                    recovery: Bool = false, diskFull: Bool = false) -> AutoSyncScheduler.Decision {
            policy.decision(trigger, now: date, busy: busy, ready: ready, recovery: recovery, diskFull: diskFull)
        }
        for trigger in AutoSyncScheduler.Trigger.allCases { XCTAssertEqual(decide(trigger, at: now), .wait) }
        policy.observe(sample, at: Date())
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
        XCTAssertFalse(policy.recentlyVerified(try snapshot(free: 100), recorder: device, now: now + 1))
        policy.setEnabled(false)
        XCTAssertEqual(decide(.refresh, at: now + 1200), .wait)
    }

    func testStoragePressureAndAttentionNotificationsAreEdgeTriggered() async throws {
        let services = AutomationSpy()
        let policy = AutoSyncScheduler(services: services)
        let now = Date()
        let sample = try snapshot(free: 26)
        policy.observe(sample, at: Date())
        XCTAssertTrue(services.notifications.isEmpty)
        policy.succeeded(automatic: false, snapshot: sample, recorder: device, now: now, skipped: false)
        for (free, delay) in [(26, 1200), (25, 600), (24, 600), (10, 300), (9, 300), (11, 600), (10, 300)] {
            policy.observe(try snapshot(free: UInt64(free)), at: Date())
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
        policy.succeeded(automatic: true, snapshot: sample, recorder: device, now: now + 600, skipped: false, recordingGrew: true)
        XCTAssertNil(policy.state.lastUnreachable)
        XCTAssertEqual(policy.lastSuccessfulCheck, now + 600)
        policy.unreachable(now: now + 900)
        XCTAssertNil(policy.lastSuccessfulCheck)
        policy.succeeded(automatic: true, snapshot: sample, recorder: device, now: now + 1200, skipped: false)
        policy.succeeded(automatic: true, snapshot: sample, recorder: device, now: now + 1300, skipped: true)
        XCTAssertEqual(policy.lastSuccessfulCheck, now + 1300)
        XCTAssertEqual(policy.state.lastVerified, now + 1200)
        XCTAssertNil(policy.state.lastUnreachable)
        // Saved state from before this field existed still loads.
        let legacy = try JSONEncoder().encode(AutoSyncScheduler.State())
        XCTAssertFalse(String(decoding: legacy, as: UTF8.self).contains("lastUnreachable"))
        XCTAssertNil(try JSONDecoder().decode(AutoSyncScheduler.State.self, from: legacy).lastUnreachable)
    }

    func testIdleSyncCatchesUpWithOpenLockedArchiveAndDoesNotStealAnotherWake() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let audio = refreshAudioPages()
        h.engine.launch()
        startSync(h, oldest: 1, newest: 1)
        deliver(h, [1], override: audio)
        confirmStop(h)
        services.isInBackground = true
        h.engine.setProtectedDataAvailable(false)
        h.clock.date += 13 * 3600
        h.background.remainingBackgroundTime = 30
        let count = h.radio.lookups.count
        let id = UUID(), other = UUID()
        var results: [Bool] = []
        h.engine.backgroundRefresh(id: id, idle: true) { results.append($0) }
        XCTAssertEqual(h.radio.lookups.count, count + 1)
        XCTAssertTrue(services.refreshEnabled)
        h.engine.backgroundRefresh(id: other) { XCTAssertFalse($0) }
        h.engine.expireRefresh(id: other)
        XCTAssertTrue(results.isEmpty)
        h.radio.restore(device, state: .connected)
        h.radio.send(.payload(status(oldest: 1, newest: 4, request: h.radio.lastRequest)))
        deliver(h, [1], override: audio)
        XCTAssertTrue(results.isEmpty)
        deliver(h, [2], override: audio)
        XCTAssertEqual(results, [true])
        XCTAssertNil(services.state.backgroundDownload)
        h.engine.expireRefresh(id: id)
        h.background.expiration?()
        XCTAssertEqual(h.engine.phase, .receiving)
        deliver(h, [3, 4], override: audio)
        confirmStop(h)
        XCTAssertEqual(results, [true])
        XCTAssertEqual(services.state.backgroundDownload?.finished, h.clock.date)
        XCTAssertEqual(h.engine.lastOutcome?.origin, .automatic)
        XCTAssertEqual(h.engine.lastOutcome?.newPages, 3)
        XCTAssertEqual(h.radio.lookups.count, count + 1)
    }

    func testIdleSyncWaitsForColdUnlockedArchiveAndExpiresOnlyItsOwnSearch() async throws {
        let services = AutomationSpy()
        let first = try Harness(services: services)
        defer { try? FileManager.default.removeItem(at: first.root) }
        startSync(first, oldest: 1, newest: 1)
        deliver(first, [1])
        confirmStop(first)
        first.close()
        let work = BufferedWork()
        work.hold = true
        let h = try Harness(root: first.root, work: work, services: services, cold: true)
        defer { h.close() }
        h.clock.date += 3600
        services.isInBackground = true
        var results: [Bool] = []
        let owner = UUID()
        h.engine.backgroundRefresh(id: owner, idle: true) { results.append($0) }
        XCTAssertTrue(h.engine.archiveOpening)
        XCTAssertTrue(h.radio.lookups.isEmpty)
        XCTAssertTrue(results.isEmpty)
        work.drain()
        XCTAssertEqual(h.radio.lookups, [device])
        h.engine.expireRefresh(id: UUID())
        XCTAssertTrue(results.isEmpty)
        h.engine.expireRefresh(id: owner)
        h.engine.expireRefresh(id: owner)
        XCTAssertEqual(results, [false])
        XCTAssertNil(services.state.backgroundDownload)
        XCTAssertTrue(services.state.backgroundEvents?.contains { $0.detail.contains("expired") } == true)
    }

    func testIdleSyncHonorsFreshChecksRetryOptOutAndShortGrantAcrossLaunches() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        startSync(h, oldest: 1, newest: 1)
        deliver(h, [1])
        confirmStop(h)
        services.isInBackground = true
        let policy = try XCTUnwrap(h.engine.automation)
        let count = h.radio.lookups.count
        let start = h.clock.date
        XCTAssertEqual(policy.nextCatchUp(at: start), start + 1800)
        h.clock.date += 1799
        var results: [Bool] = []
        h.engine.backgroundRefresh(idle: true) { results.append($0) }
        XCTAssertTrue(services.state.backgroundEvents?.last?.detail.contains("recent check") == true)
        XCTAssertEqual(AutoSyncScheduler(services: services).nextCatchUp(at: start + 1800), start + 3599)
        h.clock.date += 1800
        policy.failed(now: h.clock.date)
        h.engine.backgroundRefresh(idle: true) { results.append($0) }
        XCTAssertEqual(services.state.failures, 1)
        XCTAssertTrue(services.state.backgroundEvents?.last?.detail.contains("retry delay") == true)
        h.clock.date += 1800
        h.background.remainingBackgroundTime = 2
        h.engine.backgroundRefresh(idle: true) { results.append($0) }
        XCTAssertNil(h.background.expiration)
        XCTAssertTrue(services.state.backgroundEvents?.contains { $0.detail.contains("Too little time") } == true)
        h.engine.setAutomaticEnabled(false)
        h.background.remainingBackgroundTime = 30
        h.clock.date += 3600
        h.engine.backgroundRefresh(idle: true) { results.append($0) }
        XCTAssertFalse(services.refreshEnabled)
        XCTAssertEqual(h.radio.lookups.count, count)
        XCTAssertEqual(results, [true, true, true, true])
        XCTAssertNil(services.state.backgroundDownload)
        for _ in 0..<30 { policy.noteBackground("wake", at: h.clock.date) }
        let data = try JSONEncoder().encode(services.state)
        XCTAssertEqual(try JSONDecoder().decode(AutoSyncScheduler.State.self, from: data).backgroundEvents?.count, 24)
    }

    func testAppSwitchUsesOneBudgetedCheckAndTimestampsOnlyCompletedDownload() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        startSync(h, oldest: 1, newest: 1)
        deliver(h, [1])
        confirmStop(h)
        let policy = try XCTUnwrap(h.engine.automation)
        let lookups = h.radio.lookups.count
        services.isInBackground = true
        h.background.remainingBackgroundTime = 30
        policy.setReminderForeground(true)
        h.clock.date += 119
        h.engine.enteredBackground()
        h.clock.date += 1
        h.engine.enteredBackground() // duplicate delivery without a new active scene
        XCTAssertEqual(h.radio.lookups.count, lookups)
        policy.setReminderForeground(true)
        h.engine.enteredBackground()
        XCTAssertEqual(h.radio.lookups.count, lookups + 1)
        XCTAssertNotNil(h.background.expiration)
        h.radio.restore(device, state: .connected)
        h.radio.send(.payload(status(oldest: 1, newest: 3, request: h.radio.lastRequest)))
        deliver(h, [1, 2])
        XCTAssertNil(policy.lastBackgroundSync(for: device))
        policy.setReminderForeground(true)
        h.engine.enteredBackground()
        XCTAssertEqual(h.radio.lookups.count, lookups + 1)
        h.background.expiration?()
        XCTAssertEqual(h.engine.phase, .receiving)
        deliver(h, [3])
        confirmStop(h)
        XCTAssertEqual(h.engine.lastOutcome?.origin, .automatic)
        XCTAssertEqual(h.engine.lastOutcome?.newPages, 2)
        XCTAssertEqual(policy.lastBackgroundSync(for: device), h.clock.date)
    }

    func testAppSwitchDoesNotUndoStop() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        startSync(h, oldest: 1, newest: 1)
        deliver(h, [1])
        confirmStop(h)
        h.clock.date += 180
        h.engine.automation?.setReminderForeground(true)
        h.engine.syncNow()
        XCTAssertEqual(h.engine.phase, .finding)
        h.engine.cancel()
        XCTAssertEqual(h.engine.phase, .idle)
        let lookups = h.radio.lookups.count
        h.engine.enteredBackground()
        XCTAssertEqual(h.radio.lookups.count, lookups)
        XCTAssertEqual(h.engine.phase, .idle)
    }

    func testAppSwitchSkipsShortGrantDisabledSyncAndBackoff() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        startSync(h, oldest: 1, newest: 1)
        deliver(h, [1])
        confirmStop(h)
        let policy = try XCTUnwrap(h.engine.automation)
        let lookups = h.radio.lookups.count
        h.clock.date += 150
        h.background.remainingBackgroundTime = 2
        policy.setReminderForeground(true)
        h.engine.enteredBackground()
        XCTAssertNil(h.background.expiration)
        h.background.remainingBackgroundTime = 30
        h.engine.wakeAutomatic(.interval) // the short grant must not leave a pending fast retry
        XCTAssertEqual(h.radio.lookups.count, lookups)
        policy.failed(now: h.clock.date)
        policy.setReminderForeground(true)
        h.engine.enteredBackground()
        XCTAssertEqual(h.radio.lookups.count, lookups)
        h.engine.setAutomaticEnabled(false)
        h.clock.date += 1300
        policy.setReminderForeground(true)
        h.engine.enteredBackground()
        XCTAssertFalse(services.refreshEnabled)
        XCTAssertEqual(h.radio.lookups.count, lookups)
        XCTAssertNil(policy.lastBackgroundSync(for: device))
    }

    func testBackgroundDownloadSurvivesRelaunchWithoutCountingSkipsOrOtherRecorders() async throws {
        let services = AutomationSpy()
        let sample = try snapshot(free: 98)
        let policy = AutoSyncScheduler(services: services)
        let now = Date()
        let legacy = try JSONDecoder().decode(AutoSyncScheduler.State.self, from: Data(#"{"enabled":true,"qualified":true,"requestedPermission":false,"dailyEnabled":false,"failures":0,"alerts":[],"audioSeconds":0}"#.utf8))
        XCTAssertNil(legacy.backgroundDownload)
        services.isInBackground = true
        policy.succeeded(automatic: true, snapshot: sample, recorder: device, now: now, skipped: true)
        XCTAssertNil(policy.lastBackgroundSync(for: device))
        policy.succeeded(automatic: true, snapshot: try snapshot(free: 100, newest: 1),
                         recorder: device, now: now + 30, skipped: false)
        XCTAssertNil(policy.lastBackgroundSync(for: device))
        var result = SyncOutcome(id: UUID(), peripheral: device, window: nil,
                                 started: now, finished: now + 60, result: .complete)
        policy.downloadCommitted(result)
        result.received = 2
        result.missing = 1
        policy.downloadCommitted(result)
        XCTAssertNil(policy.lastBackgroundSync(for: device))
        result.missing = 0
        policy.downloadCommitted(result)
        services.isInBackground = false
        policy.succeeded(automatic: true, snapshot: sample, recorder: device, now: now + 90, skipped: false)
        services.state = try JSONDecoder().decode(AutoSyncScheduler.State.self, from: JSONEncoder().encode(services.state))
        let restored = AutoSyncScheduler(services: services)
        XCTAssertEqual(restored.lastBackgroundSync(for: device), now + 60)
        XCTAssertNil(restored.lastBackgroundSync(for: UUID()))
        XCTAssertNil(restored.lastBackgroundSync(for: nil))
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

    func testStopEnvelopeDistinguishesTrailingPagesFromControlAndUnknownTraffic() async {
        let ack = message(6, scalar(1, 123))
        let trailing = notification([page(1)])
        XCTAssertTrue(StorageFreeingStatus.isBatchEnvelope(ack))
        XCTAssertTrue(StorageFreeingStatus.isBatchEnvelope(ack + trailing))
        XCTAssertFalse(StorageFreeingStatus.isControlEnvelope(ack + trailing))
        for invalid in [Data(), Data([0xff]), scalar(2, 1), message(6, Data([0xff])), ack + message(9, Data())] {
            XCTAssertFalse(StorageFreeingStatus.isBatchEnvelope(invalid))
        }
    }

    func testAutomaticBacklogSyncCreditsOnlyGrowthCoveredByStop() async throws {
        for extra: UInt32 in [4, 5, 0] {
            let services = AutomationSpy()
            let h = try Harness(services: services)
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            h.engine.launch()
            startSync(h, oldest: 1, newest: 1)
            deliver(h, [1])
            confirmStop(h)
            XCTAssertEqual(h.engine.lastOutcome?.origin, .manual)
            XCTAssertNil(services.state.lastAutomatic)
            let prior = services.state.lastVerified
            h.engine.setAutoFreeAfterSync(true)
            XCTAssertTrue(h.engine.autoFreeAfterSync)
            h.clock.date += 1200
            h.engine.wakeAutomatic(.foreground)
            h.radio.send(.found(device, "Synthetic"))
            h.radio.ready()
            h.radio.send(.payload(status(oldest: 1, newest: 3, request: h.radio.lastRequest, free: 99998)))
            XCTAssertEqual(h.engine.automaticExpectation, "In progress")
            XCTAssertEqual(h.engine.journal.active?.origin, .automatic)
            deliver(h, [1, 2])
            h.radio.send(.wrote(.stopBatch))
            let request = h.radio.lastRequest
            h.radio.send(.payload(message(6, scalar(1, UInt64(request - 1)))))
            deliver(h, [extra])
            // A new session has begun. Page 4 is sealed, 5 is still open, 0 predates the window.
            h.radio.send(.payload(status(oldest: 1, newest: 5, request: request, free: 99996, session: 4)))
            XCTAssertEqual(h.engine.lastOutcome?.origin, .automatic)
            XCTAssertEqual(h.engine.lastOutcome?.outsideWindow, 1)
            XCTAssertEqual(h.engine.lastOutcome?.confirmedRecordingGrowth, extra == 4)
            let report = KeeperDiagnosticReport.build(engine: h.engine)
            XCTAssertTrue(report.contains("origin=manual outsideWindow=0"))
            XCTAssertTrue(report.contains("origin=automatic outsideWindow=1 confirmedGrowth=\(extra == 4)"))
            XCTAssertEqual(services.state.lastAutomatic, extra == 4 ? h.clock.date : nil)
            XCTAssertEqual(services.state.failures, extra == 4 ? 0 : 1)
            XCTAssertEqual(services.state.lastVerified, prior)
            XCTAssertFalse(h.engine.recoveryNeeded)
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
        XCTAssertEqual(h.engine.automaticExpectation, "After current sync")
        h.close()
        h = try Harness(root: h.root, services: services)
        XCTAssertEqual(h.engine.automaticExpectation, "After recovery")
        XCTAssertEqual(h.engine.journal.active?.origin, .manual)
        h.radio.restore(UUID(), state: .connected)
        h.engine.launch()
        XCTAssertEqual(h.engine.automaticExpectation, "Recovering interrupted sync")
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
        XCTAssertEqual(h.engine.lastOutcome?.origin, .manual)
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

    private func refreshAudioPages() -> [UInt32: Data] {
        var audio: [UInt32: Data] = [:]
        for index: UInt32 in 1...4 {
            let packet = Data([0xb8]) + Data(repeating: UInt8(index), count: 39)
            let frame = message(3, scalar(1, 0) + message(2, message(4, packet) + scalar(11, 1)))
            audio[index] = scalar(2, 3) + scalar(4, UInt64(index)) + scalar(5, UInt64(index))
                + message(6, scalar(1, 1_750_000_000_000) + frame)
        }
        return audio
    }

    func testRefreshHandsOffOnlyAfterSustainedArchivedProgressAndFinishesOnce() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let audio = refreshAudioPages()
        h.engine.launch()
        startSync(h, oldest: 1, newest: 2)
        deliver(h, [1, 2], override: audio)
        confirmStop(h)
        let lastSync = services.state.lastAutomatic
        var refresh: [Bool] = []
        h.engine.backgroundRefresh { refresh.append($0) }
        h.radio.send(.found(device, "Original"))
        h.radio.ready()
        h.radio.send(.payload(status(oldest: 1, newest: 4, request: UInt32(h.radio.commands.count))))
        deliver(h, [1], override: audio)
        deliver(h, [1], override: audio)
        XCTAssertTrue(refresh.isEmpty, "One archived index, even twice, does not prove a stream")
        h.engine.setProtectedDataAvailable(false)
        deliver(h, [2], override: audio)
        XCTAssertEqual(refresh, [true])
        XCTAssertEqual(services.state.lastAutomatic, lastSync, "The download has not finished")
        XCTAssertTrue(h.engine.recoveryNeeded)
        h.engine.expireRefresh()
        h.background.expiration?()
        XCTAssertEqual(h.engine.phase, .receiving)
        XCTAssertEqual(h.radio.commands.last, .startBatch)
        guard h.engine.phase == .receiving else { return }
        deliver(h, [3, 4], override: audio)
        confirmStop(h)
        XCTAssertEqual(refresh, [true])
        XCTAssertEqual(h.engine.lastOutcome?.received, 4)
        XCTAssertEqual(h.engine.lastOutcome?.result, .complete)
        XCTAssertFalse(h.engine.recoveryNeeded)
        XCTAssertNotNil(services.state.lastAutomatic)
    }

    func testRefreshExpiryStopsDespiteProgressOnUnexpectedPages() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        startSync(h, oldest: 1, newest: 2)
        deliver(h, [1, 2])
        confirmStop(h)
        var refresh: [Bool] = []
        h.engine.backgroundRefresh { refresh.append($0) }
        h.radio.send(.found(device, "Original"))
        h.radio.ready()
        h.radio.send(.payload(status(oldest: 1, newest: 4, request: UInt32(h.radio.commands.count))))
        deliver(h, [1])
        deliver(h, [1])
        XCTAssertTrue(refresh.isEmpty, "One archived index, even twice, does not prove a stream")
        h.engine.setProtectedDataAvailable(false)
        deliver(h, [2])
        XCTAssertTrue(refresh.isEmpty)
        h.engine.expireRefresh()
        XCTAssertEqual(h.engine.phase, .stopping)
        XCTAssertEqual(h.radio.commands.last, .stopBatch)
        confirmStop(h)
        XCTAssertEqual(refresh, [false])
    }

    func testLockDuringAutomaticWriteContinuesOpenArchiveSync() async throws {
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
        XCTAssertEqual(h.engine.phase, .receiving)
        XCTAssertEqual(h.radio.commands.last, .startBatch)
        work.drain()
        XCTAssertEqual(h.engine.progress?.received, 1)
        deliver(h, [1, 3])
        XCTAssertEqual(h.radio.commands.last, .stopBatch)
        confirmStop(h)
        XCTAssertFalse(h.engine.recoveryNeeded)
        XCTAssertEqual(h.engine.lastOutcome?.result, .complete)
        XCTAssertEqual(h.engine.lastOutcome?.received, 3)
        XCTAssertNotNil(services.state.lastAutomatic)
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
        services.isInBackground = true
        h.clock.date += 3600
        engine.backgroundRefresh(idle: true) { XCTAssertTrue($0) }
        XCTAssertTrue(services.state.backgroundEvents?.last?.detail.contains("waiting for unlock") == true)
        XCTAssertTrue(radio.lookups.isEmpty)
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

    func testAutomaticClockRetryRechecksGrantAndDefersWithoutRecordingUnreachable() async throws {
        for reason in ["grant", "expiry", "refresh", "stop", "retry"] {
            let services = AutomationSpy()
            let h = try Harness(services: services)
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            h.engine.launch()
            startSync(h, oldest: 1, newest: 1)
            deliver(h, [1])
            confirmStop(h)
            services.isInBackground = true
            h.clock.date += 3600
            h.background.remainingBackgroundTime = 30
            h.radio.delaysDisconnect = true
            h.radio.clockResponse = .held
            var completions: [Bool] = []
            h.engine.backgroundRefresh { completions.append($0) }
            h.radio.restore(device, state: .connected)
            h.radio.send(.payload(status(oldest: 1, newest: 2, request: h.radio.lastRequest)))
            XCTAssertEqual(h.radio.clocks.count, 2, reason)
            h.scheduler.fire()
            XCTAssertEqual(h.engine.phase, .disconnecting, reason)
            let count = h.radio.lookups.count
            let commands = h.radio.commands
            switch reason {
            case "grant": h.background.remainingBackgroundTime = 12 // one second to search, below minimumSearch
            case "expiry": h.background.expiration?()
            case "refresh": h.engine.expireRefresh()
            case "stop": h.engine.cancel()
            default: h.background.readings = [30, 2]
            }
            if reason == "expiry" || reason == "stop" { h.scheduler.fire() } else { h.radio.drop() }
            if reason == "retry" {
                XCTAssertEqual(h.engine.phase, .finding)
                XCTAssertEqual(h.radio.lookups.count, count + 1)
                XCTAssertEqual(h.background.readings, [2], "the retry must spend the grant it checked")
                h.background.readings = [] // START takes its own reading after the new link's OFF status.
                h.radio.delaysDisconnect = false
                XCTAssertEqual(h.radio.freshLookups.last, true)
                h.radio.send(.found(device, "Fresh link"))
                h.radio.ready()
                h.radio.send(.payload(status(oldest: 1, newest: 2, request: h.radio.lastRequest)))
                XCTAssertEqual(h.radio.commands.last, .startBatch)
                XCTAssertEqual(h.radio.clocks.count, 2)
                deliver(h, [1, 2])
                confirmStop(h)
            } else {
                XCTAssertEqual(h.engine.phase, .idle, reason)
                XCTAssertEqual(h.radio.lookups.count, count, reason)
                XCTAssertEqual(h.radio.commands, commands, reason)
                XCTAssertEqual(completions, [false], reason)
                XCTAssertNil(h.background.expiration)
            }
            XCTAssertNil(services.state.lastUnreachable, reason)
            XCTAssertNil(services.state.retryAt, reason)
            XCTAssertEqual(services.state.failures, 0, reason)
        }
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
        startSync(h, oldest: 1, newest: 1, total: 1)
        deliver(h, [1])
        confirmStop(h)
        XCTAssertEqual(h.radio.standing, device)
        // The synthetic status is full, so the policy spacing is the five-minute floor.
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

    func testUnreadyBluetoothDoesNotCountAsACompletedOutOfRangeCheck() async throws {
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
        XCTAssertEqual(h.engine.phase, .finding)
        XCTAssertEqual(h.radio.searches.last, .saved(device))
        h.radio.searchState = .waitingForBluetooth
        h.scheduler.fire()
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(h.engine.message, KeeperSearchState.waitingForBluetooth.timeout)
        XCTAssertEqual(completions, [false])
        XCTAssertEqual(services.state.failures, 1)
        XCTAssertEqual(services.state.retryAt, h.clock.date + 300)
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

    func testLockedCaptureQueuesSpeechOnceWithoutReadingProtectedFiles() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        var wakes = 0
        var reads = 0
        startSync(h, oldest: 1, newest: 2)
        h.engine.setProtectedDataAvailable(false)
        h.engine.onNewAudioArchived = { wakes += 1 }
        h.engine.onArchiveNeedsScheduling = { _ in reads += 1 }
        let packet = Data([0xb8]) + Data(repeating: 1, count: 39)
        let audio = message(3, message(2, message(4, packet) + scalar(11, 1)))
        for i: UInt32 in [1, 2] {
            let bytes = scalar(2, 3) + scalar(5, UInt64(i)) + message(6, scalar(1, 1_750_000_000_000) + audio)
            deliver(h, [i], override: [i: bytes])
        }
        confirmStop(h)
        XCTAssertEqual(wakes, 1)
        XCTAssertEqual(reads, 0)
        h.engine.setProtectedDataAvailable(true)
        XCTAssertGreaterThan(reads, 0)
    }

    func testNewAudioPersistsWithoutRefreshingUnchangedSyncSettings() async throws {
        let services = AutomationSpy()
        let scheduler = AutoSyncScheduler(services: services)
        let date = Date(timeIntervalSince1970: 1_750_000_000)
        let invalidated = Progress(totalUnitCount: 1)
        _ = withObservationTracking {
            scheduler.state.storageFraction
        } onChange: { invalidated.cancel() }
        for i in 1...1_000 {
            scheduler.addedAudio(seconds: 0.02, now: date, firstInBatch: i == 1)
            XCTAssertEqual(services.state.audioSeconds, Double(i) * 0.02, accuracy: 0.0001)
        }
        XCTAssertEqual(services.chargingRequests, 1)
        XCTAssertFalse(invalidated.isCancelled)
        scheduler.observeStorage(freePages: 10, totalPages: 100, at: date)
        XCTAssertTrue(invalidated.isCancelled)
        XCTAssertEqual(AutoSyncScheduler(services: services).state.audioSeconds, 20, accuracy: 0.0001)
    }

    func testChargingAndOptionalDailyAudioSummaryCountOnlyNewAudio() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let packet = Data([0xb8]) + Data(repeating: 1, count: 39)
        let audio = message(3, message(2, message(4, packet) + scalar(11, 1)))
        let buffer = scalar(2, 3) + scalar(5, 1) + message(6, scalar(1, 1_750_000_000_000) + audio)
        var wakes = 0
        h.engine.onNewAudioArchived = { wakes += 1 }
        for _ in 0..<2 {
            startSync(h, oldest: 1, newest: 1)
            deliver(h, [1], override: [1: buffer])
            confirmStop(h)
        }
        XCTAssertEqual(services.chargingRequests, 1)
        XCTAssertEqual(wakes, 1, "Replaying a saved clip cannot request another wake")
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

/// Bluetooth pairing and encryption errors: what the owner is told, and nothing else changed.
/// Synthetic errors only. None of these codes has been seen from a real Pendant.
@MainActor
final class PairingHelpTests: XCTestCase, @unchecked Sendable {
    private static let codes: [(domain: String, code: Int, problem: KeeperPairingProblem)] = [
        ("CBErrorDomain", 14, .removedByPendant), ("CBErrorDomain", 15, .encryptionTimedOut),
        ("CBErrorDomain", 16, .tooManyDevices), ("CBATTErrorDomain", 5, .notAuthenticated),
        ("CBATTErrorDomain", 12, .keyTooShort), ("CBATTErrorDomain", 15, .notEncrypted),
    ]

    /// Nil is an ordinary error, which must take the same path in every comparison below.
    private func report(_ problem: KeeperPairingProblem?, _ h: Harness) {
        let match = Self.codes.first { $0.problem == problem }
        h.radio.reportPairing(match.map { NSError(domain: $0.domain, code: $0.code) } ?? NSError(domain: "CBErrorDomain", code: 7))
    }

    /// Where an error can reach the adapter. Each reports the error, then the event `main` already sent.
    private enum Path: CaseIterable { case connect, disconnect, subscription, statusWrite, clockWrite, startWrite, transferDrop, stopWrite }

    private func qualified(_ services: AutomationSpy = AutomationSpy()) throws -> Harness {
        let h = try Harness(services: services)
        h.engine.launch()
        startSync(h, oldest: 1, newest: 1)
        deliver(h, [1])
        confirmStop(h)
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(h.radio.standing, device)
        h.clock.date += 3600
        return h
    }

    private func refuse(_ h: Harness, _ problem: KeeperPairingProblem?) {
        report(problem, h)
        h.radio.send(.failed("Could not connect to the Pendant."))
    }

    private func drop(_ h: Harness, _ problem: KeeperPairingProblem?) {
        report(problem, h)
        h.radio.drop(detail: "synthetic")
    }

    private func accept(_ h: Harness) {
        h.radio.send(.payload(status(oldest: 1, newest: 6, request: h.radio.lastRequest)))
    }

    /// Answers a search with the Pendant and the same error, as often as Keeper asks.
    private func refuseWhileFinding(_ h: Harness, _ problem: KeeperPairingProblem?) {
        for _ in 0..<10 where h.engine.phase == .finding {
            h.radio.send(.found(device, "Synthetic"))
            // A foreground reconnect waits on its timer before it searches.
            if h.engine.phase == .finding { h.scheduler.fire() } else { refuse(h, problem) }
        }
        XCTAssertEqual(h.engine.phase, .idle)
    }

    /// Takes a started attempt into `problem` on `path`, through any reconnect, until it is idle.
    private func fail(_ h: Harness, _ problem: KeeperPairingProblem?, on path: Path) {
        if path == .clockWrite { h.radio.clockResponse = .held }
        if path == .startWrite { h.radio.startResponse = .held }
        XCTAssertEqual(h.engine.phase, .finding)
        h.radio.send(.found(device, "Synthetic"))
        switch path {
        case .connect: refuse(h, problem)
        case .disconnect: drop(h, problem)
        case .subscription: h.radio.link(); refuse(h, problem)
        case .statusWrite: h.radio.ready(); refuse(h, problem)
        case .clockWrite:
            h.radio.ready()
            accept(h)
            report(problem, h)
            h.radio.clockResponse = .success
            h.radio.send(.clockWriteFailed)
            XCTAssertEqual(h.engine.phase, .receiving, "a failed clock write alone does not end the sync")
            drop(h, problem)
        case .startWrite:
            h.radio.ready()
            accept(h)
            report(problem, h)
            h.radio.respondToStart(.failure)
            h.radio.startResponse = .success
            XCTAssertEqual(h.radio.commands.last, .stopBatch, "the failed START is still followed by STOP")
            drop(h, problem)
        case .transferDrop:
            h.radio.ready()
            accept(h)
            deliver(h, [1, 2])
            drop(h, problem)
        case .stopWrite:
            h.radio.ready()
            accept(h)
            deliver(h, [1, 2])
            h.engine.cancel()
            XCTAssertEqual(h.radio.commands.last, .stopBatch)
            report(problem, h)
            h.radio.send(.failed("Pendant write failed: synthetic."))
        }
        refuseWhileFinding(h, problem)
    }

    private func failAutomatic(_ h: Harness, _ problem: KeeperPairingProblem?, on path: Path = .connect) {
        h.engine.wakeAutomatic(.foreground)
        fail(h, problem, on: path)
    }

    // MARK: Behaviour is unchanged

    /// Everything Keeper does with the radio, timers, alerts, saved state and storage. Only the help may differ.
    private func trace(_ h: Harness) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let services = h.engine.automation?.services as? AutomationSpy
        return """
        phase \(h.engine.phase) canSync \(h.engine.canSync) recovery \(h.engine.recoveryNeeded) next \(h.engine.automaticExpectation)
        message \(h.engine.message) interrupted \(h.engine.interruptedSyncMessage ?? "-")
        radio \(h.radio.lookups) fresh \(h.radio.freshLookups) connects \(h.radio.connects) commands \(h.radio.commands) \
        clocks \(h.radio.clocks.count) cancels \(h.radio.cancellations) retires \(h.radio.retirements) standing \(String(describing: h.radio.standing))
        timers \(h.scheduler.timers.map { "\($0.seconds)\($0.cancelled ? "x" : "")" })
        alerts \(services?.notifications ?? []) refresh \(services?.refreshEnabled ?? false) reminders \(services?.reopenReminders.count ?? 0)
        state \(String(decoding: try encoder.encode(services?.state), as: UTF8.self))
        storage \(h.engine.storageFreeingNotice ?? "-") waiting \(h.engine.autoFreeWaitingForUnlock) pending \(h.engine.storagePending)
        """
    }

    /// `rounds` of every automatic route after the first failure, each meeting the same error again.
    private func playOn(_ h: Harness, _ problem: KeeperPairingProblem?, rounds: Int = 2) throws -> [String] {
        var steps = [try trace(h)]
        for _ in 1...rounds {
            for trigger in AutoSyncScheduler.Trigger.allCases { h.engine.wakeAutomatic(trigger) }
            steps.append(try trace(h))
            refuseWhileFinding(h, problem)
            if let timer = h.scheduler.live {
                h.clock.date += timer.seconds
                h.scheduler.fire()
                steps.append(try trace(h))
                refuseWhileFinding(h, problem)
            }
            var finished: [Bool] = []
            h.engine.backgroundRefresh { finished.append($0) }
            refuseWhileFinding(h, problem)
            h.engine.enteredBackground()
            refuseWhileFinding(h, problem)
            steps.append("\(finished) " + (try trace(h)))
            h.clock.date += 7200
            h.radio.onConnection?(device, .returned)
            steps.append(try trace(h))
            refuseWhileFinding(h, problem)
        }
        steps.append(try trace(h))
        return steps
    }

    func testAnAttemptThatMeetsAPairingErrorBehavesLikeAnyOtherFailure() async throws {
        for manual in [false, true] {
            for path in Path.allCases {
                func run(_ problem: KeeperPairingProblem?) throws -> [String] {
                    let h = try qualified()
                    defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
                    if manual {
                        h.engine.setStorageForeground(true)
                        h.engine.syncNow()
                        fail(h, problem, on: path)
                    } else { failAutomatic(h, problem, on: path) }
                    XCTAssertEqual(h.engine.pairingTrouble != nil, problem != nil, "\(path)")
                    return try playOn(h, problem)
                }
                let ordinary = try run(nil)
                XCTAssertGreaterThan(Set(ordinary).count, 4, "the comparison covers real work")
                for problem in KeeperPairingProblem.allCases {
                    let paired = try run(problem)
                    XCTAssertEqual(paired.count, ordinary.count, "\(problem) on \(path), manual \(manual)")
                    for (a, b) in zip(paired, ordinary) { XCTAssertEqual(a, b, "\(problem) on \(path), manual \(manual)") }
                }
            }
        }
    }

    /// The adapter handles an ordinary error on the standing connection without telling the engine. A pairing error is
    /// told, and must leave everything as it was.
    func testAStandingConnectionThatMeetsAPairingErrorIsUntouched() async throws {
        func run(_ problem: KeeperPairingProblem?) throws -> [String] {
            let h = try qualified()
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            var steps: [String] = []
            for _ in 0..<5 {
                if let problem { h.radio.onConnection?(device, .pairingFailed(problem)) }
                steps.append(try trace(h))
                h.clock.date += 400
            }
            if let problem {
                XCTAssertEqual(h.engine.pairingHelp, KeeperPairingHelp(problem, other: false))
                h.radio.onConnection?(UUID(), .pairingFailed(problem))
            }
            h.radio.onConnection?(device, .returned)
            XCTAssertEqual(h.engine.phase, .finding, "its return still starts a sync")
            steps.append(try trace(h))
            refuseWhileFinding(h, problem)
            return steps + (try playOn(h, problem))
        }
        let ordinary = try run(nil)
        for problem in KeeperPairingProblem.allCases { XCTAssertEqual(try run(problem), ordinary, "\(problem)") }
    }

    /// A complete sync that locked before Auto-free could run, so its check waits for the unlock.
    private func waitingAutoFree(automatic: Bool) throws -> Harness {
        let h = try Harness(services: AutomationSpy())
        h.engine.setStorageForeground(true)
        try h.store.remember(.init(id: device, name: "Synthetic"))
        h.engine.reloadJournal()
        h.engine.refreshSummary()
        h.engine.setAutoFreeAfterSync(true)
        h.radio.storageWriter = { _ in XCTFail("no storage write in this test") }
        h.engine.launch()
        h.engine.syncNow()
        h.radio.send(.found(device, "Synthetic"))
        h.radio.ready()
        h.radio.send(.payload(status(oldest: 1030, newest: 1100, request: h.radio.lastRequest, free: 930, total: 1000, session: 52)))
        XCTAssertEqual(h.engine.phase, .receiving)
        h.engine.setStorageForeground(false)
        h.engine.setProtectedDataAvailable(false)
        deliver(h, Array(1030...1099))
        h.radio.send(.wrote(.stopBatch))
        h.radio.send(.payload(status(oldest: 1030, newest: 1100, request: h.radio.lastRequest, free: 930, total: 1000, session: 52)))
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertTrue(h.engine.autoFreeWaitingForUnlock)
        // The sync above turned it on.
        if !automatic { h.engine.setAutomaticEnabled(false) }
        return h
    }

    private func waitForStatusRequest(_ h: Harness, after count: Int) async {
        for _ in 0..<500 where h.radio.commands.count == count { await Task.yield() }
        XCTAssertEqual(h.radio.commands.last, .status)
    }

    func testAutoFreeAfterAPairingErrorBehavesAsAfterAnyOther() async throws {
        enum Point: CaseIterable { case standing, connect, statusWrite, statusReply }
        for automatic in [true, false] {
            for point in Point.allCases {
                func run(_ problem: KeeperPairingProblem?) async throws -> [String] {
                    let h = try waitingAutoFree(automatic: automatic)
                    defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
                    if point == .standing, let problem { h.radio.onConnection?(device, .pairingFailed(problem)) }
                    var steps = [try trace(h)]
                    h.clock.date += 60
                    h.engine.setStorageForeground(true)
                    h.engine.setProtectedDataAvailable(true)
                    XCTAssertEqual(h.engine.phase, .finding, "the waiting check still runs")
                    XCTAssertFalse(h.engine.autoFreeWaitingForUnlock)
                    steps.append(try trace(h))
                    h.radio.send(.found(device, "Synthetic"))
                    if point == .connect { refuse(h, problem) } else {
                        let count = h.radio.commands.count
                        h.radio.ready()
                        await waitForStatusRequest(h, after: count)
                        steps.append(try trace(h))
                        if point == .statusWrite { refuse(h, problem) } else {
                            h.radio.send(.statusWritten(h.radio.lastRequest))
                            if point == .statusReply { drop(h, problem) } else {
                                h.radio.send(.payload(status(oldest: 1030, newest: 1100, request: h.radio.lastRequest,
                                                             free: 930, total: 1000, session: 53)))
                                for _ in 0..<50 { await Task.yield() }
                                XCTAssertNil(h.engine.pairingTrouble, "the storage check's reply is an answer")
                            }
                        }
                    }
                    // Foreground reconnects while freeing, bounded as before.
                    for _ in 0..<40 {
                        for _ in 0..<50 { await Task.yield() }
                        if h.engine.phase == .idle { break }
                        steps.append(try trace(h))
                        if h.engine.phase == .finding { refuseWhileFinding(h, problem) }
                    }
                    XCTAssertEqual(h.engine.phase, .idle)
                    for _ in 0..<50 { await Task.yield() }
                    return steps + (try playOn(h, problem, rounds: 1))
                }
                let ordinary = try await run(nil)
                for problem in KeeperPairingProblem.allCases {
                    let paired = try await run(problem)
                    XCTAssertEqual(paired, ordinary, "\(problem) at \(point), automatic sync \(automatic)")
                }
            }
        }
    }

    // MARK: What the owner is told

    func testOnlyTheSixPairingCodesInTheirOwnDomainAreRecognized() async {
        for (domain, code, problem) in Self.codes {
            XCTAssertEqual(KeeperPairingProblem(domain: domain, code: code), problem)
            XCTAssertEqual(KeeperPairingProblem(NSError(domain: domain, code: code)), problem)
            // Still an ordinary failure to the connect path, never "out of range".
            XCTAssertEqual(KeeperConnectFailure(domain: domain, code: code), .problem)
        }
        for code in 0...20 {
            if ![14, 15, 16].contains(code) { XCTAssertNil(KeeperPairingProblem(domain: "CBErrorDomain", code: code), "CBError \(code)") }
            if ![5, 12, 15].contains(code) { XCTAssertNil(KeeperPairingProblem(domain: "CBATTErrorDomain", code: code), "ATT \(code)") }
            XCTAssertNil(KeeperPairingProblem(domain: NSCocoaErrorDomain, code: code))
        }
        XCTAssertNil(KeeperPairingProblem(nil))
    }

    /// Review finding (PR #105): iPhone Settings can list two entries the owner can't tell apart, so forgetting must
    /// depend on being sure, in the step itself.
    func testForgettingAPendantDependsOnBeingSureWhichOneItIs() async throws {
        let help = KeeperPairingHelp(.removedByPendant, other: false)
        let step = try XCTUnwrap(help.steps.first)
        let condition = try XCTUnwrap(step.range(of: "Only if you’re sure which entry is this Pendant"), step)
        let action = try XCTUnwrap(step.range(of: "Forget This Device"), step)
        XCTAssertLessThan(condition.lowerBound, action.lowerBound, "the condition comes first")
        XCTAssertTrue(step.contains("If more than one entry could be it, or you aren’t sure, don’t forget any."), step)
        XCTAssertTrue(step.contains("Send a diagnostic report"), step)
        XCTAssertEqual(help.steps.filter { $0.localizedCaseInsensitiveContains("forget") }, [step], "no other step says to forget")
        XCTAssertTrue(help.steps[2].contains("If a pairing request appears, accept it."))
    }

    func testEveryOtherVersionNeverSuggestsForgetting() async {
        for problem in KeeperPairingProblem.allCases {
            for other in [true, false] {
                let help = KeeperPairingHelp(problem, other: other)
                let text = ([help.title, help.explanation, help.warning, KeeperPairingHelp.notice(other: other)] + help.steps)
                    .joined(separator: "\n")
                if problem != .removedByPendant || other {
                    XCTAssertFalse(help.steps.contains { $0.localizedCaseInsensitiveContains("forget") }, text)
                    XCTAssertTrue(help.steps[0].contains("closer"), text)
                    XCTAssertTrue(help.steps[2].contains("Restart this iPhone"), text)
                }
                XCTAssertTrue(help.warning.contains("Don’t factory-reset \(other ? "either" : "the") Pendant. That may erase recordings"), text)
                XCTAssertTrue(help.warning.contains("Don’t delete Keeper."), text)
                XCTAssertTrue(text.contains("tap Sync now"), text)
                XCTAssertTrue(text.contains("Turn Bluetooth off, then on."), text)
                XCTAssertEqual(help.steps.last, KeeperPairingHelp.report)
                if other {
                    XCTAssertFalse(text.localizedCaseInsensitiveContains("your Pendant"), text)
                    XCTAssertTrue(help.explanation.hasPrefix("This is a Pendant you used earlier, not the one selected now."), text)
                    XCTAssertTrue(help.warning.contains("Don’t forget any Pendant in iPhone Settings if you can’t tell which one it is."), text)
                }
                for word in ["unpair", "USB", "CBError", "CBATT", "stopped", "less often", "6 hours", "refused the connection"] {
                    XCTAssertFalse(text.contains(word), "\(word): \(text)")
                }
            }
        }
        XCTAssertTrue(KeeperPairingHelp(.tooManyDevices, other: false).title.contains("Too many"))
    }

    /// Review finding (PR #105): the help said Keeper would keep trying when nothing would.
    func testTheHelpPromisesNothingAboutTryingAgain() async {
        for problem in KeeperPairingProblem.allCases {
            for other in [true, false] {
                let help = KeeperPairingHelp(problem, other: other)
                XCTAssertTrue(help.explanation.hasSuffix(". If this continues, try these steps."), help.explanation)
                let text = ([help.title, help.explanation, help.warning, KeeperPairingHelp.notice(other: other)] + help.steps)
                    .joined(separator: "\n")
                for promise in ["Keeper will", "keep trying", "try again", "retry", "automatically"] {
                    XCTAssertFalse(text.localizedCaseInsensitiveContains(promise), "\(promise): \(text)")
                }
            }
        }
        XCTAssertEqual(KeeperPairingHelp.notice(other: false), "Bluetooth pairing problem. Open Pendant › Sync for steps.")
        XCTAssertEqual(KeeperPairingHelp.notice(other: true),
                       "Bluetooth pairing problem with a different Pendant. Open Pendant › Sync for steps.")
    }

    func testEveryPathShowsTheHelpTheTodayLineAndTheReportLine() async throws {
        for path in Path.allCases {
            for (_, code, problem) in Self.codes {
                let label = "\(problem) on \(path)"
                let h = try qualified()
                defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
                XCTAssertTrue(KeeperDiagnosticReport.build(engine: h.engine).contains("Bluetooth pairing problem: none"))
                failAutomatic(h, problem, on: path)
                XCTAssertEqual(h.engine.pairingHelp, KeeperPairingHelp(problem, other: false), label)
                XCTAssertEqual(h.engine.syncInterruptionNotice, KeeperPairingHelp.notice(other: false), label)
                let lines = KeeperDiagnosticReport.build(engine: h.engine).split(separator: "\n").filter { $0.contains("pairing problem") }
                XCTAssertEqual(lines.count, 1, label)
                XCTAssertTrue(lines[0].contains("Error \(code) ") && lines[0].contains("firstSeen=") && lines[0].contains("lastSeen="), label)
            }
        }
    }

    func testTheHelpHidesWhileKeeperTriesAndTheLatestErrorDecides() async throws {
        let h = try qualified()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        failAutomatic(h, .removedByPendant)
        XCTAssertEqual(h.engine.pairingHelp, KeeperPairingHelp(.removedByPendant, other: false))
        XCTAssertEqual(h.engine.syncNow(), .running)
        XCTAssertNil(h.engine.pairingHelp, "hidden while trying")
        refuseWhileFinding(h, .notEncrypted)
        XCTAssertEqual(h.engine.pairingHelp, KeeperPairingHelp(.notEncrypted, other: false))
    }

    /// Review finding (PR #105): with the archive stopped, the pairing help replaced the message that mattered.
    /// Each archive is broken before a relaunch whose STOP then meets a pairing error.
    func testArchiveProblemsComeBeforeThePairingHelp() async throws {
        struct Case { let name: String; let fault: String?; let blocker: String?; let recovers: Bool }
        for c in [Case(name: "full", fault: "diskFull", blocker: nil, recovers: true),
                  Case(name: "I/O fault", fault: "io", blocker: nil, recovers: true),
                  Case(name: "can't open", fault: nil, blocker: "unverified", recovers: true),
                  Case(name: "integrity", fault: "integrity", blocker: nil, recovers: false),
                  Case(name: "earlier writer", fault: "legacyWriter", blocker: nil, recovers: false),
                  Case(name: "conflicting replay", fault: "conflictingReplay", blocker: nil, recovers: false)] {
            func run(_ problem: KeeperPairingProblem?) throws -> [String] {
                let services = AutomationSpy()
                let seed = try qualified(services)
                defer { try? FileManager.default.removeItem(at: seed.root) }
                failAutomatic(seed, nil, on: .transferDrop)
                XCTAssertTrue(seed.engine.recoveryNeeded)
                seed.close()
                if let fault = c.fault { try Data(fault.utf8).write(to: seed.archiveRoot.appending(path: ".fault")) }
                let blocker = c.blocker.map { seed.archiveRoot.appending(path: $0) }
                if let blocker {
                    try? FileManager.default.removeItem(at: blocker)
                    try Data([0]).write(to: blocker)
                }
                let h = try Harness(root: seed.root, services: services, cold: true)
                defer { h.close() }
                h.engine.launch()
                refuseWhileFinding(h, problem)
                XCTAssertFalse(h.engine.archiveReady, c.name)
                XCTAssertEqual(h.engine.archiveStoppedForProtection, !c.recovers, c.name)
                XCTAssertNil(h.engine.pairingHelp, c.name)
                let shown = [h.engine.syncInterruptionNotice ?? "-", h.engine.syncStatusMessage, h.engine.archiveSetupMessage ?? "-",
                             h.engine.archiveRetryLabel ?? "-"]
                if let problem {
                    XCTAssertEqual(h.engine.pairingTrouble?.problem, problem, "\(c.name): kept")
                    XCTAssertTrue(KeeperDiagnosticReport.build(engine: h.engine).contains("Bluetooth pairing problem: \(problem.code)"), c.name)
                }
                if c.recovers {
                    if let blocker { try FileManager.default.removeItem(at: blocker) }
                    h.engine.retryArchivePreparation()
                    refuseWhileFinding(h, problem)
                    XCTAssertTrue(h.engine.archiveReady, c.name)
                    XCTAssertEqual(h.engine.pairingHelp, problem.map { KeeperPairingHelp($0, other: false) }, "\(c.name): shows after recovery")
                    if problem != nil { XCTAssertEqual(h.engine.syncInterruptionNotice, KeeperPairingHelp.notice(other: false), c.name) }
                }
                return shown
            }
            XCTAssertEqual(try run(.removedByPendant), try run(nil), "\(c.name): the messages without a pairing problem")
        }
    }

    func testAJournalProblemComesBeforeThePairingHelp() async throws {
        let h = try qualified()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        failAutomatic(h, .removedByPendant)
        // Something that can't be read, unlike a damaged journal, which Keeper replaces.
        let journal = try Data(contentsOf: h.engine.journalURL)
        try FileManager.default.removeItem(at: h.engine.journalURL)
        try FileManager.default.createDirectory(at: h.engine.journalURL, withIntermediateDirectories: false)
        h.engine.reloadJournal()
        XCTAssertNotNil(h.engine.journalProblem)
        XCTAssertNil(h.engine.pairingHelp)
        XCTAssertEqual(h.engine.syncInterruptionNotice, "Sync paused. Open Pendant › Sync for details.")
        XCTAssertTrue(KeeperDiagnosticReport.build(engine: h.engine).contains("Bluetooth pairing problem: CBError 14"))
        try FileManager.default.removeItem(at: h.engine.journalURL)
        try journal.write(to: h.engine.journalURL)
        h.engine.reloadJournal()
        XCTAssertNil(h.engine.journalProblem)
        XCTAssertEqual(h.engine.pairingHelp, KeeperPairingHelp(.removedByPendant, other: false))
    }

    func testARelaunchForgetsTheProblemUntilItIsReportedAgain() async throws {
        let services = AutomationSpy()
        var h = try qualified(services)
        defer { try? FileManager.default.removeItem(at: h.root) }
        failAutomatic(h, .removedByPendant)
        let date = h.clock.date + 7200
        h.close()
        h = try Harness(root: h.root, services: services)
        h.clock.date = date
        XCTAssertNil(h.engine.pairingHelp)
        h.engine.launch()
        XCTAssertEqual(h.engine.phase, .finding, "Keeper still tries")
        refuseWhileFinding(h, .removedByPendant)
        XCTAssertNotNil(h.engine.pairingHelp)
        h.close()
    }

    // MARK: Another recorder

    func testAnotherPendantDoesNotShowThisOnesProblem() async throws {
        let h = try qualified()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let other = UUID()
        failAutomatic(h, .removedByPendant)
        h.engine.chooseDifferentPendant()
        h.radio.send(.found(other, "Other"))
        h.engine.choose(other)
        h.radio.ready()
        accept(h)
        deliver(h, Array(1...6))
        confirmStop(h)
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertNil(h.engine.pairingHelp)
        XCTAssertNil(h.engine.syncInterruptionNotice)
        // Coming back: the other one's answer said nothing about this one.
        h.engine.chooseDifferentPendant()
        h.radio.send(.found(device, "Synthetic"))
        h.engine.choose(device)
        h.radio.send(.unreachable("The Pendant didn’t answer the connection request."))
        XCTAssertEqual(h.engine.pairingHelp, KeeperPairingHelp(.removedByPendant, other: false))
    }

    /// An interrupted batch can belong to a recorder other than the selected Pendant. The next connection goes to it.
    func testAnInterruptedBatchOfAnotherPendantSaysSo() async throws {
        let h = try qualified()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        failAutomatic(h, .removedByPendant, on: .transferDrop)
        XCTAssertTrue(h.engine.recoveryNeeded)
        XCTAssertEqual(h.engine.pairingHelp, KeeperPairingHelp(.removedByPendant, other: false))
        try h.store.remember(.init(id: UUID(), name: "Selected"))
        h.engine.reloadJournal()
        let help = try XCTUnwrap(h.engine.pairingHelp)
        XCTAssertFalse(help.steps.contains { $0.contains("Forget This Device") })
        XCTAssertTrue(help.title.hasPrefix("A different Pendant"))
        XCTAssertEqual(h.engine.syncInterruptionNotice?.contains("with a different Pendant"), true)
        // Its STOP is confirmed, so the selected Pendant decides again.
        h.engine.stopInterruptedSync()
        XCTAssertEqual(h.radio.lookups.last, device)
        h.radio.send(.found(device, "Synthetic"))
        h.radio.ready()
        confirmStop(h)
        XCTAssertNil(h.engine.pairingHelp)
    }

    #if SWIFT_PACKAGE
    /// The same for a pending storage check, which also comes before any sync.
    func testAPendingStorageCheckOfAnotherPendantSaysSo() async throws {
        let f = try StorageSyncFixture(services: AutomationSpy())
        let h = f.h
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        try await f.initialSync()
        let request = try await f.reachPrewrite(oldest: 1, trial: true)
        h.radio.send(.statusWritten(request))
        f.reply(oldest: 1)
        try await f.until("pending request") { h.engine.storagePending }
        drop(h, .removedByPendant)
        try await f.until("storage job relinquished the connection") { h.engine.canSync || h.engine.phase == .finding }
        if h.engine.phase == .finding { h.engine.cancel() }
        XCTAssertTrue(h.engine.storagePending)
        XCTAssertEqual(h.engine.pairingHelp?.steps.contains { $0.contains("Forget This Device") }, true)
        try h.store.remember(.init(id: UUID(), name: "Selected"))
        h.engine.reloadJournal()
        XCTAssertEqual(h.engine.pairingHelp?.steps.contains { $0.contains("Forget This Device") }, false)
        XCTAssertEqual(h.engine.pairingHelp?.title.hasPrefix("A different Pendant"), true)
        h.engine.syncNow()
        XCTAssertEqual(h.radio.lookups.last, device, "the check goes to its own recorder")
    }
    #endif

    // MARK: What counts as an answer

    func testOnlyAnAcceptedReplyClearsTheProblem() async throws {
        let h = try qualified()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        failAutomatic(h, .removedByPendant)
        h.engine.syncNow()
        h.radio.send(.found(device, "Synthetic"))
        h.radio.ready()
        XCTAssertNotNil(h.engine.pairingTrouble, "subscribing alone proves nothing: the first write can still be refused")
        let request = h.radio.lastRequest
        for (label, bytes) in [("wrong request ID", status(oldest: 1, newest: 6, request: request &+ 40)),
                               ("no request ID", status(oldest: 1, newest: 6, request: nil)),
                               ("unrelated reply", message(6, scalar(1, UInt64(request)))),
                               ("page", notification([page(1)])), ("empty", Data()), ("garbage", Data([0xff, 0xff]))] {
            h.radio.send(.payload(bytes))
            XCTAssertNotNil(h.engine.pairingTrouble, label)
            XCTAssertEqual(h.engine.phase, .checkingStatus, label)
        }
        h.radio.send(.payload(status(oldest: 1, newest: 6, request: request)))
        XCTAssertNil(h.engine.pairingTrouble)
        XCTAssertEqual(h.engine.phase, .receiving)
    }

    func testOnlyAnAcceptedStopReplyClearsTheProblem() async throws {
        let h = try qualified()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        failAutomatic(h, .removedByPendant, on: .transferDrop)
        h.engine.stopInterruptedSync()
        h.radio.send(.found(device, "Synthetic"))
        h.radio.ready()
        h.radio.send(.wrote(.stopBatch))
        h.radio.send(.payload(offStatus(request: h.radio.lastRequest &+ 40)))
        h.radio.send(.payload(offStatus(request: h.radio.lastRequest, mode: 1)))
        XCTAssertNotNil(h.engine.pairingTrouble)
        h.radio.send(.payload(offStatus(request: h.radio.lastRequest)))
        XCTAssertNil(h.engine.pairingTrouble)
        XCTAssertFalse(h.engine.recoveryNeeded)
    }

    /// A manual storage check that has asked for its first status after an attempt met a pairing error.
    private func backlogCheckAfterAnError() async throws -> Harness {
        let h = try Harness(services: AutomationSpy())
        h.engine.setStorageForeground(true)
        let library = try XCTUnwrap(h.engine.library)
        for i in UInt32(1000)...1099 { _ = try library.ingest(page(i), device: device) }
        try h.store.remember(.init(id: device, name: "Synthetic"))
        h.engine.reloadJournal()
        h.engine.refreshSummary()
        h.radio.storageWriter = { _ in XCTFail("no storage write in this test") }
        h.engine.syncNow()
        refuseWhileFinding(h, .removedByPendant)
        XCTAssertNotNil(h.engine.pairingTrouble)
        h.engine.freeArchivedPendantStorage()
        h.radio.send(.found(device, "Synthetic"))
        h.radio.ready()
        await waitForStatusRequest(h, after: 0)
        return h
    }

    /// Core Bluetooth can deliver the reply before or after the callback for the request's own write.
    private func answer(_ h: Harness, _ payload: Data, request: UInt32, replyFirst: Bool) {
        if replyFirst { h.radio.send(.payload(payload)) }
        h.radio.send(.statusWritten(request))
        if !replyFirst { h.radio.send(.payload(payload)) }
    }

    private func settle() async { for _ in 0..<200 { await Task.yield() } }

    /// Review finding (PR #105): a reply that came before `.statusWritten` was accepted but left the help up.
    func testAnAcceptedStorageStatusClearsTheProblemInEitherOrder() async throws {
        for replyFirst in [false, true] {
            let h = try await backlogCheckAfterAnError()
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            let request = h.radio.lastRequest
            h.radio.send(.payload(status(oldest: 5000, newest: 5001, request: request &+ 40)))
            await settle()
            XCTAssertNotNil(h.engine.pairingTrouble, "another request's reply")
            answer(h, status(oldest: 5000, newest: 5001, request: request), request: request, replyFirst: replyFirst)
            await settle()
            XCTAssertNil(h.engine.pairingTrouble, "reply first \(replyFirst)")
            XCTAssertTrue(h.engine.storageFreeingNotice?.contains("only has 2 stored pages") == true, h.engine.storageFreeingNotice ?? "-")
        }
    }

    func testARejectedOrOutlivedStorageStatusDoesNotClearTheProblem() async throws {
        for replyFirst in [false, true] {
            for (label, mode, free) in [("downloads on", UInt64(1), UInt64?.none), ("contradictory", 0, 10)] {
                let h = try await backlogCheckAfterAnError()
                defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
                let request = h.radio.lastRequest
                answer(h, status(oldest: 5000, newest: 5001, request: request, mode: mode, free: free), request: request, replyFirst: replyFirst)
                await settle()
                XCTAssertNotNil(h.engine.pairingTrouble, "\(label), reply first \(replyFirst)")
            }
            // Accepted, but the connection meets a new error before the storage check resumes.
            let h = try await backlogCheckAfterAnError()
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            let request = h.radio.lastRequest
            answer(h, status(oldest: 5000, newest: 5001, request: request), request: request, replyFirst: replyFirst)
            drop(h, .notEncrypted)
            await settle()
            XCTAssertEqual(h.engine.pairingTrouble?.problem, .notEncrypted, "reply first \(replyFirst)")
        }
    }

    #if SWIFT_PACKAGE
    /// The check of a pending storage-free request, whichever way it settles.
    func testAnAcceptedStatusForAPendingRequestClearsTheProblemInEitherOrder() async throws {
        for replyFirst in [false, true] {
            // Trial: pages freed (it goes on to a follow-up batch) or not freed. Automatic: freed as asked.
            for (label, trial, settledOldest) in [("trial freed", true, UInt32(33)), ("trial not freed", true, 1), ("automatic freed", false, 37)] {
                let f = try StorageSyncFixture(services: AutomationSpy())
                let h = f.h
                defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
                if trial { try await f.initialSync() } else {
                    try await f.passFirstTrial()
                    h.engine.setAutomaticStorageFreeing(true)
                    h.engine.setAutomaticEnabled(true)
                    if h.engine.phase != .idle { h.engine.cancel() }
                    try await f.until("idle") { h.engine.phase == .idle }
                    h.clock.date += 601
                }
                let oldest: UInt32 = trial ? 1 : 33
                let pre = try await f.reachPrewrite(oldest: oldest, trial: trial)
                h.radio.send(.statusWritten(pre))
                f.reply(oldest: oldest)
                try await f.until("pending request") { h.engine.storagePending }
                drop(h, .removedByPendant)
                try await f.until("storage job relinquished the connection") { h.engine.canSync || h.engine.phase == .finding }
                if h.engine.phase == .finding { h.engine.cancel() }
                XCTAssertTrue(h.engine.storagePending, label)
                XCTAssertNotNil(h.engine.pairingTrouble, label)
                h.engine.syncNow()
                let count = h.radio.commands.count
                f.connect()
                let request = try await f.waitForGET(after: count)
                XCTAssertNotNil(h.engine.pairingTrouble, "\(label): a new connection alone proves nothing")
                let reply = status(oldest: settledOldest, newest: f.high, request: request,
                                   free: 1024 - UInt64(f.high - settledOldest + 1), total: 1024)
                answer(h, reply, request: request, replyFirst: replyFirst)
                try await f.until("\(label), reply first \(replyFirst)") { h.engine.pairingTrouble == nil }
                try await f.until("settled") { h.engine.phase == .idle || h.engine.phase == .receiving }
                XCTAssertEqual(h.engine.phase == .receiving, label == "trial freed", label)
            }
        }
    }

    func testARejectedStatusForAPendingRequestDoesNotClearTheProblem() async throws {
        for replyFirst in [false, true] {
            let f = try StorageSyncFixture(services: AutomationSpy())
            let h = f.h
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            try await f.initialSync()
            let pre = try await f.reachPrewrite(oldest: 1, trial: true)
            h.radio.send(.statusWritten(pre))
            f.reply(oldest: 1)
            try await f.until("pending request") { h.engine.storagePending }
            drop(h, .removedByPendant)
            try await f.until("storage job relinquished the connection") { h.engine.canSync || h.engine.phase == .finding }
            if h.engine.phase == .finding { h.engine.cancel() }
            h.engine.syncNow()
            let count = h.radio.commands.count
            f.connect()
            let request = try await f.waitForGET(after: count)
            answer(h, status(oldest: 33, newest: f.high, request: request, mode: 1, free: 956, total: 1024), request: request, replyFirst: replyFirst)
            try await f.until("rejected") { h.engine.phase == .idle }
            await settle()
            XCTAssertNotNil(h.engine.pairingTrouble, "reply first \(replyFirst)")
        }
    }
    #endif

    /// Review finding (PR #105): the help cleared before the status was checked for a contradiction.
    func testAContradictoryStatusDoesNotClearTheProblem() async throws {
        for manual in [false, true] {
            let h = try qualified()
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            failAutomatic(h, .removedByPendant)
            if manual { h.engine.syncNow() } else {
                h.clock.date += 7200
                h.engine.wakeAutomatic(.foreground)
            }
            h.radio.send(.found(device, "Synthetic"))
            h.radio.ready()
            h.radio.send(.payload(status(oldest: 100, newest: 98, request: h.radio.lastRequest, free: 98, total: 100)))
            XCTAssertEqual(h.engine.phase, .idle)
            XCTAssertTrue(h.engine.message.contains("don't agree"), h.engine.message)
            XCTAssertEqual(h.engine.pairingHelp, KeeperPairingHelp(.removedByPendant, other: false), "manual \(manual)")
        }
    }

    /// Each way a sync can finish on its first accepted status, without a download.
    func testEveryEarlyFinishWithAnAcceptedStatusClearsTheProblem() async throws {
        // No stored pages.
        var h = try qualified()
        failAutomatic(h, .removedByPendant)
        h.engine.syncNow()
        h.radio.send(.found(device, "Synthetic"))
        h.radio.ready()
        h.radio.send(.payload(status(oldest: 100, newest: 98, request: h.radio.lastRequest, free: 100, total: 100)))
        XCTAssertTrue(h.engine.message.contains("no stored pages"), h.engine.message)
        XCTAssertNil(h.engine.pairingTrouble, "no stored pages")
        h.close()
        try? FileManager.default.removeItem(at: h.root)

        // Verified in the last ten minutes, then covered by a download in the last hour.
        for (label, delay, expected) in [("recently verified", TimeInterval(60), "range is unchanged"), ("up to date", 1200, "Up to date.")] {
            h = try Harness(services: AutomationSpy())
            h.engine.launch()
            let window = { status(oldest: 1, newest: 6, request: h.radio.lastRequest) }
            startSync(h, oldest: 1, newest: 6)
            deliver(h, Array(1...6))
            h.radio.send(.wrote(.stopBatch))
            h.radio.send(.payload(window()))
            XCTAssertEqual(h.engine.lastOutcome?.result, .complete, label)
            h.clock.date += delay
            h.radio.onConnection?(device, .pairingFailed(.removedByPendant))
            XCTAssertNotNil(h.engine.pairingTrouble, label)
            h.radio.onConnection?(device, .returned)
            h.radio.send(.found(device, "Synthetic"))
            h.radio.ready()
            h.radio.send(.payload(window()))
            XCTAssertTrue(h.engine.message.contains(expected), "\(label): \(h.engine.message)")
            XCTAssertNil(h.engine.pairingTrouble, label)
            h.close()
            try? FileManager.default.removeItem(at: h.root)
        }

        #if SWIFT_PACKAGE
        // Verified recently, with archived pages to free on the same connection.
        let f = try StorageSyncFixture()
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        try await f.initialSync()
        f.h.engine.setAutoFreeAfterSync(true)
        f.h.clock.date -= 86_401 - 60
        f.h.radio.onConnection?(device, .pairingFailed(.removedByPendant))
        f.h.radio.onConnection?(device, .returned)
        f.connect()
        XCTAssertNotNil(f.h.engine.pairingTrouble)
        f.reply(oldest: 1)
        XCTAssertTrue(f.h.engine.isFreeingBacklog)
        XCTAssertNil(f.h.engine.pairingTrouble, "backlog freeing")
        f.h.engine.cancel()
        try await f.until("backlog exit") { f.h.engine.phase == .idle }
        #endif
    }

    /// A download that is running although an earlier write on this connection met a pairing error.
    private func receivingAfterAnError() throws -> Harness {
        let h = try Harness(services: AutomationSpy())
        h.engine.launch()
        h.radio.clockResponse = .held
        h.engine.syncNow()
        h.radio.send(.found(device, "Synthetic"))
        h.engine.choose(device)
        h.radio.ready()
        accept(h)
        report(.removedByPendant, h)
        h.radio.send(.clockWriteFailed)
        XCTAssertEqual(h.engine.phase, .receiving)
        XCTAssertNotNil(h.engine.pairingTrouble)
        h.clock.date += 1
        return h
    }

    /// Review finding (PR #105): pages cleared the help even if damaged, or if the phone's clock had moved. They only
    /// arrive after an accepted status on the same connection, so they no longer count at all.
    func testPagesNeverClearTheProblem() async throws {
        var truncated = notification([page(3)])
        truncated.append(contentsOf: [0x12, 0x7f])
        for (label, bytes) in [("new", notification([page(3)])), ("outside the window", notification([page(50)])),
                               ("then an unverified page", notification([page(3), Data([0xff, 0xff])])),
                               ("then a cut-off page", truncated)] {
            let h = try receivingAfterAnError()
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            for turn in ["first", "again"] {
                h.radio.send(.payload(bytes))
                XCTAssertNotNil(h.engine.pairingTrouble, "\(label), \(turn)")
                h.clock.date += 1
            }
        }
        // The confirmed STOP after them does.
        let h = try receivingAfterAnError()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        deliver(h, Array(1...6))
        XCTAssertEqual(h.engine.phase, .stopping)
        XCTAssertNotNil(h.engine.pairingTrouble)
        confirmStop(h)
        XCTAssertEqual(h.engine.lastOutcome?.result, .complete)
        XCTAssertNil(h.engine.pairingTrouble)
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


// MARK: - Real-page structures (December 2, 2026 hardware sync)

/// Synthetic pages with the structure of the pages a real Pendant delivered on December 2, 2026: batch
/// envelope fields 1-5, page timestamp and uptime, single-packet audio chunks (the first offset omitted, one
/// offset of -1), IMU, log, battery and storage status chunks, and optionally a packet-less recording-boundary
/// record (`did_start_recording` 8 or `did_stop_recording` 9). Packet bytes are filler, not audio.
private func realPage(_ index: UInt32, session: UInt32, boundary: UInt64? = nil, packets: Int = 30) -> Data {
    var chunks = Data()
    func chunk(_ offset: UInt64?, _ body: Data) { chunks += message(3, (offset.map { scalar(1, $0) } ?? Data()) + body) }
    for i in 0..<packets {
        let packet = Data([0xb8]) + Data(repeating: UInt8(truncatingIfNeeded: index &+ UInt32(i)), count: 38 + i % 7)
        chunk(i == 0 ? nil : (i == 1 ? UInt64.max : UInt64(i * 20)), message(2, message(4, packet)))
        if boundary == 8, i == 3 { chunk(UInt64(i * 20 + 1), message(2, scalar(8, 1))) }
    }
    chunk(262, message(8, message(1, Data(repeating: 1, count: 15))))
    chunk(295, message(10, message(1, Data(repeating: 0x41, count: 103))))
    chunk(349, message(6, scalar(2, 4_225) + scalar(3, UInt64(bitPattern: -8)) + scalar(4, 26) + scalar(5, 100)))
    chunk(15, message(12, scalar(1, 1)))
    if let boundary, boundary != 8 { chunk(UInt64(packets * 20), message(2, scalar(boundary, 1))) }
    let flash = scalar(1, 1_796_000_000_000 + UInt64(index % 1_000) * 1_400) + scalar(2, 341_914_562) + chunks
    return scalar(1, 2) + scalar(2, UInt64(session)) + scalar(3, 17) + scalar(4, UInt64(index)) + scalar(5, UInt64(index))
        + message(6, flash)
}

/// Removes what this build writes on its first index, so the next open sees an archive left by an earlier build.
private func forgetLegacyMigration(_ archiveRoot: URL) {
    try? FileManager.default.removeItem(at: archiveRoot.appending(path: KeeperArchive.legacyEvidenceManifest))
    try? FileManager.default.removeItem(at: archiveRoot.appending(path: KeeperArchive.legacyMigrationMarker))
}

/// An iCloud Drive stand-in that keeps each offloaded page under its hash.
private final class CloudPages: ArchiveCloudStore, @unchecked Sendable {
    var available = true
    var downloaded = true
    /// Thrown by reads, standing in for a document that can't be read or fails the store's own checks.
    var failure: Error?
    var pages: [String: Data] = [:]
    private var manifests: [String: Data] = [:]
    func stage(_ bytes: Data, manifest: Data, for entry: LedgerEntry) {
        pages[entry.sha256] = bytes
        manifests[entry.sha256] = manifest
    }
    func withSnapshot(for entry: LedgerEntry, _ body: (Data, Data, () throws -> Bool) throws -> Void) throws {
        try body(pages[entry.sha256] ?? Data(), manifests[entry.sha256] ?? Data(), { true })
    }
    func contentsOrRequestDownload(for entry: LedgerEntry) throws -> Data? {
        if let failure { throw failure }
        return downloaded ? pages[entry.sha256] : nil
    }
    func evictCachedPage(for entry: LedgerEntry) {}
}

/// The observed layout: seven recordings, each ending on a stop-boundary page, three opening on a start boundary.
private let realWindow: [(index: UInt32, session: UInt32, boundary: UInt64?)] = [
    (2_799_839, 270_019, nil), (2_799_840, 270_019, 9), (2_799_841, 270_020, nil), (2_799_842, 270_021, 8),
    (2_799_843, 270_021, nil), (2_799_844, 270_021, nil), (2_799_845, 270_021, 9), (2_799_846, 270_022, nil),
    (2_799_847, 270_023, 8), (2_799_848, 270_023, nil), (2_799_849, 270_023, nil), (2_799_850, 270_023, 9),
    (2_799_851, 270_024, nil), (2_799_852, 270_025, 8), (2_799_853, 270_025, nil), (2_799_854, 270_025, nil),
    (2_799_855, 270_025, 9),
]

@MainActor
private func deliverReal(_ h: Harness, _ pages: [Data]) {
    for start in stride(from: 0, to: pages.count, by: 2) {
        h.radio.send(.payload(notification(Array(pages[start..<min(start + 2, pages.count)]))))
    }
}

@MainActor
final class RealPageSyncTests: XCTestCase, @unchecked Sendable {
    private var realPages: [Data] { realWindow.map { realPage($0.index, session: $0.session, boundary: $0.boundary) } }

    func testBoundaryPagesArchiveAsPlayablePrimaries() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let library = try XCTUnwrap(h.engine.library)
        for entry in realWindow where entry.boundary != nil {
            let result = try library.ingest(realPage(entry.index, session: entry.session, boundary: entry.boundary), device: device)
            XCTAssertEqual(result, .stored(entry.index, audioSeconds: 30.0 / 50))
        }
        h.engine.refreshSummary()
        XCTAssertEqual(h.engine.summary.unverifiedFiles, 0)
        for entry in library.archive.entries {
            // Boundary pages keep the status-chunk classification: archived and playable, never ACK-eligible.
            XCTAssertEqual(entry.classification, .unverified)
            XCTAssertFalse(entry.ackable)
        }
    }

    func testSeventeenOccupiedSlotsWithOpenNewestCompleteTheSync() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        startSync(h, oldest: 2_799_839, newest: 2_799_856, free: 95_215, total: 95_232, session: 270_026)
        XCTAssertEqual(h.engine.progress?.window.count, 17)
        XCTAssertTrue(h.engine.message.contains("17"))
        deliverReal(h, realPages)
        // The last stored page ends the batch at once. No stall, no wait for the open page.
        XCTAssertEqual(h.radio.commands, [.status, .startBatch, .stopBatch])
        confirmStop(h)
        let outcome = try XCTUnwrap(h.engine.lastOutcome)
        XCTAssertEqual(outcome.result, .complete)
        XCTAssertEqual(outcome.received, 17)
        XCTAssertEqual(outcome.newPages, 17)
        XCTAssertEqual(outcome.missing, 0)
        XCTAssertEqual(outcome.missingRanges, [])
        XCTAssertEqual(outcome.unverified, 0)
        XCTAssertTrue(outcome.isClean)
        XCTAssertEqual(h.engine.summary.pages, 17)
        XCTAssertEqual(h.engine.summary.unverifiedFiles, 0)
        XCTAssertTrue(h.engine.outstanding.isEmpty)
        // A completed manual sync is what qualifies automatic sync.
        XCTAssertTrue(services.state.qualified)
    }

    func testSeventeenOccupiedSlotsWithInclusiveNewestCompleteTheSync() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 2_799_839, newest: 2_799_855, free: 95_215, total: 95_232, session: 270_026)
        XCTAssertEqual(h.engine.progress?.window.count, 17)
        deliverReal(h, realPages)
        confirmStop(h)
        XCTAssertEqual(h.engine.lastOutcome?.result, .complete)
        XCTAssertEqual(h.engine.lastOutcome?.isClean, true)
    }

    func testEighteenOccupiedSlotsStillRequireTheNewestPage() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 2_799_839, newest: 2_799_856, free: 95_214, total: 95_232, session: 270_026)
        XCTAssertEqual(h.engine.progress?.window.count, 18)
        deliverReal(h, realPages)
        XCTAssertEqual(h.engine.phase, .receiving)
        h.scheduler.fire()
        confirmStop(h)
        XCTAssertEqual(h.engine.lastOutcome?.result, .incomplete)
        XCTAssertEqual(h.engine.lastOutcome?.missingRanges, [.init(first: 2_799_856, last: 2_799_856)])
        XCTAssertTrue(h.engine.lastOutcome?.note.contains("stopped sending") == true)
    }

    func testOpenPageSealedDuringTheBatchIsArchivedWithoutBlockingCompletion() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 2_799_839, newest: 2_799_856, free: 95_215, total: 95_232, session: 270_026)
        deliverReal(h, [realPage(2_799_856, session: 270_026)] + realPages)
        confirmStop(h)
        let outcome = try XCTUnwrap(h.engine.lastOutcome)
        XCTAssertEqual(outcome.result, .complete)
        XCTAssertEqual(outcome.received, 17)
        XCTAssertEqual(outcome.outsideWindow, 0)
        XCTAssertTrue(outcome.isClean)
        XCTAssertEqual(h.engine.summary.pages, 18)
    }

    func testEmptyStorageWithOpenPageStartsNoBatch() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.syncNow()
        if h.engine.phase == .choosing { h.radio.send(.found(device, "Test Pendant")); h.engine.choose(device) }
        else { h.radio.send(.found(device, "Test Pendant")) }
        h.radio.ready()
        h.radio.send(.payload(status(oldest: 500, newest: 500, request: UInt32(h.radio.commands.count),
                                     free: 95_232, total: 95_232, session: 9)))
        XCTAssertEqual(h.radio.commands, [.status])
        XCTAssertNil(h.engine.journal.active)
        if h.engine.phase == .disconnecting { h.radio.send(.disconnected(nil)) }
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertTrue(h.engine.message.contains("no stored pages"))
    }

    func testUnverifiedButIdentifiablePagesKeepTheStallTimerAccurate() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 100, newest: 102)
        deliver(h, [100])
        let afterFirst = h.scheduler.live
        // A boundary record with an out-of-range flag value is genuinely malformed.
        var corrupt = realPage(101, session: 3, boundary: 9)
        corrupt[corrupt.count - 1] = 2
        h.radio.send(.payload(notification([corrupt])))
        XCTAssertFalse(h.scheduler.live === afterFirst)
        XCTAssertEqual(h.engine.progress?.received, 1)
        XCTAssertEqual(h.engine.progress?.delivered, 2)
        XCTAssertEqual(h.engine.phase, .receiving)
        h.scheduler.fire()
        confirmStop(h)
        let outcome = try XCTUnwrap(h.engine.lastOutcome)
        XCTAssertEqual(outcome.result, .incomplete)
        XCTAssertEqual(outcome.unverified, 1)
        XCTAssertEqual(outcome.missingRanges, [.init(first: 101, last: 102)])
        // The corrupt page is preserved byte for byte, never discarded.
        let evidence = try FileManager.default.contentsOfDirectory(at: h.archiveRoot.appending(path: "unverified"),
                                                                    includingPropertiesForKeys: nil)
        XCTAssertEqual(try evidence.map { try Data(contentsOf: $0) }, [corrupt])
        XCTAssertEqual(evidence.first?.lastPathComponent.hasPrefix("101-"), true)
    }

    func testLegacyJournalWithOpenNewestGapLoadsAndClearsAfterTheNextSync() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: "PendantKeeper-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let window = SyncWindow(oldest: 2_799_839, newest: 2_799_856, session: 270_026, freePages: 95_215, totalPages: 95_232)
        let old = UUID()
        var saved = SyncJournal()
        saved.pendant = RememberedPendant(id: device, name: "Test Pendant")
        var outcome = SyncOutcome(id: old, peripheral: device, window: window, started: .distantPast, finished: .distantPast,
                                  result: .incomplete, note: "The Pendant stopped sending pages.")
        let gaps = [PageGap(first: 2_799_840, last: 2_799_840), PageGap(first: 2_799_855, last: 2_799_856)]
        outcome.missingRanges = gaps
        outcome.missing = 3
        saved.history = [outcome]
        saved.outstanding = [.init(id: old, peripheral: device, window: window, gaps: gaps)]
        let support = root.appending(path: "Support")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try JSONEncoder.keeper.encode(saved).write(to: support.appending(path: "sync-journal.json"))
        XCTAssertTrue(saved.hasValidWindows)

        let h = try Harness(root: root)
        defer { h.close() }
        XCTAssertNil(h.engine.journalProblem)
        XCTAssertNil(h.engine.journal.active)
        // Reconciliation drops the open page from the saved gaps.
        XCTAssertEqual(h.engine.outstanding.first?.gaps, [.init(first: 2_799_840, last: 2_799_840),
                                                         .init(first: 2_799_855, last: 2_799_855)])
        startSync(h, oldest: 2_799_839, newest: 2_799_856, free: 95_215, total: 95_232, session: 270_026)
        deliverReal(h, realPages)
        confirmStop(h)
        XCTAssertEqual(h.engine.lastOutcome?.result, .complete)
        XCTAssertTrue(h.engine.outstanding.isEmpty)
    }

    func testWindowReadingsFollowTheOccupiedSlotCount() async {
        func window(_ oldest: UInt32, _ newest: UInt32, free: UInt64, total: UInt64 = 95_232) -> SyncWindow {
            SyncWindow(oldest: oldest, newest: newest, session: 1, freePages: free, totalPages: total)
        }
        let open = window(2_799_839, 2_799_856, free: 95_215)
        XCTAssertTrue(open.newestIsOpen)
        XCTAssertEqual(open.count, 17)
        XCTAssertEqual(open.stored, PageGap(first: 2_799_839, last: 2_799_855))
        XCTAssertTrue(open.contains(2_799_856))
        XCTAssertFalse(open.requires(2_799_856))
        XCTAssertEqual(open.clip([.init(first: 2_799_855, last: 2_799_856)]), [.init(first: 2_799_855, last: 2_799_855)])
        XCTAssertEqual(open.clip([.init(first: 2_799_856, last: 2_799_856)]), [])
        let inclusive = window(2_799_839, 2_799_855, free: 95_215)
        XCTAssertFalse(inclusive.newestIsOpen)
        XCTAssertEqual(inclusive.count, 17)
        // A count that matches neither reading expects every reported index.
        let unexplained = window(2_799_839, 2_799_856, free: 90_000)
        XCTAssertFalse(unexplained.newestIsOpen)
        XCTAssertEqual(unexplained.count, 18)
        XCTAssertFalse(unexplained.agreesWithOccupiedSlots)
        XCTAssertTrue(open.agreesWithOccupiedSlots)
        XCTAssertTrue(inclusive.agreesWithOccupiedSlots)
        XCTAssertTrue(window(500, 500, free: 95_232).agreesWithOccupiedSlots)
        XCTAssertFalse(window(500, 502, free: 95_232).agreesWithOccupiedSlots)
        XCTAssertFalse(window(100, 98, free: 95_230).agreesWithOccupiedSlots)
        let inconsistent = window(10, 12, free: 100, total: 50)
        XCTAssertFalse(inconsistent.newestIsOpen)
        XCTAssertEqual(inconsistent.count, 3)
        let empty = window(0, 0, free: 95_232)
        XCTAssertEqual(empty.count, 0)
        XCTAssertNil(empty.stored)
        XCTAssertEqual(empty.clip([.init(first: 0, last: 0)]), [])
        XCTAssertEqual(window(0, 0, free: 95_231).count, 1)
    }
}

/// Regressions from the review of 0a697b7. Every page and status is synthetic.
@MainActor
final class RealPageReviewTests: XCTestCase, @unchecked Sendable {
    private var realPages: [Data] { realWindow.map { realPage($0.index, session: $0.session, boundary: $0.boundary) } }

    /// A valid start marker followed by a corrupt stop record that carries a packet.
    private func corruptBoundaryPage(_ index: UInt32, record: Data) -> Data {
        let packet = Data([0xb8]) + Data(repeating: 0, count: 38)
        let start = message(3, message(2, scalar(8, 1)))
        let audio = message(3, scalar(1, 20) + message(2, message(4, packet)))
        let stop = message(3, scalar(1, 40) + message(2, record))
        return scalar(2, 3) + scalar(5, UInt64(index)) + message(6, scalar(1, 1_796_000_000_000) + start + audio + stop)
    }

    // Finding 1: corrupt boundary records cannot qualify a sync.
    func testCorruptBoundaryRecordIsPreservedAndCannotQualifyAutomaticSync() async throws {
        let packet = Data([0xb8]) + Data(repeating: 0, count: 38)
        let records = [message(9, packet), scalar(9, 2) + message(4, packet), scalar(9, 1) + scalar(9, 1) + message(4, packet)]
        for record in records {
            let services = AutomationSpy()
            let h = try Harness(services: services)
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            h.engine.launch()
            let bytes = corruptBoundaryPage(10, record: record)
            XCTAssertEqual(FlashPage(storageBuffer: bytes).classification, .malformed)
            startSync(h, oldest: 10, newest: 10)
            h.radio.send(.payload(notification([bytes])))
            if h.engine.phase == .receiving { h.scheduler.fire() }
            confirmStop(h)
            let outcome = try XCTUnwrap(h.engine.lastOutcome)
            XCTAssertEqual(outcome.result, .incomplete)
            XCTAssertEqual(outcome.unverified, 1)
            XCTAssertEqual(outcome.missingRanges, [.init(first: 10, last: 10)])
            XCTAssertFalse(services.state.qualified)
            XCTAssertEqual(h.engine.summary.pages, 0)
            let evidence = try FileManager.default.contentsOfDirectory(at: h.archiveRoot.appending(path: "unverified"),
                                                                        includingPropertiesForKeys: nil)
            XCTAssertEqual(try evidence.map { try Data(contentsOf: $0) }, [bytes])
        }
    }

    // Finding 2: the same bounds with one more occupied slot are a change.
    func testAutomaticSyncCopiesANewlySealedPageWithinUnchangedBounds() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        startSync(h, oldest: 100, newest: 101, free: 99, total: 100)
        deliver(h, [100])
        confirmStop(h)
        XCTAssertEqual(h.engine.lastOutcome?.result, .complete)
        XCTAssertTrue(services.state.qualified)
        let policy = try XCTUnwrap(h.engine.automation)
        let open = try TrialStorageSnapshot(payload: status(oldest: 100, newest: 101, request: 1, free: 99, total: 100))
        let sealed = try TrialStorageSnapshot(payload: status(oldest: 100, newest: 101, request: 1, free: 98, total: 100))
        XCTAssertTrue(policy.recentlyVerified(open, recorder: device, now: h.clock.date))
        XCTAssertFalse(policy.recentlyVerified(sealed, recorder: device, now: h.clock.date))

        h.engine.wakeAutomatic(.foreground)
        h.radio.send(.found(device, "Synthetic"))
        h.radio.ready()
        h.radio.send(.payload(status(oldest: 100, newest: 101, request: UInt32(h.radio.commands.count), free: 98, total: 100)))
        XCTAssertEqual(h.engine.phase, .receiving)
        XCTAssertEqual(h.radio.commands.last, .startBatch)
        deliver(h, [100, 101])
        confirmStop(h)
        XCTAssertEqual(h.engine.lastOutcome?.result, .complete)
        XCTAssertEqual(h.engine.summary.pages, 2)
    }

    func testLegacySavedSnapshotDecodesAndOnlyAnIdenticalCountSkips() async throws {
        // The automation state as builds since a716628 saved it: the snapshot always carried free and total pages.
        let legacy = Data("""
        {"enabled":true,"qualified":true,"requestedPermission":true,"dailyEnabled":false,"lastCheck":818000000,
         "lastVerified":818000000,"verifiedRecorder":"\(device.uuidString)",
         "verifiedSnapshot":{"oldest":100,"newest":101,"session":3,"freePages":99,"totalPages":100},
         "storageFraction":0.01,"failures":0,"alerts":[],"audioSeconds":0}
        """.utf8)
        let services = AutomationSpy()
        services.state = try JSONDecoder().decode(AutoSyncScheduler.State.self, from: legacy)
        let policy = AutoSyncScheduler(services: services)
        let now = Date(timeIntervalSinceReferenceDate: 818_000_060)
        func snapshot(free: UInt64, total: UInt64 = 100) throws -> TrialStorageSnapshot {
            try TrialStorageSnapshot(payload: status(oldest: 100, newest: 101, request: 1, free: free, total: total))
        }
        XCTAssertTrue(policy.recentlyVerified(try snapshot(free: 99), recorder: device, now: now))
        XCTAssertFalse(policy.recentlyVerified(try snapshot(free: 98), recorder: device, now: now))
        XCTAssertFalse(policy.recentlyVerified(try snapshot(free: 100), recorder: device, now: now))
        XCTAssertFalse(policy.recentlyVerified(try snapshot(free: 100, total: 101), recorder: device, now: now))
    }

    // Finding 3: contradictory storage status is neither complete nor empty.
    func testOccupiedCountMatchingNeitherReadingEndsIncomplete() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        startSync(h, oldest: 100, newest: 101, free: 97, total: 100)
        deliver(h, [100, 101])
        confirmStop(h)
        let outcome = try XCTUnwrap(h.engine.lastOutcome)
        XCTAssertEqual(outcome.result, .incomplete)
        XCTAssertEqual(outcome.missing, 0)
        XCTAssertTrue(outcome.note.contains("don't agree"), outcome.note)
        XCTAssertTrue(h.engine.message.contains("3 occupied slots"), h.engine.message)
        XCTAssertFalse(outcome.isClean)
        XCTAssertFalse(services.state.qualified)
        XCTAssertTrue(h.engine.outstanding.isEmpty)
        // The pages it sent are archived.
        XCTAssertEqual(h.engine.summary.pages, 2)
    }

    func testReversedBoundsWithOccupiedSlotsAreAnAnomalyNotEmpty() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        h.engine.syncNow()
        h.radio.send(.found(device, "Test Pendant"))
        h.engine.choose(device)
        h.radio.ready()
        h.radio.send(.payload(status(oldest: 100, newest: 98, request: UInt32(h.radio.commands.count), free: 98, total: 100)))
        if h.engine.phase == .disconnecting { h.radio.send(.disconnected(nil)) }
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(h.radio.commands, [.status])
        XCTAssertNil(h.engine.journal.active)
        XCTAssertTrue(h.engine.message.contains("don't agree"), h.engine.message)
        XCTAssertFalse(h.engine.message.contains("no stored pages"))
        XCTAssertFalse(services.state.qualified)
        XCTAssertNil(services.state.lastVerified)

        // A genuinely empty recorder still completes and qualifies.
        h.engine.syncNow()
        if h.engine.phase == .choosing { h.radio.send(.found(device, "Test Pendant")); h.engine.choose(device) }
        else { h.radio.send(.found(device, "Test Pendant")) }
        h.radio.ready()
        h.radio.send(.payload(status(oldest: 100, newest: 98, request: UInt32(h.radio.commands.count), free: 100, total: 100)))
        if h.engine.phase == .disconnecting { h.radio.send(.disconnected(nil)) }
        XCTAssertTrue(h.engine.message.contains("no stored pages"), h.engine.message)
        XCTAssertTrue(services.state.qualified)
    }

    func testAutomaticContradictionBacksOffWithoutAnAlertOrNewVerification() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        startSync(h, oldest: 1, newest: 1)
        deliver(h, [1])
        confirmStop(h)
        let prior = try XCTUnwrap(services.state.lastVerified)
        h.clock.date += 1_200
        h.engine.wakeAutomatic(.foreground)
        h.radio.send(.found(device, "Synthetic"))
        h.radio.ready()
        let priorClocks = h.radio.clocks.count
        h.radio.send(.payload(status(oldest: 5, newest: 3, request: UInt32(h.radio.commands.count), free: 99_000)))
        XCTAssertEqual(h.radio.clocks.count, priorClocks)
        if h.engine.phase == .disconnecting { h.radio.send(.disconnected(nil)) }
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(services.state.lastVerified, prior)
        XCTAssertNil(services.state.lastAutomatic)
        XCTAssertEqual(services.state.failures, 1)
        XCTAssertEqual(services.state.retryAt, h.clock.date + 300)
        XCTAssertTrue(services.notifications.isEmpty)
    }

    // Finding 4: an ambiguous index neither stops the batch nor counts as delivery.
    func testAmbiguousIndexCannotStopTheBatchEarly() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 100, newest: 101)
        deliver(h, [100])
        let afterFirst = h.scheduler.live
        h.radio.send(.payload(notification([scalar(5, 101) + scalar(5, 104)])))
        XCTAssertEqual(h.engine.phase, .receiving)
        XCTAssertEqual(h.engine.progress?.delivered, 1)
        XCTAssertTrue(h.scheduler.live === afterFirst)
        deliver(h, [101])
        confirmStop(h)
        let outcome = try XCTUnwrap(h.engine.lastOutcome)
        XCTAssertEqual(outcome.result, .complete)
        XCTAssertEqual(outcome.missing, 0)
        XCTAssertEqual(outcome.unverified, 1)
        XCTAssertFalse(outcome.isClean)
        XCTAssertTrue(h.engine.message.hasPrefix("Synced."), h.engine.message)
        XCTAssertFalse(h.engine.message.contains("could not be verified"))
    }

    func testValidPageBeforeOffSupersedesAnEarlierUnverifiedCopy() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 100, newest: 101)
        deliver(h, [100])
        var corrupt = realPage(101, session: 3, boundary: 9)
        corrupt[corrupt.count - 1] = 2
        h.radio.send(.payload(notification([corrupt])))
        XCTAssertEqual(h.engine.phase, .stopping)
        // The valid copy arrives after STOP and before the correlated OFF.
        deliver(h, [101])
        confirmStop(h)
        let outcome = try XCTUnwrap(h.engine.lastOutcome)
        XCTAssertEqual(outcome.result, .complete)
        XCTAssertEqual(outcome.missing, 0)
        XCTAssertEqual(outcome.note, "")
        XCTAssertTrue(h.engine.message.hasPrefix("Synced."), h.engine.message)
        XCTAssertFalse(h.engine.message.contains("could not be verified"))
        XCTAssertFalse(h.engine.message.contains("still to download"))
        // The corrupt copy is still kept as evidence.
        XCTAssertEqual(outcome.unverified, 1)
        XCTAssertFalse(outcome.isClean)

        // Two outstanding and one later superseded: the message counts only the one still unverified.
        let h2 = try Harness()
        defer { h2.close(); try? FileManager.default.removeItem(at: h2.root) }
        startSync(h2, oldest: 100, newest: 102)
        var corrupt102 = realPage(102, session: 3, boundary: 9)
        corrupt102[corrupt102.count - 1] = 2
        deliver(h2, [100], override: [:])
        h2.radio.send(.payload(notification([corrupt, corrupt102])))
        XCTAssertEqual(h2.engine.phase, .stopping)
        deliver(h2, [101])
        confirmStop(h2)
        XCTAssertEqual(h2.engine.lastOutcome?.result, .incomplete)
        XCTAssertEqual(h2.engine.lastOutcome?.missingRanges, [.init(first: 102, last: 102)])
        XCTAssertTrue(h2.engine.message.hasPrefix("The Pendant sent every page, but 1 could not be verified."), h2.engine.message)
    }

    // Finding 5: Tina's saved state, built synthetically. Three incomplete windows under session 270026 list the
    // seven boundary pages, which earlier builds kept only as evidence (sessions 270019...270025).
    private func tinasState() throws -> URL {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: "PendantKeeper-" + UUID().uuidString)
        let seed = try Harness(root: root)
        let library = try XCTUnwrap(seed.engine.library)
        for entry in realWindow {
            let bytes = realPage(entry.index, session: entry.session, boundary: entry.boundary)
            if entry.boundary == nil { _ = try library.ingest(bytes, device: device) }
            else { try library.preserve(bytes, index: entry.index, conflict: false) }
        }
        seed.close()
        // The 62c73a2 build that kept these files recorded no provenance and wrote no legacy manifest.
        forgetLegacyMigration(seed.archiveRoot)
        let window = SyncWindow(oldest: 2_799_839, newest: 2_799_856, session: 270_026, freePages: 95_215, totalPages: 95_232)
        let gaps = realWindow.filter { $0.boundary != nil }.map { PageGap(first: $0.index, last: $0.index) }.dropLast()
            + [PageGap(first: 2_799_855, last: 2_799_856)]
        var saved = SyncJournal()
        saved.pendant = RememberedPendant(id: device, name: "Test Pendant")
        for _ in 0..<3 {
            var outcome = SyncOutcome(id: UUID(), peripheral: device, window: window, started: .distantPast,
                                      finished: .distantPast, result: .incomplete, note: "The Pendant stopped sending pages.")
            outcome.received = 10
            outcome.newPages = 10
            outcome.unverified = 7
            outcome.missing = 8
            outcome.missingRanges = Array(gaps)
            saved.history.append(outcome)
            saved.outstanding = (saved.outstanding ?? []) + [.init(id: outcome.id, peripheral: device, window: window, gaps: Array(gaps))]
        }
        try JSONEncoder.keeper.encode(saved).write(to: root.appending(path: "Support/sync-journal.json"))
        return root
    }

    func testRecoveredBoundaryPagesClearTinasStaleWindowsAfterASessionChange() async throws {
        let boundaries = realWindow.filter { $0.boundary != nil }.map { PageGap(first: $0.index, last: $0.index) }
        for session: UInt32 in [270_026, 270_027] {
            let root = try tinasState()
            defer { try? FileManager.default.removeItem(at: root) }
            var h = try Harness(root: root)
            h.engine.launch()
            // Her state on launch: three windows, each still missing the seven boundary pages, and seven evidence files.
            XCTAssertEqual(h.engine.outstanding.count, 3)
            XCTAssertTrue(h.engine.outstanding.allSatisfy { $0.gaps == boundaries }, "\(h.engine.outstanding.map(\.gaps))")
            XCTAssertEqual(h.engine.summary.unverifiedFiles, 7)
            XCTAssertEqual(h.engine.summary.pages, 10)

            // The next sync. With a recording since, status names a later session and a longer range.
            let newest: UInt32 = session == 270_026 ? 2_799_856 : 2_799_860
            startSync(h, oldest: 2_799_839, newest: newest, free: 95_232 - UInt64(newest - 2_799_839),
                      total: 95_232, session: session)
            let later = (2_799_856..<newest).map { realPage($0, session: 270_027) }
            deliverReal(h, realPages + later)
            confirmStop(h)
            let outcome = try XCTUnwrap(h.engine.lastOutcome)
            XCTAssertEqual(outcome.result, .complete, "session \(session)")
            XCTAssertTrue(outcome.isClean)
            XCTAssertEqual(outcome.newPages, 7 + later.count)
            XCTAssertEqual(outcome.replayed, 10)
            XCTAssertTrue(h.engine.outstanding.isEmpty, "session \(session): \(h.engine.outstanding.map(\.gaps))")
            XCTAssertEqual(h.engine.summary.pages, 17 + later.count)
            // Evidence is never deleted.
            XCTAssertEqual(h.engine.summary.unverifiedFiles, 7)
            h.close()
            h = try Harness(root: root)
            h.engine.launch()
            XCTAssertTrue(h.engine.outstanding.isEmpty)
            h.close()
        }
    }

    func testStaleWindowsReconcileOnReopenWithoutMarkingOtherRecordersOrLaterSessions() async throws {
        let root = try tinasState()
        defer { try? FileManager.default.removeItem(at: root) }
        var h = try Harness(root: root)
        let saved = try XCTUnwrap(h.engine.outstanding.first)
        let library = try XCTUnwrap(h.engine.library)
        // Evidence alone covers nothing.
        XCTAssertEqual(try library.remaining(in: saved), saved.gaps)
        // The boundary pages arrive as verified primaries outside any sync (as after a kill before the journal update).
        for entry in realWindow where entry.boundary != nil {
            _ = try library.ingest(realPage(entry.index, session: entry.session, boundary: entry.boundary), device: device)
        }
        XCTAssertEqual(try library.remaining(in: saved), [])
        // Another recorder's window with the same gaps is not covered.
        let other = OutstandingWindow(id: UUID(), peripheral: UUID(), window: saved.window, gaps: saved.gaps)
        XCTAssertEqual(try library.remaining(in: other), saved.gaps)
        // A window whose status named session 270020 cannot be filled by pages recorded in later sessions.
        let earlier = SyncWindow(oldest: 2_799_839, newest: 2_799_856, session: 270_020, freePages: 95_215, totalPages: 95_232)
        let early = OutstandingWindow(id: UUID(), peripheral: device, window: earlier, gaps: saved.gaps)
        XCTAssertEqual(try library.remaining(in: early), saved.gaps.filter { $0.first != 2_799_840 })
        h.close()
        h = try Harness(root: root)
        h.engine.launch()
        XCTAssertTrue(h.engine.outstanding.isEmpty)
        XCTAssertEqual(h.engine.journal.history.count, 3)
        h.close()
    }

    // MARK: Round-2 review of 2cd3c62

    /// A one-page sync of a page whose audio record holds a corrupt flag beside a packet.
    private func syncOnePage(_ h: Harness, _ bytes: Data) {
        startSync(h, oldest: 100, newest: 100, free: 99, total: 100)
        h.radio.send(.payload(notification([bytes])))
        if h.engine.phase == .receiving { h.scheduler.fire() }
        confirmStop(h)
    }

    private func flagPage(_ record: Data, sibling: Data = Data()) -> Data {
        let content = scalar(1, 1_796_000_000_000) + message(3, message(2, record)) + sibling
        return scalar(2, 3) + scalar(5, 100) + message(6, content)
    }

    private static let packet = Data([0xb8]) + Data(repeating: 0, count: 38)

    // Finding 1: an encrypted sibling or a high-entropy payload masked the invalid flag as suspected encryption.
    func testInvalidFlagBesideEncryptedOrHighEntropyContentCannotQualify() async throws {
        let corrupt = scalar(9, 2) + message(4, Self.packet)
        let siblings = [
            ("encrypted sibling", message(3, message(2, message(13, message(2, Data(repeating: 77, count: 100)))))),
            ("high-entropy log", message(3, message(10, Data((0...255).map(UInt8.init))))),
        ]
        for (name, sibling) in siblings {
            let services = AutomationSpy()
            let h = try Harness(services: services)
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            h.engine.launch()
            let bytes = flagPage(corrupt, sibling: sibling)
            XCTAssertEqual(FlashPage.trialPage(storageBuffer: bytes).classification, .malformed, name)
            syncOnePage(h, bytes)
            let outcome = try XCTUnwrap(h.engine.lastOutcome)
            XCTAssertEqual(outcome.result, .incomplete, name)
            XCTAssertEqual(outcome.missingRanges, [.init(first: 100, last: 100)], name)
            XCTAssertFalse(services.state.qualified, name)
            XCTAssertEqual(h.engine.summary.pages, 0, name)
            XCTAssertEqual(h.engine.summary.unverifiedFiles, 1, name)
        }
    }

    // Finding 3: a well-formed flag beside a packet is archived and playable, as on main, and never ACK-eligible.
    func testWellFormedFlagBesideAPacketIsArchivedNotEvidence() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        syncOnePage(h, flagPage(scalar(9, 1) + message(4, Self.packet)))
        let outcome = try XCTUnwrap(h.engine.lastOutcome)
        XCTAssertEqual(outcome.result, .complete)
        XCTAssertTrue(outcome.isClean)
        XCTAssertEqual(h.engine.summary.pages, 1)
        XCTAssertEqual(h.engine.summary.unverifiedFiles, 0)
        let entry = try XCTUnwrap(h.engine.library?.archive.entries.first)
        XCTAssertEqual(entry.classification, .unverified)
        XCTAssertFalse(entry.ackable)
        XCTAssertTrue(services.state.qualified)
    }

    // Finding 2: a recorder that reuses an index. Session 1's page must not erase session 3's gap at that index.
    func testReusedIndexFromAnotherSessionKeepsTheGap() async throws {
        let h = try Harness()
        defer { try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        startSync(h, oldest: 100, newest: 100, free: 99, total: 100, session: 1)
        h.radio.send(.payload(notification([realPage(100, session: 1)])))
        confirmStop(h)
        XCTAssertEqual(h.engine.lastOutcome?.result, .complete)
        let broken = scalar(2, 3) + scalar(5, 100) + message(6, message(3, message(2, scalar(9, 2))))
        startSync(h, oldest: 100, newest: 100, free: 99, total: 100, session: 3)
        h.radio.send(.payload(notification([broken])))
        if h.engine.phase == .receiving { h.scheduler.fire() }
        confirmStop(h)
        XCTAssertEqual(h.engine.lastOutcome?.missing, 1)
        XCTAssertEqual(h.engine.outstanding.map(\.gaps), [[.init(first: 100, last: 100)]])
        h.close()
        let reopened = try Harness(root: h.root)
        reopened.engine.launch()
        XCTAssertEqual(reopened.engine.outstanding.map(\.gaps), [[.init(first: 100, last: 100)]])
        XCTAssertEqual(reopened.engine.summary.unverifiedFiles, 1)
        reopened.close()
    }

    func testCrossSessionCoverageNeedsBindingEvidenceAndTheOnlyCaptureAtThatIndex() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let library = try XCTUnwrap(h.engine.library)
        let window = SyncWindow(oldest: 100, newest: 105, session: 5, freePages: 94, totalPages: 100)
        let saved = OutstandingWindow(id: UUID(), peripheral: device, window: window, gaps: [.init(first: 100, last: 105)])
        let record = SyncRecord(id: saved.id, peripheral: device, window: window, started: .distantPast, batchMayBeActive: false)
        /// An earlier session's primary whose exact bytes arrived during this window's sync and could not be verified
        /// then: the evidence, its arrival witness, and the primary a later build verified.
        func bound(_ index: UInt32, session: UInt32) throws {
            try library.preserve(realPage(index, session: session), index: index, conflict: false)
            try library.recordUnverifiedArrival(realPage(index, session: session), index: index, during: record)
            _ = try library.ingest(realPage(index, session: session), device: device)
        }
        // 100: the only capture, from an earlier session, bound by identical evidence. It covers.
        try bound(100, session: 1)
        // 101: verified primaries from two sessions. Neither can say which recording the window meant.
        try bound(101, session: 1)
        _ = try library.ingest(realPage(101, session: 2), device: device)
        // 102: a bound primary and a corrupt copy from the same session. Its own corrupt copy is not a reuse.
        try bound(102, session: 2)
        try library.preserve(realPage(102, session: 2, boundary: 2), index: 102, conflict: false)
        // 103: a bound primary and evidence whose session can't be read.
        try bound(103, session: 2)
        try library.preserve(scalar(5, 103) + Data([0xff]), index: 103, conflict: false)
        // 104: an earlier primary with no evidence. Nothing shows it is the page the window was missing.
        _ = try library.ingest(realPage(104, session: 1), device: device)
        // 105: an earlier primary whose only evidence is a different copy from the same session.
        _ = try library.ingest(realPage(105, session: 2), device: device)
        try library.preserve(realPage(105, session: 2, boundary: 2), index: 105, conflict: false)
        let open: [PageGap] = [.init(first: 101, last: 101), .init(first: 103, last: 105)]
        XCTAssertEqual(try library.remaining(in: saved), open)
        // Identical evidence alone binds nothing: it names neither the recorder nor the sync that delivered it.
        try library.preserve(realPage(104, session: 1), index: 104, conflict: false)
        XCTAssertEqual(try library.remaining(in: saved), open)
        // A witness from another sync binds nothing.
        try library.recordUnverifiedArrival(realPage(104, session: 1), index: 104, during: SyncRecord(
            id: UUID(), peripheral: device, window: window, started: .distantPast, batchMayBeActive: false))
        XCTAssertEqual(try library.remaining(in: saved), open)
        // A witness of other bytes binds nothing, even renamed for the primary's hash.
        let altered = realPage(104, session: 1, packets: 29)
        try library.recordUnverifiedArrival(altered, index: 104, during: record)
        XCTAssertEqual(try library.remaining(in: saved), open)
        let primary104 = try XCTUnwrap(library.storageEntries.first { $0.index == 104 })
        let witnesses = h.archiveRoot.appending(path: KeeperArchive.provenanceFolder + "/" + saved.id.uuidString)
        let renamed = witnesses.appending(path: "104-\(primary104.sha256).json")
        try FileManager.default.copyItem(at: witnesses.appending(path: "104-\(KeeperArchive.hash(altered)).json"), to: renamed)
        XCTAssertEqual(try library.remaining(in: saved), open)
        try FileManager.default.removeItem(at: renamed)
        // Another recorder's witness for this sync binds nothing.
        try library.recordUnverifiedArrival(realPage(104, session: 1), index: 104, during: SyncRecord(
            id: saved.id, peripheral: UUID(), window: window, started: .distantPast, batchMayBeActive: false))
        XCTAssertEqual(try library.remaining(in: saved), open)
        // Another recorder's primary at 100 does not block this recorder's coverage.
        _ = try library.ingest(realPage(100, session: 4), device: UUID())
        XCTAssertEqual(try library.remaining(in: saved), open)
        // A primary from the window's own session always covers, as on main, with or without evidence.
        _ = try library.ingest(realPage(101, session: 5), device: device)
        _ = try library.ingest(realPage(105, session: 5), device: device)
        XCTAssertEqual(try library.remaining(in: saved), [.init(first: 103, last: 104)])
    }

    // Follow-up to PR #12, round-3 review of 7ddcbbb: session 1 archived page 100; session 3 occupies 100...101 and
    // only 101 arrives. 9a1b198 cleared gap 100 with session 1's page, including after relaunch. A retry then
    // stored session 3's page 100 as new, which shows the phone never had it.
    func testEarlierPageAtAReusedIndexCannotFillALaterWindowsGap() async throws {
        let h = try Harness()
        defer { try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        startSync(h, oldest: 100, newest: 100, free: 99, total: 100, session: 1)
        h.radio.send(.payload(notification([realPage(100, session: 1)])))
        confirmStop(h)
        XCTAssertEqual(h.engine.lastOutcome?.result, .complete)
        startSync(h, oldest: 100, newest: 101, free: 98, total: 100, session: 3)
        h.radio.send(.payload(notification([realPage(101, session: 3)])))
        if h.engine.phase == .receiving { h.scheduler.fire() }
        confirmStop(h)
        XCTAssertEqual(h.engine.lastOutcome?.result, .incomplete)
        XCTAssertEqual(h.engine.outstanding.map(\.gaps), [[.init(first: 100, last: 100)]])
        h.close()
        let reopened = try Harness(root: h.root)
        defer { reopened.close() }
        reopened.engine.launch()
        XCTAssertEqual(reopened.engine.outstanding.map(\.gaps), [[.init(first: 100, last: 100)]])
        startSync(reopened, oldest: 100, newest: 101, free: 98, total: 100, session: 3)
        reopened.radio.send(.payload(notification([realPage(100, session: 3), realPage(101, session: 3)])))
        confirmStop(reopened)
        XCTAssertEqual(reopened.engine.lastOutcome?.result, .complete)
        XCTAssertEqual(reopened.engine.lastOutcome?.newPages, 1)
        XCTAssertEqual(reopened.engine.lastOutcome?.replayed, 1)
        XCTAssertTrue(reopened.engine.outstanding.isEmpty, "\(reopened.engine.outstanding.map(\.gaps))")
        XCTAssertEqual(reopened.engine.summary.pages, 3)
    }

    // PR #15 review, P2 at KeeperArchive.swift:191. Recorder A archived session 1's page 100. Recorder B then delivered
    // those exact bytes over a different page 100 of its own, which kept them as a conflict file. A's session 3 window
    // (100...101) received only page 101. On af7a247 B's conflict file satisfied the hash check: gap 100 cleared,
    // stayed cleared after relaunch, and a retry stored session 3's page 100 as new.
    func testAnotherRecordersConflictFileCannotFillAWindowsGap() async throws {
        let h = try Harness()
        defer { try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        startSync(h, oldest: 100, newest: 100, free: 99, total: 100, session: 1)
        h.radio.send(.payload(notification([realPage(100, session: 1)])))
        confirmStop(h)
        XCTAssertEqual(h.engine.lastOutcome?.result, .complete)
        let library = try XCTUnwrap(h.engine.library)
        let other = UUID()
        _ = try library.ingest(realPage(100, session: 1, packets: 29), device: other)
        XCTAssertEqual(try library.ingest(realPage(100, session: 1), device: other), .conflict(100))
        startSync(h, oldest: 100, newest: 101, free: 98, total: 100, session: 3)
        h.radio.send(.payload(notification([realPage(101, session: 3)])))
        if h.engine.phase == .receiving { h.scheduler.fire() }
        confirmStop(h)
        XCTAssertEqual(h.engine.lastOutcome?.result, .incomplete)
        XCTAssertEqual(h.engine.outstanding.map(\.gaps), [[.init(first: 100, last: 100)]])
        h.close()
        let reopened = try Harness(root: h.root)
        defer { reopened.close() }
        reopened.engine.launch()
        XCTAssertEqual(reopened.engine.outstanding.map(\.gaps), [[.init(first: 100, last: 100)]])
        startSync(reopened, oldest: 100, newest: 101, free: 98, total: 100, session: 3)
        reopened.radio.send(.payload(notification([realPage(100, session: 3), realPage(101, session: 3)])))
        confirmStop(reopened)
        XCTAssertEqual(reopened.engine.lastOutcome?.result, .complete)
        XCTAssertEqual(reopened.engine.lastOutcome?.newPages, 1)
        XCTAssertTrue(reopened.engine.outstanding.isEmpty, "\(reopened.engine.outstanding.map(\.gaps))")
    }

    // PR #15 review, P2 at KeeperArchive.swift:191, second case. Evidence identical to session 1's page 100, kept by an
    // earlier sync of the same recorder, cleared session 3's gap at 100 on af7a247: evidence names neither the sync nor
    // the window that kept it. It binds nothing, also when it predates this build's provenance (legacy evidence),
    // because this build saw session 3's sync.
    func testThisRecordersEarlierEvidenceAtAReusedIndexCannotFillALaterWindowsGap() async throws {
        for legacy in [false, true] {
            let first = try Harness()
            defer { try? FileManager.default.removeItem(at: first.root) }
            first.engine.launch()
            startSync(first, oldest: 100, newest: 100, free: 99, total: 100, session: 1)
            first.radio.send(.payload(notification([realPage(100, session: 1)])))
            confirmStop(first)
            XCTAssertEqual(first.engine.lastOutcome?.result, .complete)
            try XCTUnwrap(first.engine.library).preserve(realPage(100, session: 1), index: 100, conflict: false)
            var h = first
            if legacy {
                first.close()
                forgetLegacyMigration(first.archiveRoot)
                h = try Harness(root: first.root)
                h.engine.launch()
            }
            startSync(h, oldest: 100, newest: 101, free: 98, total: 100, session: 3)
            h.radio.send(.payload(notification([realPage(101, session: 3)])))
            if h.engine.phase == .receiving { h.scheduler.fire() }
            confirmStop(h)
            XCTAssertEqual(h.engine.outstanding.map(\.gaps), [[.init(first: 100, last: 100)]], "legacy \(legacy)")
            h.close()
            let reopened = try Harness(root: first.root)
            reopened.engine.launch()
            XCTAssertEqual(reopened.engine.outstanding.map(\.gaps), [[.init(first: 100, last: 100)]], "legacy \(legacy)")
            startSync(reopened, oldest: 100, newest: 101, free: 98, total: 100, session: 3)
            reopened.radio.send(.payload(notification([realPage(100, session: 3), realPage(101, session: 3)])))
            confirmStop(reopened)
            XCTAssertEqual(reopened.engine.lastOutcome?.newPages, 1, "legacy \(legacy)")
            XCTAssertTrue(reopened.engine.outstanding.isEmpty, "legacy \(legacy)")
            reopened.close()
        }
    }

    // The legacy route serves windows earlier builds saved, whose sync this build never saw. Legacy evidence binds only
    // where nothing else could have supplied the bytes: every evidence file at the index predates this build's
    // provenance, sits in unverified/, holds the primary's exact bytes, and no other recorder has a primary there.
    func testLegacyEvidenceBindsOnlyWhereNothingElseCouldHaveSuppliedTheBytes() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: "PendantKeeper-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let seed = try Harness(root: root)
        let earlier = try XCTUnwrap(seed.engine.library)
        // An earlier build kept these before any of the pages could be verified.
        for index: UInt32 in [100, 101, 103, 104] { try earlier.preserve(realPage(index, session: 1), index: index, conflict: false) }
        // 101: the same bytes also sit in conflicts/, as another recorder's conflicting replay leaves them.
        try earlier.preserve(realPage(101, session: 1), index: 101, conflict: true)
        // 102: a file named for the primary's hash whose bytes differ.
        try realPage(102, session: 1, packets: 29)
            .write(to: seed.archiveRoot.appending(path: "unverified/102-\(KeeperArchive.hash(realPage(102, session: 1))).page"))
        seed.close()
        forgetLegacyMigration(seed.archiveRoot)

        let h = try Harness(root: root)
        defer { h.close() }
        let library = try XCTUnwrap(h.engine.library)
        for index: UInt32 in 100...104 { _ = try library.ingest(realPage(index, session: 1), device: device) }
        // 103: another recorder also archived a page 103.
        _ = try library.ingest(realPage(103, session: 2), device: UUID())
        // 104: newer evidence, kept after this build's first index, beside the legacy file.
        try library.preserve(realPage(104, session: 1, boundary: 2), index: 104, conflict: false)
        let window = SyncWindow(oldest: 100, newest: 104, session: 3, freePages: 95, totalPages: 100)
        let saved = OutstandingWindow(id: UUID(), peripheral: device, window: window, gaps: [.init(first: 100, last: 104)])
        XCTAssertEqual(try library.remaining(in: saved), [.init(first: 101, last: 104)])
        // A window whose sync this build saw never takes the legacy route.
        let record = SyncRecord(id: saved.id, peripheral: device, window: window, started: .distantPast, batchMayBeActive: false)
        _ = try library.ingest(realPage(200, session: 3), during: record)
        XCTAssertEqual(try library.remaining(in: saved), [.init(first: 100, last: 104)])
    }

    // PR #15 review, P3 at KeeperArchive.swift:209. Reconciliation read and hashed whole evidence files, even ones over
    // the archive's 4 MiB limit; 1 byte over took 2 s on the reviewer's Mac. The size is checked first now, so such a
    // file is never read. It binds nothing and, with no readable session, keeps the gap open.
    func testOversizedEvidenceIsNeverReadAndKeepsTheGapOpen() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: "PendantKeeper-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let seed = try Harness(root: root)
        try XCTUnwrap(seed.engine.library).preserve(realPage(100, session: 1), index: 100, conflict: false)
        seed.close()
        forgetLegacyMigration(seed.archiveRoot)
        let h = try Harness(root: root)
        defer { h.close() }
        let library = try XCTUnwrap(h.engine.library)
        _ = try library.ingest(realPage(100, session: 1), device: device)
        let window = SyncWindow(oldest: 100, newest: 100, session: 3, freePages: 99, totalPages: 100)
        let saved = OutstandingWindow(id: UUID(), peripheral: device, window: window, gaps: [.init(first: 100, last: 100)])
        XCTAssertEqual(try library.remaining(in: saved), [])
        // A sparse 256 MiB file at the same index.
        let big = h.archiveRoot.appending(path: "unverified/100-" + String(repeating: "0", count: 64) + ".page")
        XCTAssertTrue(FileManager.default.createFile(atPath: big.path, contents: nil))
        let handle = try FileHandle(forWritingTo: big)
        try handle.truncate(atOffset: 256 << 20)
        try handle.close()
        let start = ContinuousClock.now
        XCTAssertEqual(try library.remaining(in: saved), saved.gaps)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(3))
        // One byte over the limit binds nothing either; exactly at the limit is read.
        let limit = KeeperArchive.evidenceByteLimit
        let edge = h.root.appending(path: "edge")
        try Data(count: limit + 1).write(to: edge)
        XCTAssertNil(try KeeperArchive.boundedContents(of: edge, limit: limit))
        try Data(count: limit).write(to: edge)
        XCTAssertEqual(try KeeperArchive.boundedContents(of: edge, limit: limit)?.count, limit)
    }

    // PR #15 review, P2 at FlashPage.swift:120 and P3 at :191, through Keeper. On af7a247 each page archived as suspected
    // encryption, so the sync reported Complete and qualified automation with no evidence. Each is malformed now: the
    // sync stays incomplete and the page is preserved.
    func testMalformedEncryptedRecordOrFlagWithPCMStaysIncompleteAndPreserved() async throws {
        let pcm = Data(repeating: 0x10, count: 64)
        let ciphertext = Data(repeating: 77, count: 100)
        let pcmSibling = message(3, message(2, message(1, pcm)))
        let encrypted = message(3, message(2, message(13, message(2, ciphertext))))
        let cases: [(String, Data, Data)] = [
            ("field 13 as a varint beside PCM", scalar(13, 5), pcmSibling),
            ("truncated nested ciphertext beside PCM", message(13, message(2, ciphertext).dropLast()), pcmSibling),
            ("stop flag with PCM beside encryption", scalar(9, 1) + message(1, pcm), encrypted),
        ]
        for (name, record, sibling) in cases {
            let services = AutomationSpy()
            let h = try Harness(services: services)
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            h.engine.launch()
            let bytes = flagPage(record, sibling: sibling)
            XCTAssertEqual(FlashPage.trialPage(storageBuffer: bytes).classification, .malformed, name)
            syncOnePage(h, bytes)
            let outcome = try XCTUnwrap(h.engine.lastOutcome)
            XCTAssertEqual(outcome.result, .incomplete, name)
            XCTAssertEqual(outcome.missingRanges, [.init(first: 100, last: 100)], name)
            XCTAssertFalse(services.state.qualified, name)
            XCTAssertEqual(h.engine.summary.pages, 0, name)
            XCTAssertEqual(h.engine.summary.unverifiedFiles, 1, name)
        }
    }

    // MARK: PR #15 round-3 review of ecabcd5

    // P2 at KeeperArchive.swift:342. Session 1 archived page 100, and an earlier build kept identical evidence. Session
    // 3 reused index 100 and its sync delivered nothing. On ecabcd5 the sync was marked only at its first capture, so
    // its window looked like an earlier build's: the legacy evidence cleared gap 100 at once and after relaunch.
    func testASyncThatDeliversNothingIsNeverTreatedAsAnEarlierBuilds() async throws {
        let first = try Harness()
        defer { try? FileManager.default.removeItem(at: first.root) }
        first.engine.launch()
        startSync(first, oldest: 100, newest: 100, free: 99, total: 100, session: 1)
        first.radio.send(.payload(notification([realPage(100, session: 1)])))
        confirmStop(first)
        XCTAssertEqual(first.engine.lastOutcome?.result, .complete)
        try XCTUnwrap(first.engine.library).preserve(realPage(100, session: 1), index: 100, conflict: false)
        first.close()
        forgetLegacyMigration(first.archiveRoot)
        let h = try Harness(root: first.root)
        h.engine.launch()
        startSync(h, oldest: 100, newest: 100, free: 99, total: 100, session: 3)
        // The mark is on disk before the batch is requested and before any page arrives.
        let sync = try XCTUnwrap(h.engine.journal.active?.id)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: h.archiveRoot.appending(path: KeeperArchive.provenanceFolder + "/\(sync.uuidString)/sync.json").path))
        if h.engine.phase == .receiving { h.scheduler.fire() }
        confirmStop(h)
        XCTAssertEqual(h.engine.lastOutcome?.result, .incomplete)
        XCTAssertEqual(h.engine.outstanding.map(\.gaps), [[.init(first: 100, last: 100)]])
        h.close()
        let reopened = try Harness(root: first.root)
        defer { reopened.close() }
        reopened.engine.launch()
        XCTAssertEqual(reopened.engine.outstanding.map(\.gaps), [[.init(first: 100, last: 100)]])
        startSync(reopened, oldest: 100, newest: 100, free: 99, total: 100, session: 3)
        reopened.radio.send(.payload(notification([realPage(100, session: 3)])))
        confirmStop(reopened)
        XCTAssertEqual(reopened.engine.lastOutcome?.newPages, 1)
        XCTAssertTrue(reopened.engine.outstanding.isEmpty, "\(reopened.engine.outstanding.map(\.gaps))")
    }

    // P2 at KeeperArchive.swift:330. 9a1b198 archived a page with field 13 as a varint as suspected encryption, and an
    // offload receipt recorded that classification. The current rules call those bytes malformed, yet on ecabcd5 the
    // receipt alone covered the gap. An offloaded primary now covers only when its bytes re-validate.
    func testOffloadedPrimaryCoversOnlyWhenItsBytesStillValidate() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: "PendantKeeper-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let stale = scalar(2, 3) + scalar(5, 100) + message(6, scalar(1, 1_796_000_000_000)
            + message(3, message(2, scalar(13, 5))) + message(3, message(2, message(1, Data(repeating: 0x10, count: 64)))))
        XCTAssertEqual(FlashPage(storageBuffer: stale).classification, .malformed)
        let seed = try Harness(root: root)
        let earlier = try XCTUnwrap(seed.engine.library)
        // The earlier build's primary, captured without the current checks.
        _ = try earlier.archive.capture(storageBuffer: stale, scope: PageScope(device: device.uuidString, session: 3,
                                                                                 epoch: KeeperArchive.epoch),
                                        index: 100, day: "2026-11-30")
        _ = try earlier.ingest(realPage(101, session: 3), device: device)
        seed.close()

        let h = try Harness(root: root)
        defer { h.close() }
        let library = try XCTUnwrap(h.engine.library)
        let cloud = CloudPages()
        library.archive.setOffloadStore(cloud)
        let valid = try XCTUnwrap(library.storageEntries.first { $0.index == 101 })
        let old = try XCTUnwrap(library.storageEntries.first { $0.index == 100 })
        XCTAssertEqual(try library.archive.offload(valid, now: h.clock.date + 366 * 86_400) { true }, .offloaded)
        // The earlier build offloaded its page too. Its receipt carries that build's classification.
        let index = h.archiveRoot.appending(path: "offload-index")
        var receipt = try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data(contentsOf: index.appending(path: valid.rawPath + ".json"))) as? [String: Any])
        receipt["entry"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(old))
        receipt["byteCount"] = stale.count
        receipt["classification"] = "suspectedEncrypted"
        receipt["strictClassification"] = "suspectedEncrypted"
        receipt["packetCount"] = 0
        receipt["packetTOCs"] = [Int]()
        let oldReceipt = index.appending(path: old.rawPath + ".json")
        try FileManager.default.createDirectory(at: oldReceipt.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: receipt).write(to: oldReceipt)
        try FileManager.default.removeItem(at: h.archiveRoot.appending(path: old.rawPath))
        cloud.pages[old.sha256] = stale
        XCTAssertNotNil(try library.archive.offloadedPage(old))

        let window = SyncWindow(oldest: 100, newest: 101, session: 3, freePages: 98, totalPages: 100)
        let saved = OutstandingWindow(id: UUID(), peripheral: device, window: window, gaps: [.init(first: 100, last: 101)])
        // The valid page re-validates from its iCloud copy and covers. The stale page does not.
        XCTAssertEqual(try library.remaining(in: saved), [.init(first: 100, last: 100)])
        // While the iCloud copies can't be read and nothing contradicts them, the receipts cover, as before.
        cloud.downloaded = false
        XCTAssertEqual(try library.remaining(in: saved), [])
        // The Pendant delivers the stale bytes again. This build rejects them and keeps them as evidence, and that local
        // copy of the exact bytes decides: the stale page no longer covers.
        XCTAssertEqual(try library.ingest(stale, device: device), .unverified(100))
        XCTAssertEqual(try library.remaining(in: saved), [.init(first: 100, last: 100)])
        // Unverified evidence this build kept at 101, even of other bytes, means the receipt alone can't cover there.
        var corrupt = realPage(101, session: 3)
        corrupt[corrupt.count - 1] ^= 0xff
        try library.preserve(corrupt, index: 101, conflict: false)
        XCTAssertEqual(try library.remaining(in: saved), saved.gaps)
        // Once the iCloud copy is readable, it re-validates and 101 covers again.
        cloud.downloaded = true
        XCTAssertEqual(try library.remaining(in: saved), [.init(first: 100, last: 100)])
    }

    // P3 at KeeperArchive.swift:162. This build froze the legacy evidence (none), then kept evidence identical to session
    // 1's page 100. If the manifest is lost, ecabcd5 froze the archive again on the next launch, so that newer evidence
    // became legacy and cleared a later session's gap at the reused index.
    func testALostLegacyManifestNeverReopensTheMigration() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: "PendantKeeper-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let seed = try Harness(root: root)
        let library = try XCTUnwrap(seed.engine.library)
        try library.preserve(realPage(100, session: 1), index: 100, conflict: false)
        _ = try library.ingest(realPage(100, session: 1), device: device)
        seed.close()
        try FileManager.default.removeItem(at: seed.archiveRoot.appending(path: KeeperArchive.legacyEvidenceManifest))
        let window = SyncWindow(oldest: 100, newest: 100, session: 3, freePages: 99, totalPages: 100)
        let saved = OutstandingWindow(id: UUID(), peripheral: device, window: window, gaps: [.init(first: 100, last: 100)])
        for _ in 0..<2 {
            let h = try Harness(root: root)
            XCTAssertEqual(try XCTUnwrap(h.engine.library).remaining(in: saved), saved.gaps)
            h.close()
        }
    }

    // P3 at KeeperArchive.swift:296. A witness didn't name its sync, so a copy in another sync's folder bound that
    // sync's window on ecabcd5. It names its sync now, and must match the folder it is in.
    func testAWitnessCopiedIntoAnotherSyncsFolderBindsNothing() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let library = try XCTUnwrap(h.engine.library)
        let window = SyncWindow(oldest: 100, newest: 100, session: 5, freePages: 99, totalPages: 100)
        let delivering = SyncRecord(id: UUID(), peripheral: device, window: window, started: .distantPast, batchMayBeActive: false)
        try library.preserve(realPage(100, session: 1), index: 100, conflict: false)
        try library.recordUnverifiedArrival(realPage(100, session: 1), index: 100, during: delivering)
        _ = try library.ingest(realPage(100, session: 1), device: device)
        let own = OutstandingWindow(id: delivering.id, peripheral: device, window: window, gaps: [.init(first: 100, last: 100)])
        XCTAssertEqual(try library.remaining(in: own), [])
        let other = OutstandingWindow(id: UUID(), peripheral: device, window: window, gaps: own.gaps)
        let provenance = h.archiveRoot.appending(path: KeeperArchive.provenanceFolder)
        let name = "100-\(KeeperArchive.hash(realPage(100, session: 1))).json"
        let target = provenance.appending(path: other.id.uuidString)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: provenance.appending(path: delivering.id.uuidString + "/" + name),
                                         to: target.appending(path: name))
        XCTAssertEqual(try library.remaining(in: other), other.gaps)
    }


    // Follow-up to PR #12, round-3 review of 7ddcbbb: a field-13 encrypted chunk beside a schema-valid packet-free
    // record (a PCM chunk, or a stop flag with codec_type) was malformed on 9a1b198 and stayed incomplete on every
    // retry. Main archived it as suspected encryption and completed.
    func testEncryptedPageWithAPacketFreeSiblingRecordCompletes() async throws {
        let encrypted = message(3, message(2, message(13, message(2, Data(repeating: 77, count: 100)))))
        let records = [
            ("PCM chunk", message(1, Data(repeating: 0x10, count: 64))),
            ("stop flag with codec_type", scalar(9, 1) + scalar(10, 1)),
        ]
        for (name, record) in records {
            let services = AutomationSpy()
            let h = try Harness(services: services)
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            h.engine.launch()
            let bytes = flagPage(record, sibling: encrypted)
            XCTAssertEqual(FlashPage.trialPage(storageBuffer: bytes).classification, .suspectedEncrypted, name)
            syncOnePage(h, bytes)
            let outcome = try XCTUnwrap(h.engine.lastOutcome)
            XCTAssertEqual(outcome.result, .complete, name)
            XCTAssertTrue(outcome.isClean, name)
            XCTAssertEqual(h.engine.summary.pages, 1, name)
            XCTAssertEqual(h.engine.summary.unverifiedFiles, 0, name)
            let entry = try XCTUnwrap(h.engine.library?.archive.entries.first, name)
            XCTAssertEqual(entry.classification, .suspectedEncrypted, name)
            XCTAssertFalse(entry.ackable, name)
        }
    }

    // Finding 4a: a verification an earlier build saved for a contradictory status is never "unchanged".
    func testContradictorySavedVerificationIsNeverUnchanged() async throws {
        let services = AutomationSpy()
        let clock = Date(timeIntervalSince1970: 1_796_083_200)
        var old = AutoSyncScheduler.State()
        old.enabled = true
        old.qualified = true
        old.lastVerified = clock.addingTimeInterval(-60)
        old.verifiedRecorder = device
        old.verifiedSnapshot = try TrialStorageSnapshot(payload: status(oldest: 100, newest: 98, request: 1, free: 98, total: 100))
        old.failures = 2
        services.state = try JSONDecoder().decode(AutoSyncScheduler.State.self, from: JSONEncoder().encode(old))
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: "PendantKeeper-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try SyncJournalStore(directory: root.appending(path: "Support"), policy: TestFilePolicy())
            .remember(RememberedPendant(id: device, name: "Synthetic"))
        let h = try Harness(root: root, services: services)
        defer { h.close() }
        XCTAssertEqual(h.clock.date, clock)
        let policy = try XCTUnwrap(h.engine.automation)
        XCTAssertFalse(policy.recentlyVerified(try XCTUnwrap(old.verifiedSnapshot), recorder: device, now: h.clock.date))
        h.engine.launch()
        h.engine.wakeAutomatic(.foreground)
        h.radio.send(.found(device, "Synthetic"))
        h.radio.ready()
        h.radio.send(.payload(status(oldest: 100, newest: 98, request: UInt32(h.radio.commands.count), free: 98, total: 100)))
        if h.engine.phase == .disconnecting { h.radio.send(.disconnected(nil)) }
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertFalse(h.engine.message.contains("unchanged"), h.engine.message)
        XCTAssertTrue(h.engine.message.contains("don't agree"), h.engine.message)
        XCTAssertEqual(services.state.failures, 3)
        XCTAssertEqual(services.state.retryAt, h.clock.date + 1_200)
        XCTAssertEqual(services.state.lastVerified, old.lastVerified)
    }

    // Finding 4b: a clean outcome saved for a contradictory status does not enable or qualify automation.
    func testLegacyCleanOutcomeForAContradictoryStatusDoesNotQualify() async throws {
        for (free, qualifies) in [(UInt64(97), false), (98, true), (99, true)] {
            let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: "PendantKeeper-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let window = SyncWindow(oldest: 100, newest: 101, session: 3, freePages: free, totalPages: 100)
            var journal = SyncJournal()
            journal.pendant = RememberedPendant(id: device, name: "Synthetic")
            journal.history = [SyncOutcome(id: UUID(), peripheral: device, window: window, started: .distantPast,
                                           finished: .distantPast, result: .complete)]
            try FileManager.default.createDirectory(at: root.appending(path: "Support"), withIntermediateDirectories: true)
            try JSONEncoder.keeper.encode(journal).write(to: root.appending(path: "Support/sync-journal.json"))
            let services = AutomationSpy()
            let h = try Harness(root: root, services: services)
            XCTAssertEqual(services.state.qualified, qualifies, "free \(free)")
            XCTAssertEqual(services.state.enabled, qualifies, "free \(free)")
            XCTAssertEqual(h.engine.lastOutcome?.isClean, qualifies, "free \(free)")
            h.close()
        }
    }

    // MARK: PR #15 round-4 review of e10bb85

    /// An Omi-shaped page: session 7, index 100, one record whose Opus frames sit in field 1 (repeated), as in Omi's
    /// golden receive vectors, optionally with more nested in a field-2 container as in `nested_audio_containers`.
    private func omiPage(frames: Int, nested: Int = 0, flag: Data = Data()) -> Data {
        let frame = Data([0xb8]) + Data(repeating: 0x11, count: 39)
        var record = flag
        for _ in 0..<frames { record += message(1, frame) }
        if nested > 0 { record += message(2, (0..<nested).reduce(Data()) { body, _ in body + message(1, frame) }) }
        let content = scalar(1, 1_750_000_000_000) + message(3, scalar(1, 0) + message(2, record))
        return scalar(2, 7) + scalar(5, 100) + message(6, content)
    }

    // P2 at FlashPage.swift:127. e10bb85 salvaged frames only from fields 4/5, so Omi's field-1 pages were malformed
    // and left the sync incomplete, and `nested_audio_containers` completed with no frames. Flagless records salvage
    // Omi's sample fields again: the page is archived as `.unverified`, playable, and never ACK-eligible.
    func testOmiFieldOneAudioCompletesTheSyncAndNeverAcks() async throws {
        for (name, frames, nested) in [("single fragment", 8, 0), ("nested containers", 1, 5)] {
            let services = AutomationSpy()
            let h = try Harness(services: services)
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            h.engine.launch()
            let bytes = omiPage(frames: frames, nested: nested)
            let parsed = FlashPage.trialPage(storageBuffer: bytes)
            XCTAssertEqual(parsed.classification, .unverified, name)
            XCTAssertEqual(parsed.frames.count, frames + nested, name)
            startSync(h, oldest: 100, newest: 100, free: 99, total: 100, session: 7)
            h.radio.send(.payload(notification([bytes])))
            if h.engine.phase == .receiving { h.scheduler.fire() }
            confirmStop(h)
            let outcome = try XCTUnwrap(h.engine.lastOutcome)
            XCTAssertEqual(outcome.result, .complete, name)
            XCTAssertEqual(h.engine.summary.pages, 1, name)
            XCTAssertEqual(h.engine.summary.unverifiedFiles, 0, name)
            let entry = try XCTUnwrap(h.engine.library?.archive.entries.first, name)
            XCTAssertEqual(entry.classification, .unverified, name)
            XCTAssertFalse(entry.ackable, name)
        }
        // The same record behind a boundary flag is marker plus PCM: malformed, kept as evidence, the gap stays.
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        let marked = omiPage(frames: 8, flag: scalar(9, 1))
        XCTAssertEqual(FlashPage.trialPage(storageBuffer: marked).classification, .malformed)
        startSync(h, oldest: 100, newest: 100, free: 99, total: 100, session: 7)
        h.radio.send(.payload(notification([marked])))
        if h.engine.phase == .receiving { h.scheduler.fire() }
        confirmStop(h)
        XCTAssertEqual(h.engine.lastOutcome?.result, .incomplete)
        XCTAssertFalse(services.state.qualified)
        XCTAssertEqual(h.engine.summary.pages, 0)
        XCTAssertEqual(h.engine.summary.unverifiedFiles, 1)
    }

    // P2 at FlashPage.swift:276. The wire-type table left out `bytes reserved_1 = 6`. A varint in field 6 beside a valid
    // packet yielded one frame; on e10bb85 Keeper reported Complete, qualified automation and kept no evidence.
    func testReservedFieldSixAsAVarintKeepsTheGapAndItsEvidence() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        let packet = Data([0xb8]) + Data(repeating: 0, count: 39)
        let bytes = scalar(2, 3) + scalar(5, 100)
            + message(6, scalar(1, 1_796_000_000_000) + message(3, message(2, scalar(6, 3) + message(4, packet))))
        XCTAssertEqual(FlashPage.trialPage(storageBuffer: bytes).classification, .malformed)
        syncOnePage(h, bytes)
        let outcome = try XCTUnwrap(h.engine.lastOutcome)
        XCTAssertEqual(outcome.result, .incomplete)
        XCTAssertEqual(outcome.missingRanges, [.init(first: 100, last: 100)])
        XCTAssertFalse(services.state.qualified)
        XCTAssertEqual(h.engine.summary.pages, 0)
        XCTAssertEqual(h.engine.summary.unverifiedFiles, 1)
    }

    // P2 at KeeperArchive.swift:378. A readable iCloud copy whose bytes no longer hash to the ledger threw
    // `changedCopy`, `covers` swallowed it, and on e10bb85 the receipt cleared the gap. A copy that fails verification
    // never covers; only a genuinely unavailable copy falls back to the receipt rule.
    func testAChangedICloudCopyNeverCoversItsGap() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let library = try XCTUnwrap(h.engine.library)
        _ = try library.ingest(realPage(100, session: 3), device: device)
        let entry = try XCTUnwrap(library.storageEntries.first { $0.index == 100 })
        let cloud = CloudPages()
        library.archive.setOffloadStore(cloud)
        XCTAssertEqual(try library.archive.offload(entry, now: h.clock.date + 366 * 86_400) { true }, .offloaded)
        let window = SyncWindow(oldest: 100, newest: 100, session: 3, freePages: 99, totalPages: 100)
        let saved = OutstandingWindow(id: UUID(), peripheral: device, window: window, gaps: [.init(first: 100, last: 100)])
        // The intact copy re-validates and covers.
        XCTAssertEqual(try library.remaining(in: saved), [])
        // The reviewer's repro: one changed byte in the readable cloud copy.
        cloud.pages[entry.sha256]![cloud.pages[entry.sha256]!.count - 1] ^= 1
        XCTAssertThrowsError(try library.archive.verifiedPrimary(entry)) {
            XCTAssertEqual($0 as? ArchiveOffloadError, .changedCopy)
        }
        XCTAssertEqual(try library.remaining(in: saved), saved.gaps)
        // A readable document that fails the store's own checks is the same verdict.
        cloud.pages[entry.sha256]![cloud.pages[entry.sha256]!.count - 1] ^= 1
        cloud.failure = ArchiveOffloadError.changedCopy
        XCTAssertEqual(try library.remaining(in: saved), saved.gaps)
        // A genuinely unavailable copy falls back to the receipt: not downloaded, unreadable, missing, or no store.
        cloud.failure = nil
        cloud.downloaded = false
        XCTAssertEqual(try library.remaining(in: saved), [])
        cloud.downloaded = true
        cloud.failure = CocoaError(.fileReadNoPermission)
        XCTAssertEqual(try library.remaining(in: saved), [])
        cloud.failure = CocoaError(.fileReadNoSuchFile)
        XCTAssertEqual(try library.remaining(in: saved), [])
        cloud.failure = nil
        cloud.available = false
        XCTAssertEqual(try library.remaining(in: saved), [])
        // A changed copy that is later restored covers again.
        cloud.available = true
        XCTAssertEqual(try library.remaining(in: saved), [])
    }

}

#if SWIFT_PACKAGE
@MainActor
private final class StorageSyncFixture {
    let h: Harness
    var writes: [UInt32] = []
    let high: UInt32 = 100

    /// `services` and `date` stand in for the scheduler state and wall clock that a relaunch finds. `locked` launches
    /// with protected data unavailable, so no storage-freeing coordinator is installed until unlock.
    init(root: URL? = nil, work: any ArchiveWork = ImmediateWork(), services: AutomationSpy? = nil, date: Date? = nil,
         policy: any KeeperFilePolicy = TestFilePolicy(), locked: Bool = false,
         afterJournalWrite: ((SyncJournal) -> Void)? = nil, cold: Bool = false,
         revokePermit: (@MainActor () throws -> Void)? = nil) throws {
        h = try Harness(root: root, policy: policy, work: work, services: services ?? AutomationSpy(),
                        afterJournalWrite: afterJournalWrite, cold: cold, revokePermit: revokePermit)
        if let date { h.clock.date = date }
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
        h.engine.setProtectedDataAvailable(!locked)
        h.engine.launch()
    }

    func until(_ message: String, _ predicate: () -> Bool) async throws {
        // Generous: it only matters when the test fails, and a loaded machine can be slow.
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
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
    func testClockTrafficKeepsTheHoldAndACleanRecoveryCanVerifyTheSameFiles() async throws {
        let f = try StorageSyncFixture()
        let h = f.h
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let frames = Dictionary(uniqueKeysWithValues: (UInt32(1)...65).map { ($0, realPage($0, session: 3)) })
        h.radio.replyToClock = false
        h.engine.syncNow()
        f.connect()
        f.reply(oldest: 1, newest: 65)
        XCTAssertEqual(h.radio.clocks.count, 1)
        h.radio.send(.payload(status(oldest: 1, newest: 65, request: nil)))
        h.scheduler.fire()
        XCTAssertEqual(h.engine.phase, .receiving)
        deliver(h, Array(1...65), override: frames)
        XCTAssertEqual(h.engine.journal.active?.startConfirmed, true)
        XCTAssertEqual(h.engine.journal.active?.held, true)
        XCTAssertFalse(h.engine.localSpeechDuringReplay)
        h.radio.send(.wrote(.stopBatch))
        f.reply(oldest: 1, newest: 65)
        try await f.until("first STOP") { h.engine.phase == .idle }
        XCTAssertTrue(f.writes.isEmpty)
        XCTAssertEqual(h.engine.lastOutcome?.received, 65)
        XCTAssertNil(h.engine.lastOutcome?.fullWindowStopSession)
        XCTAssertTrue(h.engine.diagnostics.storageFreeing.contains { $0.detail.contains("clock") })
        XCTAssertTrue(h.engine.diagnostics.storageFreeing.contains { $0.detail.contains("never verified") })
        let pending = h.archiveRoot.appending(path: "recovery/pending")
        try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: true)
        let file = pending.appending(path: "\(UUID().uuidString)-.pending-\(UUID().uuidString)")
        try XCTUnwrap(frames[2]).write(to: file)
        h.engine.refreshSummary()
        h.engine.setAutoFreeAfterSync(true)
        XCTAssertEqual(h.engine.interruptedCopies?.matched, 1)
        XCTAssertTrue(h.engine.offerVerificationSync)

        startSync(h, oldest: 1, newest: 66, free: 0, total: 65)
        XCTAssertEqual(h.radio.clocks.count, 1, "Verification must not repeat the failed clock exchange")
        XCTAssertFalse(h.engine.storageNoticeForDisplay?.contains("trial") == true)
        XCTAssertTrue(h.engine.verificationDownloadMessage?.contains("fresh Pendant storage check") == true)
        deliver(h, Array(1...40), override: frames)
        XCTAssertEqual(h.engine.journal.active?.held, false)
        XCTAssertTrue(h.engine.localSpeechDuringReplay)
        let during = KeeperDiagnosticReport.build(engine: h.engine)
        XCTAssertTrue(during.contains("Current download: received=40/65 new=0 replay=40"))
        XCTAssertTrue(during.contains("Interrupted files: local matches=1/1"))
        deliver(h, Array(41...65), override: frames)
        h.radio.send(.wrote(.stopBatch))
        let stop = h.radio.commands.count
        h.radio.send(.payload(status(oldest: 1, newest: 66, request: h.radio.lastRequest, free: 0, total: 65)))
        let pre = try await f.waitForGET(after: stop)
        XCTAssertTrue(f.writes.isEmpty, "A local match and a clean STOP alone cannot free space")
        h.radio.send(.statusWritten(pre))
        h.radio.send(.payload(status(oldest: 1, newest: 66, request: pre, free: 0, total: 65)))
        try await f.until("fresh status and verified first page") { f.writes == [1] }
        h.radio.send(.storageFreeWritten)
        let post = try await f.waitForGET(after: Int(pre))
        h.radio.send(.statusWritten(post))
        h.radio.send(.payload(status(oldest: 2, newest: 66, request: post, free: 1, total: 65)))
        try await f.until("one page confirmed") { h.engine.phase == .idle }
        XCTAssertEqual(f.writes, [1])
        XCTAssertTrue(h.engine.storageNoticeForDisplay?.contains("64 pages remain") == true)
        XCTAssertTrue(h.engine.lastAutoFreeKeptTail)
        XCTAssertFalse(h.engine.offerVerificationSync)
        XCTAssertFalse(h.engine.storageTrialPassed)
        XCTAssertEqual(try Data(contentsOf: file), frames[2])

        // The interrupted file is still here. It must not disable normal clock
        // maintenance indefinitely once verification has released the backlog.
        h.radio.replyToClock = true
        startSync(h, oldest: 2, newest: 67, free: 35, total: 100)
        XCTAssertEqual(h.radio.clocks.count, 2)
        XCTAssertEqual(f.writes, [1])
    }

    func testClockResumesAfterGrowthAndInterruptedSyncAcrossRelaunch() async throws {
        let services = AutomationSpy()
        let f = try StorageSyncFixture(services: services)
        let h = f.h
        defer { try? FileManager.default.removeItem(at: h.root) }
        try h.store.remember(.init(id: device, name: "Synthetic"))
        h.engine.reloadJournal()
        h.engine.setAutoFreeAfterSync(true)
        let frames = Dictionary(uniqueKeysWithValues: (UInt32(1)...65).map { ($0, realPage($0, session: 3)) })
        let saved = try XCTUnwrap(frames[5])
        _ = try XCTUnwrap(h.engine.library).ingest(saved, device: device)
        let pending = h.archiveRoot.appending(path: "recovery/pending")
        try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: true)
        let file = pending.appending(path: "\(UUID().uuidString)-.pending-\(UUID().uuidString)")
        try saved.write(to: file)
        h.engine.refreshSummary()
        startSync(h, oldest: 1, newest: 66, free: 35, total: 100)
        XCTAssertTrue(h.radio.clocks.isEmpty, "Protect the first verification")
        deliver(h, Array(1...65), override: frames)
        h.radio.send(.wrote(.stopBatch))
        let count = h.radio.commands.count
        h.radio.send(.payload(status(oldest: 1, newest: 66, request: h.radio.lastRequest, free: 35, total: 100)))
        let pre = try await f.waitForGET(after: count)
        h.radio.send(.statusWritten(pre))
        // One newly sealed page must be kept in addition to the original 64.
        h.radio.send(.payload(status(oldest: 1, newest: 67, request: pre, free: 34, total: 100)))
        try await f.until("first write") { f.writes == [1] }
        h.radio.send(.storageFreeWritten)
        let post = try await f.waitForGET(after: Int(pre))
        h.radio.send(.statusWritten(post))
        h.radio.send(.payload(status(oldest: 2, newest: 67, request: post, free: 35, total: 100)))
        try await f.until("growth confirmed") { h.engine.phase == .idle }
        XCTAssertEqual(h.engine.lastConfirmedAutoFree?.remaining, 65)
        XCTAssertEqual(h.engine.lastConfirmedAutoFree?.verifiedFiles, 1)
        let receipt = try XCTUnwrap(h.engine.lastConfirmedAutoFree)
        XCTAssertFalse(h.engine.isEarlierSync(receipt.sync))
        XCTAssertFalse(h.engine.lastAutoFreeKeptTail)
        startSync(h, oldest: 2, newest: 67, free: 35, total: 100)
        XCTAssertTrue(h.engine.isEarlierSync(receipt.sync))
        XCTAssertEqual(h.radio.clocks.count, 1)
        h.engine.cancel()
        confirmStop(h)
        try await f.until("cancelled") { h.engine.phase == .idle }
        XCTAssertNotEqual(h.engine.lastOutcome?.id, h.engine.lastConfirmedAutoFree?.sync)
        XCTAssertTrue(h.engine.isEarlierSync(receipt.sync))
        XCTAssertEqual(f.writes, [1])
        h.close()
        services.state = try JSONDecoder().decode(AutoSyncScheduler.State.self, from: JSONEncoder().encode(services.state))
        let next = try Harness(root: h.root, services: services)
        defer { next.close() }
        next.radio.storageWriter = { _ in XCTFail("A clock hint cannot authorize a write") }
        next.engine.setStorageForeground(true)
        next.engine.refreshSummary()
        XCTAssertEqual(next.engine.lastConfirmedAutoFree?.remaining, 65)
        XCTAssertTrue(next.engine.isEarlierSync(receipt.sync))
        startSync(next, oldest: 2, newest: 67, free: 35, total: 100)
        XCTAssertEqual(next.radio.clocks.count, 1)
        XCTAssertEqual(try Data(contentsOf: file), saved)
        XCTAssertEqual(f.writes, [1])
    }

    func testRecentVerifiedBacklogGoesStraightToFreeingWithoutClock() async throws {
        let f = try StorageSyncFixture()
        let h = f.h
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        try await f.initialSync()
        h.engine.setAutoFreeAfterSync(true)
        h.clock.date -= 86_401 - 60
        h.radio.onConnection?(device, .returned)
        f.connect()
        let count = h.radio.clocks.count
        f.reply(oldest: 1)
        XCTAssertTrue(h.engine.isFreeingBacklog)
        XCTAssertEqual(h.radio.clocks.count, count)
        h.engine.cancel()
        try await f.until("backlog exit") { h.engine.phase == .idle }
    }

    func testClockReplyBeforeStartAndLateReplyBeforeConfirmationAllowSubsequentFreeing() async throws {
        for late in [false, true] {
            let f = try StorageSyncFixture()
            let h = f.h
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            try await f.initialSync()
            h.radio.replyToClock = false
            h.radio.startResponse = .held
            h.engine.startStorageTrial()
            f.connect()
            f.reply(oldest: 1)
            XCTAssertEqual(h.radio.clocks.count, 2)
            XCTAssertEqual(h.radio.commands.last, .status)
            XCTAssertTrue(f.writes.isEmpty)
            if late {
                h.scheduler.fire()
                XCTAssertEqual(h.radio.commands.last, .startBatch)
            }
            h.radio.send(.payload(message(6, scalar(1, UInt64(UInt32.max - 1)))))
            XCTAssertEqual(h.radio.commands.last, .startBatch)
            h.radio.respondToStart(.success)
            XCTAssertEqual(h.engine.journal.active?.held, false)
            f.deliverAndStop(oldest: 1)
            XCTAssertTrue(f.writes.isEmpty)
            let pre = try await f.waitForGET(after: h.radio.commands.count)
            h.radio.send(.statusWritten(pre))
            f.reply(oldest: 1)
            try await f.until("trial submission") { f.writes == [32] }
            XCTAssertEqual(h.radio.clocks.count, 2)
            h.radio.send(.storageFreeWritten)
            let post = try await f.waitForGET(after: Int(pre))
            h.radio.send(.statusWritten(post))
            h.radio.startResponse = .success
            f.reply(oldest: 33)
            try await f.until("trial observation") { h.engine.phase == .receiving }
            f.deliverAndStop(oldest: 33)
            try await f.until("qualified") { h.engine.phase == .idle && h.engine.storageTrialPassed }
            XCTAssertEqual(h.radio.clocks.count, 2)
        }
    }

    func testOnlyMatchingStandaloneLateClockReplyBypassesTheEarlyHold() async throws {
        for mixed in [false, true] {
            let work = BufferedWork()
            let f = try StorageSyncFixture(work: work)
            let h = f.h
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            h.radio.replyToClock = false
            h.radio.startResponse = .held
            h.engine.syncNow()
            f.connect()
            f.reply(oldest: 1)
            h.scheduler.fire()
            work.hold = true
            let other = message(6, scalar(1, 123))
            let mixedReply = message(6, scalar(1, UInt64(UInt32.max))) + notification([archivePage(150)])
            h.radio.send(.payload(mixed ? mixedReply : other))
            h.radio.respondToStart(.success)
            XCTAssertEqual(h.engine.journal.active?.held, true)
            h.radio.drop()
            work.drain()
            f.connect()
            XCTAssertEqual(h.radio.commands.last, .stopBatch)
            h.radio.send(.wrote(.stopBatch))
            f.reply(oldest: 1)
            XCTAssertFalse(lockReasons(h).isEmpty)
            XCTAssertTrue(f.writes.isEmpty)
            XCTAssertFalse(h.engine.storageTrialPassed)
        }
    }

    func testManualOptOutWithCoordinatorSkipsReservationEvenOnPreferenceFailure() async throws {
        for failWrite in [false, true] {
            let policy = ThreadRecordingPolicy()
            let f = try StorageSyncFixture(policy: policy)
            let h = f.h
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            try await f.initialSync()
            XCTAssertTrue(h.engine.canStartStorageTrial)
            h.engine.setAutoFreeAfterSync(true)
            h.engine.syncNow()
            f.connect()
            f.reply(oldest: 1)
            XCTAssertTrue(h.engine.canToggleAutoFreeAfterSync)
            policy.failing = failWrite
            h.engine.setAutoFreeAfterSync(false)
            policy.failing = false
            XCTAssertEqual(h.engine.autoFreeAfterSync, failWrite)
            if failWrite {
                XCTAssertTrue(h.engine.storageFreeingNotice?.contains("could not be saved") == true)
                h.engine.setStorageForeground(false)
                h.engine.setProtectedDataAvailable(false)
                XCTAssertEqual(h.engine.phase, .receiving)
            }
            f.deliverAndStop(oldest: 1)
            // Immediate archive work. A reservation would leave us in .freeing.
            XCTAssertEqual(h.engine.phase, .idle)
            XCTAssertEqual(h.engine.lastOutcome?.result, .complete)
            XCTAssertFalse(h.engine.autoFreeWaitingForUnlock)
            XCTAssertTrue(f.writes.isEmpty)
            if failWrite {
                h.engine.setStorageForeground(true)
                h.engine.setProtectedDataAvailable(true)
                XCTAssertFalse(h.engine.autoFreeWaitingForUnlock)
                XCTAssertTrue(f.writes.isEmpty)
                h.close()
                // Inspect the persisted hint before a normal launch wake can consume it.
                let resumed = try Harness(root: h.root, policy: policy)
                defer { resumed.close() }
                XCTAssertTrue(resumed.engine.autoFreeAfterSync)
                XCTAssertFalse(resumed.engine.autoFreeWaitingForUnlock)
            }
        }
    }

    func testStaleOptOutCannotInterfereWithTrialOrPendingReconciliation() async throws {
        let f = try StorageSyncFixture()
        let h = f.h
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        try await f.initialSync()
        h.engine.setAutoFreeAfterSync(true)
        func blocked() {
            XCTAssertTrue(h.engine.isBusy)
            XCTAssertFalse(h.engine.canToggleAutoFreeAfterSync)
            h.engine.setAutoFreeAfterSync(false)
            XCTAssertTrue(h.engine.autoFreeAfterSync)
        }
        h.engine.startStorageTrial()
        f.connect()
        f.reply(oldest: 1)
        blocked()
        f.deliverAndStop(oldest: 1)
        let request = try await f.waitForGET(after: h.radio.commands.count)
        blocked()
        h.radio.send(.statusWritten(request))
        f.reply(oldest: 1)
        try await f.until("pending") { h.engine.storagePending }
        blocked()
        h.radio.drop()
        try await f.until("job finished") { h.engine.canSync || h.engine.phase == .finding }
        if h.engine.phase == .idle {
            h.clock.date += 301
            h.engine.wakeAutomatic(.foreground)
        }
        XCTAssertEqual(h.engine.phase, .finding)
        blocked()
        h.radio.drop()
        try await f.until("check ended") { h.engine.phase == .idle }
    }

    /// Round 4 finding 1: after a START write that throws, the STOP is only cleanup. The correlated OFF finishes no
    /// batch observation and opens no storage-freeing reservation, and nothing delivered while the attempt drains
    /// on the asynchronous archive queue is written: neither a late page nor a malformed fragment, not even as
    /// unverified evidence.
    func testFailedStartOpensNoReservationAndArchivesNothingWhileDraining() async throws {
        for malformed in [false, true] {
            let work = BufferedWork()
            let f = try StorageSyncFixture(work: work)
            defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
            let h = f.h
            try await f.initialSync()
            let archived = h.engine.library?.storageEntries.count
            let starts = h.radio.commands.filter { $0 == .startBatch }.count
            h.radio.failingWrite = .startBatch
            h.engine.syncNow()
            f.connect()
            f.reply(oldest: 101, newest: 110)
            XCTAssertEqual(h.engine.phase, .stopping)
            XCTAssertEqual(h.radio.commands.last, .stopBatch)
            XCTAssertEqual(h.radio.commands.filter { $0 == .startBatch }.count, starts, "the START write threw")
            h.radio.send(.wrote(.stopBatch))
            work.hold = true
            f.reply(oldest: 101, newest: 110)
            XCTAssertNotEqual(h.engine.phase, .freeing, "no reservation after a START that was never written")
            if malformed {
                var fragment = scalar(1, 9)
                fragment.append(scalar(2, 5))
                fragment.append(scalar(3, 2))
                fragment.append(message(4, Data([0xDE, 0xAD, 0xBE, 0xEF])))
                h.radio.notify(fragment)
            } else {
                let packet = Data([0xb8]) + Data(repeating: 105, count: 39)
                let audio = message(3, scalar(1, 0) + message(2, message(4, packet) + scalar(11, 1)))
                let late = scalar(2, 3) + scalar(4, 105) + scalar(5, 105) + message(6, scalar(1, 1_750_000_000_000) + audio)
                h.radio.send(.payload(notification([late])))
            }
            work.drain()
            try await f.until("idle after the failed START") { h.engine.phase == .idle }
            work.drain()
            let name = "malformed: \(malformed)"
            XCTAssertEqual(h.engine.library?.storageEntries.count, archived, name)
            for folder in ["unverified", "evidence-inventory/unverified"] {
                let path = h.archiveRoot.appending(path: folder).path
                XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [], [], "\(name): \(folder)")
            }
            XCTAssertTrue(f.writes.isEmpty, name)
            if !malformed { XCTAssertNil(h.engine.journal.active) }
        }
    }

    // MARK: Follow-up: one persistence predicate, true only after the Pendant acknowledged START

    private func archivePage(_ index: UInt32, fill: UInt8? = nil) -> Data {
        let packet = Data([0xb8]) + Data(repeating: fill ?? UInt8(truncatingIfNeeded: index), count: 39)
        let audio = message(3, scalar(1, 0) + message(2, message(4, packet) + scalar(11, 1)))
        return scalar(2, 3) + scalar(4, UInt64(index)) + scalar(5, UInt64(index)) + message(6, scalar(1, 1_750_000_000_000) + audio)
    }

    private func malformedFragment(_ last: UInt8 = 0xEF) -> Data {
        var fragment = scalar(1, 9)
        fragment.append(scalar(2, 5))
        fragment.append(scalar(3, 2))
        fragment.append(message(4, Data([0xDE, 0xAD, 0xBE, last])))
        return fragment
    }

    private func fragment(_ group: UInt64, _ sequence: UInt64, _ count: UInt64, _ payload: Data) -> Data {
        var packet = scalar(1, group)
        packet.append(scalar(2, sequence))
        packet.append(scalar(3, count))
        packet.append(message(4, payload))
        return packet
    }

    // MARK: PR #30 re-review

    /// Re-review finding 1 (Codex's first probe): a conflicting copy of page 1 whose first fragment arrives before
    /// START and whose last arrives after it. The unfinished message is dropped at START and reported as a storage
    /// anomaly: no storage-free command, no trial pass, and the reason is recorded.
    func testUnfinishedConflictSplitAcrossStartDisqualifiesTheBatch() async throws {
        let f = try StorageSyncFixture()
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        try await f.initialSync()
        let archived = h.engine.library?.storageEntries.count
        h.engine.startStorageTrial()
        f.connect()
        let different = notification([archivePage(1, fill: 0xEE)])
        h.radio.notify(fragment(901, 0, 2, Data(different.dropLast())))
        f.reply(oldest: 1)
        XCTAssertEqual(h.radio.commands.last, .startBatch)
        XCTAssertEqual(h.radio.droppedPartials.map(\.index), [901])
        h.radio.respondToStart(.success)
        h.radio.notify(fragment(901, 1, 2, Data(different.suffix(1))))
        f.deliverAndStop(oldest: 1)
        let base = h.radio.commands.count
        try await f.until("decision") { h.engine.phase == .idle || h.radio.commands.count > base }
        if h.engine.phase != .idle { // A storage check would mean the batch was used; answer it so a write would show.
            h.radio.send(.statusWritten(h.radio.lastRequest))
            f.reply(oldest: 1)
            try await f.until("write decision") { h.engine.phase == .idle || !f.writes.isEmpty }
        }
        XCTAssertTrue(f.writes.isEmpty, "no storage-free command over a dropped, unexamined page")
        XCTAssertFalse(h.engine.storageTrialPassed)
        XCTAssertEqual(h.engine.library?.storageEntries.count, archived, "the dropped bytes cover nothing")
        assertLocked(h, "dropped unexamined at this batch's START")
    }

    /// Re-review finding 1 (Codex's second probe): a redelivery of page 5, already covered by the trial's write
    /// through 32, split across the follow-up observation's START. Dropped at that START, it locks storage freeing, so
    /// the trial does not pass and no further storage-free command is sent.
    func testUnfinishedRedeliverySplitAcrossFollowUpStartFailsTheTrial() async throws {
        let f = try StorageSyncFixture()
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        try await f.initialSync()
        let pre = try await f.reachPrewrite(oldest: 1, trial: true)
        h.radio.send(.statusWritten(pre))
        f.reply(oldest: 1)
        try await f.until("trial submission") { f.writes == [32] }
        h.radio.send(.storageFreeWritten)
        let post = try await f.waitForGET(after: Int(pre))
        h.radio.send(.statusWritten(post))
        let unexpected = notification([archivePage(5)])
        h.radio.notify(fragment(902, 0, 2, Data(unexpected.dropLast())))
        f.reply(oldest: 33)
        try await f.until("follow-up observation") { h.engine.phase == .receiving }
        XCTAssertEqual(h.radio.droppedPartials.last?.index, 902)
        h.radio.respondToStart(.success)
        h.radio.notify(fragment(902, 1, 2, Data(unexpected.suffix(1))))
        f.deliverAndStop(oldest: 33)
        try await f.until("trial conclusion") { h.engine.phase == .idle }
        XCTAssertFalse(h.engine.storageTrialPassed, "a dropped redelivery across the follow-up START fails the trial")
        XCTAssertEqual(f.writes, [32])
        assertLocked(h, "dropped unexamined at this batch's START")
    }

    // MARK: PR #30 third review: no unfinished message at any storage-freeing decision

    /// Third review, finding 1 (Codex's first probe): a conflicting page 1 begun after START was submitted, while its
    /// response was pending, is still open at OFF. The stop status reports it as a storage anomaly, accepts no
    /// observation and opens no reservation, so no storage-free command is sent.
    func testUnfinishedMessageAtStopStatusDisqualifiesTheBatch() async throws {
        let f = try StorageSyncFixture()
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        try await f.initialSync()
        h.radio.startResponse = .held
        h.engine.startStorageTrial()
        f.connect()
        f.reply(oldest: 1)
        XCTAssertEqual(h.radio.droppedPartials, [], "nothing was open at START")
        let data = notification([archivePage(1, fill: 0xEE)])
        h.radio.notify(fragment(901, 0, 2, Data(data.dropLast())))
        h.radio.respondToStart(.success)
        f.deliverAndStop(oldest: 1)
        let before = h.radio.commands.count
        try await f.until("reservation or idle") { h.engine.phase == .idle || h.radio.commands.count > before }
        if h.engine.phase != .idle {
            h.radio.send(.statusWritten(h.radio.lastRequest))
            f.reply(oldest: 1)
            try await f.until("decision") { h.engine.phase == .idle || !f.writes.isEmpty }
        }
        XCTAssertTrue(f.writes.isEmpty, "no storage-free command while a message is unfinished")
        XCTAssertFalse(h.engine.storageTrialPassed)
        assertLocked(h, "still open at the stop status")
    }

    /// Third review, finding 1 (Codex's second probe): in the follow-up observation, a partial redelivery of page 5,
    /// begun while START's response was pending, survives OFF. It locks storage freeing, so the trial does not pass.
    func testUnfinishedRedeliveryAtFollowUpOffFailsTheTrial() async throws {
        let f = try StorageSyncFixture()
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        try await reachHeldFollowUp(f)
        let data = notification([archivePage(5)])
        h.radio.notify(fragment(902, 0, 2, Data(data.dropLast())))
        h.radio.respondToStart(.success)
        f.deliverAndStop(oldest: 33)
        try await f.until("trial conclusion") { h.engine.phase == .idle }
        XCTAssertFalse(h.engine.storageTrialPassed)
        XCTAssertEqual(f.writes, [32])
        assertLocked(h, "still open at the stop status")
    }

    /// Third review, finding 1 (Codex's third probe): a partial first received after OFF, while the storage check
    /// before the write runs. The final check, made with the fresh status before Core saves any intent, refuses it
    /// and leaves nothing pending.
    func testUnfinishedMessageBeforeTheStorageFreeWriteSendsNothing() async throws {
        let f = try StorageSyncFixture()
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        try await f.initialSync()
        let pre = try await f.reachPrewrite(oldest: 1, trial: true)
        let data = notification([archivePage(1, fill: 0xEE)])
        h.radio.notify(fragment(903, 0, 2, Data(data.dropLast())))
        h.radio.send(.statusWritten(pre))
        f.reply(oldest: 1)
        try await f.until("decision") { h.engine.phase == .idle || !f.writes.isEmpty }
        XCTAssertTrue(f.writes.isEmpty, "no storage-free command while a message is unfinished")
        XCTAssertFalse(h.engine.storageTrialPassed)
        assertLocked(h, "still open at the storage-free write")
        XCTAssertFalse(h.engine.storagePending)
    }

    /// Third review, finding 1: a partial that arrives after the follow-up observation's OFF, while its results are
    /// still being saved, is caught just before the observation would pass the trial.
    func testUnfinishedMessageBeforeTheFollowUpPassesFailsTheTrial() async throws {
        let work = BufferedWork()
        let f = try StorageSyncFixture(work: work)
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        try await reachHeldFollowUp(f)
        h.radio.respondToStart(.success)
        h.radio.send(.payload(notification((33...f.high).map { archivePage($0) })))
        XCTAssertEqual(h.engine.phase, .stopping)
        h.radio.send(.wrote(.stopBatch))
        work.hold = true
        f.reply(oldest: 33)
        XCTAssertEqual(h.engine.phase, .freeing, "the stopped observation was accepted")
        let data = notification([archivePage(5)])
        h.radio.notify(fragment(904, 0, 2, Data(data.dropLast())))
        try await f.until("trial conclusion") { work.drain(); return h.engine.phase == .idle }
        XCTAssertFalse(h.engine.storageTrialPassed)
        XCTAssertEqual(f.writes, [32])
        assertLocked(h, "unfinished message")
    }

    /// Third review, Codex 2 and Gemini 2: the notification that crosses the early-traffic limit is consumed by the
    /// overflow. Its error or message is never delivered, so the overflow's STOP runs to OFF: no disconnect before
    /// OFF, no cleanup reconnect and no diagnostics entry. Crossing notifications: a
    /// malformed fragment; a valid page; (a) a valid fragment of a 65th open group, which the reassembler refuses only
    /// because 64 groups are still open; and (c) a completed reply with no status, which would be logged as an
    /// unexamined reply. Storage freeing locks in every case: the overflow drops the held traffic, any open groups and
    /// the crossing notification unexamined.
    func testNotificationCrossingTheLimitIsConsumedAndTheStopCompletes() async throws {
        let limit = SyncEngine.earlyTrafficLimit.notifications
        for crossing in ["malformed fragment", "valid page", "65th open group", "reply without status"] {
            let f = try StorageSyncFixture()
            defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
            let h = f.h
            let name = crossing
            h.radio.startResponse = .held
            h.engine.syncNow()
            f.connect()
            f.reply(oldest: 1, newest: 10)
            let lookups = h.radio.lookups.count
            let rejections = h.engine.diagnostics.statusRejections.count
            let open = crossing == "65th open group" ? 64 : 0
            for _ in 0..<(limit - open) { h.radio.notify(fragment(900, 0, 1, Data())) } // Each completes at once.
            for group in 0..<UInt64(open) { h.radio.notify(fragment(1000 + group, 0, 2, Data([1]))) }
            XCTAssertEqual(h.engine.phase, .receiving, name)
            XCTAssertEqual(h.radio.unfinishedMessages.count, open, name)
            switch crossing {
            case "malformed fragment": h.radio.notify(malformedFragment())
            case "valid page": h.radio.notify(fragment(905, 0, 1, notification([archivePage(1)])))
            case "65th open group": h.radio.notify(fragment(2000, 0, 2, Data([1])))
            default: h.radio.notify(fragment(906, 0, 1, message(7, scalar(1, 80))))
            }
            XCTAssertEqual(h.engine.phase, .stopping, "\(name): the overflow's STOP is not interrupted")
            XCTAssertEqual(h.radio.commands.last, .stopBatch, name)
            XCTAssertEqual(h.radio.cancellations, 0, "\(name): no disconnect before OFF")
            assertOverflowLock(h, name)
            XCTAssertEqual(h.radio.unfinishedMessages.count, 0, "\(name): the overflow cleared the partial messages")
            h.radio.respondToStart(.success)
            h.radio.send(.wrote(.stopBatch))
            f.reply(oldest: 1, newest: 10)
            try await f.until("\(name): idle after OFF") { h.engine.phase == .idle }
            XCTAssertNil(h.engine.journal.active, "\(name): the STOP completed")
            XCTAssertEqual(h.radio.lookups.count, lookups, "\(name): no cleanup reconnect")
            assertOverflowLock(h, name)
            XCTAssertEqual(h.engine.diagnostics.statusRejections.count, rejections, "\(name): nothing logged")
            XCTAssertEqual(h.engine.library?.storageEntries.count, 0, name)
            XCTAssertEqual(evidence(h), [], name)
            XCTAssertTrue(h.engine.lastOutcome?.note.contains("more than Keeper holds") == true, name)
        }
    }

    /// Core writes one review record per lock. The notice shows only the latest; an open message is reported again
    /// when the attempt ends and drops it.
    private func lockReasons(_ h: Harness) -> [String] {
        let folder = h.archiveRoot.appending(path: "storage-freeing")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { $0.hasPrefix("review-") }.compactMap { name in
            (try? Data(contentsOf: folder.appending(path: name))).flatMap { try? JSONDecoder().decode(String.self, from: $0) }
        }
    }

    private func assertLocked(_ h: Harness, _ reason: String, _ name: String = "", line: UInt = #line) {
        let reasons = lockReasons(h)
        XCTAssertTrue(reasons.contains { $0.contains(reason) }, "\(name) locked for \(reason): \(reasons)", line: line)
    }

    private func assertOverflowLock(_ h: Harness, _ name: String, line: UInt = #line) {
        assertLocked(h, "crossing notification dropped at the early-traffic limit", name, line: line)
    }

    /// Third review, Gemini 3: an unconfirmed batch stopped with 64 groups still open. The STOP drops them, so the OFF
    /// status, itself a new message group, is reassembled and confirms the stop. Dropped unexamined, they lock
    /// storage freeing.
    func testStoppingAnUnconfirmedBatchClearsOpenGroupsSoOffIsRead() async throws {
        let f = try StorageSyncFixture()
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        h.radio.startResponse = .held
        h.engine.syncNow()
        f.connect()
        f.reply(oldest: 1, newest: 10)
        for group in 0..<UInt64(64) { h.radio.notify(fragment(1000 + group, 0, 2, Data([1]))) }
        XCTAssertEqual(h.radio.unfinishedMessages.count, 64)
        h.radio.respondToStart(.failure)
        XCTAssertEqual(h.engine.phase, .stopping)
        XCTAssertEqual(h.radio.unfinishedMessages.count, 0, "the STOP of an unconfirmed batch drops them")
        h.radio.send(.wrote(.stopBatch))
        let request = UInt32(h.radio.commands.count)
        h.radio.notify(fragment(3000, 0, 1, status(oldest: 1, newest: 10, request: request)))
        try await f.until("idle after OFF") { h.engine.phase == .idle }
        XCTAssertNil(h.engine.journal.active, "the STOP was confirmed")
        assertLocked(h, "64 unfinished message(s)")
        XCTAssertEqual(evidence(h), [])
    }

    /// Third review, Gemini 1: a dropped partial never silences storage-freeing anomalies. A qualified recorder; an
    /// unfinished fragment before START; then, in the confirmed batch, a redelivery of page 5, below the window and
    /// byte for byte the archived copy. The dropped fragment is itself an anomaly: storage freeing locks, and the next
    /// clean sync sends no storage-free command.
    func testDroppedPartialNeverSilencesAnAnomalyInTheConfirmedBatch() async throws {
        let f = try StorageSyncFixture()
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        try await f.passFirstTrial()
        h.engine.setAutomaticStorageFreeing(true)
        h.clock.date += 601
        h.engine.syncNow()
        f.connect()
        h.radio.notify(fragment(906, 0, 2, Data([1])))
        f.reply(oldest: 33)
        XCTAssertEqual(h.radio.droppedPartials.last?.index, 906)
        h.radio.send(.payload(notification([archivePage(5)]))) // Identical bytes, below 33.
        f.deliverAndStop(oldest: 33)
        try await f.until("idle") { h.engine.phase == .idle }
        XCTAssertFalse(h.engine.storageTrialPassed, "the anomaly locked storage freeing and cleared qualification")
        assertLocked(h, "dropped unexamined at this batch's START")
        h.clock.date += 601
        h.engine.syncNow()
        f.connect()
        f.reply(oldest: 33)
        let before = h.radio.commands.count
        f.deliverAndStop(oldest: 33)
        try await f.until("next sync") { h.engine.phase == .idle || h.radio.commands.count > before + 1 }
        if h.engine.phase != .idle {
            h.radio.send(.statusWritten(h.radio.lastRequest))
            f.reply(oldest: 33)
            try await f.until("write decision") { h.engine.phase == .idle || f.writes.count > 1 }
        }
        XCTAssertEqual(f.writes, [32], "no storage-free command after the lock")
    }

    // MARK: PR #30 fourth review: every unresolved fragment locks storage freeing

    /// The next automatic sync after a lock: a clean window that a qualified recorder would free from. Answers a
    /// storage check if one starts, so a storage-free command would show in `writes`.
    private func nextAutomaticDecision(_ f: StorageSyncFixture, oldest: UInt32 = 33) async throws {
        let h = f.h
        h.clock.date += 601
        h.engine.syncNow()
        f.connect()
        f.reply(oldest: oldest)
        f.deliverAndStop(oldest: oldest)
        let before = h.radio.commands.count
        try await f.until("next sync") { h.engine.phase == .idle || h.radio.commands.count > before }
        if h.engine.phase != .idle {
            let writes = f.writes.count
            h.radio.send(.statusWritten(h.radio.lastRequest))
            f.reply(oldest: oldest)
            try await f.until("next write decision") { h.engine.phase == .idle || f.writes.count > writes }
        }
    }

    private func qualifiedAutomatic() async throws -> StorageSyncFixture {
        let f = try StorageSyncFixture()
        try await f.passFirstTrial()
        f.h.engine.setAutomaticStorageFreeing(true)
        XCTAssertTrue(f.h.engine.storageTrialPassed)
        return f
    }

    /// Fourth review, Codex 1 (in-window probe): an unfinished envelope whose first storage buffer is a whole page 33,
    /// in the window and differing from the archived copy, and whose next field is cut off. Nothing in it is parsed:
    /// still open at OFF, it is a storage anomaly. Storage freeing locks, and the next clean sync sends nothing.
    func testWholeConflictingPageInAnUnfinishedEnvelopeLocks() async throws {
        let f = try await qualifiedAutomatic()
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        h.clock.date += 601
        h.engine.syncNow()
        f.connect()
        f.reply(oldest: 33)
        let page = archivePage(33, fill: 0xEE)
        XCTAssertNotEqual(page, archivePage(33))
        let prefix = notification([page]) + Data([0x12])
        XCTAssertEqual(FlashPage.storageBufferPrefix(in: prefix).buffers, [page], "the whole conflicting page is inside")
        h.radio.notify(fragment(804, 0, 2, prefix))
        f.deliverAndStop(oldest: 33)
        try await f.until("idle") { h.engine.phase == .idle }
        XCTAssertFalse(h.engine.storageTrialPassed, "locked until a new trial")
        assertLocked(h, "still open at the stop status")
        try await nextAutomaticDecision(f)
        XCTAssertEqual(f.writes, [32], "no storage-free command after the lock")
    }

    /// Fourth review, Codex 2 (outside-at-OFF probe), and Gemini's locked-device variant: an earlier disqualification
    /// (a fragment dropped at START), or freeing being unavailable because the iPhone locked, never skips the check at
    /// OFF. A page-5 group still open there locks storage freeing; the next clean sync sends nothing.
    func testOpenGroupAtOffLocksAfterAnEarlierDisqualificationOrWhileLocked() async throws {
        for variant in ["dropped at START", "iPhone locked"] {
            let f = try await qualifiedAutomatic()
            defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
            let h = f.h
            h.clock.date += 601
            h.engine.syncNow()
            f.connect()
            if variant == "dropped at START" { h.radio.notify(fragment(801, 0, 2, Data([1]))) }
            f.reply(oldest: 33)
            h.radio.notify(fragment(802, 0, 2, Data(notification([archivePage(5)]).dropLast())))
            XCTAssertEqual(h.radio.unfinishedMessages.count, 1, variant)
            let pages = (33...f.high).map { archivePage($0) }
            h.radio.send(.payload(notification(pages)))
            XCTAssertEqual(h.engine.phase, .stopping, variant)
            h.radio.send(.wrote(.stopBatch))
            if variant == "iPhone locked" { h.engine.setProtectedDataAvailable(false) }
            f.reply(oldest: 33)
            try await f.until("\(variant): idle") { h.engine.phase == .idle }
            XCTAssertFalse(h.engine.storageTrialPassed, "\(variant): locked until a new trial")
            if variant == "iPhone locked" {
                // While locked, Class A storage-freeing writes are deferred to the Class C journal (never EPERM),
                // then recorded into StorageFreeingCoordinator immediately on unlock.
                XCTAssertTrue(h.engine.journal.storageLockPending?.contains("still open at the stop status") == true, variant)
                h.engine.setProtectedDataAvailable(true)
                try await f.until("iPhone locked: deferred lock recorded on unlock") {
                    !h.engine.journal.storageLockIsPending
                }
                if h.engine.phase != .idle {
                    h.engine.cancel()
                    try await f.until("iPhone locked: unlock wake stopped") { h.engine.phase == .idle }
                }
            }
            assertLocked(h, "still open at the stop status", variant)
            try await nextAutomaticDecision(f)
            XCTAssertEqual(f.writes, [32], "\(variant): no storage-free command after the lock")
        }
    }

    /// Fourth review, Codex 5 (pre-write probe): a qualified recorder's automatic write is refused because a message
    /// opened after OFF. The final check runs with the fresh status before any intent is saved: nothing is sent,
    /// nothing is left pending, and the next sync does not start a reconciliation.
    func testRefusedWriteLeavesNoPendingIntent() async throws {
        let f = try await qualifiedAutomatic()
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        h.clock.date += 601
        let pre = try await f.reachPrewrite(oldest: 33, trial: false)
        h.radio.notify(fragment(805, 0, 2, Data(notification([archivePage(33)]).dropLast())))
        h.radio.send(.statusWritten(pre))
        f.reply(oldest: 33)
        try await f.until("refusal") { h.engine.phase == .idle }
        XCTAssertEqual(f.writes, [32], "no storage-free command")
        XCTAssertFalse(h.engine.storagePending, "no intent was saved for a write that was never sent")
        XCTAssertFalse(h.engine.storageTrialPassed, "locked until a new trial")
        assertLocked(h, "still open at the storage-free write")
        h.clock.date += 601
        h.engine.syncNow()
        f.connect()
        XCTAssertEqual(h.engine.phase, .checkingStatus, "an ordinary sync, not a reconciliation")
    }

    /// Fourth review, Codex 3 (first probe): a page-5 message opens after the follow-up observation was handed back to
    /// Core, before Core commits the trial's qualification. Core's commit runs the check in the same step, so the
    /// trial does not pass.
    func testMessageOpenedAfterTheObservationReturnsFailsTheTrial() async throws {
        let f = try StorageSyncFixture()
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        try await reachHeldFollowUp(f)
        h.radio.respondToStart(.success)
        f.deliverAndStop(oldest: 33)
        XCTAssertEqual(h.engine.phase, .freeing, "the observation was finished and handed back")
        XCTAssertFalse(h.engine.storageTrialPassed)
        h.radio.notify(fragment(803, 0, 2, Data(notification([archivePage(5)]).dropLast())))
        try await f.until("end of trial") { h.engine.phase == .idle }
        XCTAssertFalse(h.engine.storageTrialPassed)
        XCTAssertEqual(f.writes, [32])
        assertLocked(h, "still open at the trial pass")
    }

    /// Fourth review, Codex 3 (second probe) and Gemini 3: an automatic write with a page-5 message open at its
    /// confirmed post-write status. Core's commit refuses in the same step: the write is not recorded as confirmed,
    /// storage freeing locks, and the next clean sync sends nothing.
    func testOpenMessageAtTheConfirmedPostWriteStatusRecordsNoConfirmation() async throws {
        let f = try await qualifiedAutomatic()
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        h.clock.date += 601
        let pre = try await f.reachPrewrite(oldest: 33, trial: false)
        h.radio.send(.statusWritten(pre))
        f.reply(oldest: 33)
        try await f.until("automatic submission") { f.writes == [32, 36] }
        h.radio.send(.storageFreeWritten)
        let post = try await f.waitForGET(after: Int(pre))
        h.radio.send(.statusWritten(post))
        h.radio.notify(fragment(810, 0, 2, Data(notification([archivePage(5)]).dropLast())))
        f.reply(oldest: 37)
        try await f.until("settled") { h.engine.phase == .idle }
        XCTAssertFalse(h.engine.storageTrialPassed, "locked until a new trial")
        XCTAssertFalse(h.engine.storagePending, "the write settled, unconfirmed")
        assertLocked(h, "still open at the confirmed storage-free write")
        try await nextAutomaticDecision(f, oldest: 37)
        XCTAssertEqual(f.writes, [32, 36])
    }

    /// Fourth review, Codex 4 (implicit-zero probe): a cut-off envelope whose whole first buffer is page 0 with its
    /// default index omitted. Nothing is parsed, so nothing can be missed: still open at OFF, it locks.
    func testImplicitPageZeroInAnUnfinishedEnvelopeLocks() async throws {
        let f = try await qualifiedAutomatic()
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        h.clock.date += 601
        h.engine.syncNow()
        f.connect()
        f.reply(oldest: 33)
        let explicit = archivePage(0)
        var zero = explicit
        zero.removeSubrange(try XCTUnwrap(explicit.range(of: scalar(5, 0))))
        XCTAssertEqual(try FlashPage.trialIndex(of: zero), 0)
        h.radio.notify(fragment(811, 0, 2, notification([zero]) + Data([0x12])))
        f.deliverAndStop(oldest: 33)
        try await f.until("idle") { h.engine.phase == .idle }
        XCTAssertFalse(h.engine.storageTrialPassed)
        try await nextAutomaticDecision(f)
        XCTAssertEqual(f.writes, [32])
    }

    /// Fourth review, Gemini 3: the `.freeing` interval with no storage-free plan (automatic freeing off). A message
    /// opened while Core checks the batch is still open when the attempt ends; it is reported and locks storage
    /// freeing, as an unexpected delivery after STOP does.
    func testMessageOpenWhenAFreeingIntervalWithoutAPlanEndsLocks() async throws {
        let f = try await qualifiedAutomatic()
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        h.engine.setAutomaticStorageFreeing(false)
        h.clock.date += 601
        h.engine.syncNow()
        f.connect()
        f.reply(oldest: 33)
        f.deliverAndStop(oldest: 33)
        XCTAssertEqual(h.engine.phase, .freeing)
        h.radio.notify(fragment(812, 0, 2, Data([1])))
        try await f.until("idle") { h.engine.phase == .idle }
        XCTAssertEqual(f.writes, [32])
        XCTAssertFalse(h.engine.storageTrialPassed, "locked until a new trial")
        assertLocked(h, "dropped when the attempt ended")
        XCTAssertEqual(h.radio.unfinishedMessages, [])
    }

    /// Fourth review: a message open when the link closes is not lost with the reassembler. The radio keeps it until
    /// the engine is told, and the attempt's end reports it.
    func testMessageOpenWhenTheLinkDropsLocks() async throws {
        let f = try await qualifiedAutomatic()
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        h.clock.date += 601
        h.engine.syncNow()
        f.connect()
        f.reply(oldest: 33)
        h.radio.notify(fragment(813, 0, 2, Data([1])))
        h.radio.drop()
        try await f.until("idle or reconnecting") { h.engine.phase != .receiving }
        XCTAssertFalse(h.engine.storageTrialPassed, "locked until a new trial")
        assertLocked(h, "dropped when the attempt ended")
        XCTAssertEqual(h.radio.unfinishedMessages, [])
    }

    /// Fifth review, Codex blocker and Gemini 1: early traffic a batch abandons before START is confirmed was never
    /// examined. A conflicting page 33 the reassembler dropped itself on a conflicting duplicate piece (its error held),
    /// a malformed fragment, and a conflicting page 33 held complete, each followed by a START write error, the owner's
    /// stop or a disconnect. Every case locks storage freeing, nothing is kept, and the next clean sync sends no
    /// storage-free command.
    func testUnexaminedEarlyTrafficAbandonedBeforeStartIsConfirmedLocks() async throws {
        for traffic in ["group dropped by the reassembler", "malformed fragment", "page held complete"] {
            for exit in ["START write error", "cancel", "disconnect"] {
                let name = "\(traffic), \(exit)"
                let f = try await qualifiedAutomatic()
                defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
                let h = f.h
                h.clock.date += 601
                let archived = h.engine.library?.storageEntries.count
                h.radio.startResponse = .held
                h.engine.syncNow()
                f.connect()
                f.reply(oldest: 33)
                let conflicting = notification([archivePage(33, fill: 0xEE)])
                switch traffic {
                case "page held complete":
                    h.radio.notify(fragment(848, 0, 1, conflicting))
                case "malformed fragment":
                    h.radio.notify(malformedFragment())
                default:
                    h.radio.notify(fragment(848, 0, 2, conflicting + Data([0x12])))
                    h.radio.notify(fragment(848, 0, 2, Data([1]))) // A different piece 0: the group is dropped.
                    XCTAssertEqual(h.radio.unfinishedMessages, [], "\(name): the reassembler dropped the group itself")
                }
                XCTAssertEqual(h.engine.phase, .receiving, name)
                switch exit {
                case "START write error":
                    h.radio.respondToStart(.failure)
                    h.radio.send(.wrote(.stopBatch))
                    f.reply(oldest: 33)
                case "cancel":
                    h.engine.cancel()
                    h.radio.send(.wrote(.stopBatch))
                    f.reply(oldest: 33)
                default:
                    h.radio.drop()
                }
                if exit != "disconnect" { try await f.until("\(name): idle") { h.engine.phase == .idle } }
                h.radio.startResponse = .success
                XCTAssertFalse(h.engine.storageTrialPassed, "\(name): locked until a new trial")
                XCTAssertFalse(lockReasons(h).isEmpty, "\(name): locked")
                XCTAssertEqual(evidence(h), [], "\(name): nothing from the unconfirmed batch is kept")
                XCTAssertEqual(h.engine.library?.storageEntries.count, archived, "\(name): nothing archived")
                if exit != "disconnect" {
                    try await nextAutomaticDecision(f)
                    XCTAssertEqual(f.writes, [32], "\(name): no storage-free command after the lock")
                }
            }
        }
    }

    /// Fifth review: held items a replay leaves behind are reported. The held pages complete the window, the STOP write
    /// then fails and ends the attempt, and the trailing held page is never examined. Storage freeing locks.
    func testHeldItemsLeftUnreplayedLock() async throws {
        let f = try await qualifiedAutomatic()
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        h.clock.date += 601
        h.radio.startResponse = .held
        h.engine.syncNow()
        f.connect()
        f.reply(oldest: 33)
        h.radio.send(.payload(notification((33...f.high).map { archivePage($0) })))
        h.radio.send(.payload(notification([archivePage(33, fill: 0xEE)])))
        XCTAssertEqual(h.engine.phase, .receiving)
        h.radio.failingWrite = .stopBatch
        h.radio.respondToStart(.success)
        XCTAssertNotEqual(h.engine.phase, .receiving)
        XCTAssertNotEqual(h.engine.phase, .stopping, "the failed STOP write ended the attempt")
        XCTAssertFalse(h.engine.storageTrialPassed, "locked until a new trial")
        assertLocked(h, "1 held message(s) or fragment error(s)")
    }

    /// Sixth review, Codex 1 and Gemini 1: a START that was submitted but never confirmed locks storage freeing,
    /// whatever the buffers held. In the late variant a conflicting page 33 arrives in two fragments during `.stopping`,
    /// completes normally and is discarded, so nothing is held or open at OFF. OFF still completes normally, and the
    /// next clean sync sends no storage-free command.
    func testUnconfirmedStartLocksWhateverTheBuffersHeld() async throws {
        for traffic in ["nothing", "late conflicting page"] {
            for exit in ["cancel", "START write error", "background expiry", "timeout", "disconnect"] {
                let name = "\(traffic), \(exit)"
                let f = try await qualifiedAutomatic()
                defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
                let h = f.h
                h.clock.date += 601
                h.radio.startResponse = .held
                h.engine.syncNow()
                f.connect()
                f.reply(oldest: 33)
                XCTAssertEqual(h.engine.phase, .receiving, name)
                switch exit {
                case "cancel": h.engine.cancel()
                case "START write error": h.radio.respondToStart(.failure)
                case "background expiry": h.engine.backgroundTimeExpiring()
                case "timeout": h.scheduler.fire() // The first-page timeout armed at START.
                default: h.radio.drop()
                }
                if exit != "disconnect" {
                    XCTAssertEqual(h.engine.phase, .stopping, name)
                    if traffic != "nothing" {
                        let variant = notification([archivePage(33, fill: 0xEE)])
                        let half = variant.count / 2
                        h.radio.notify(fragment(848, 0, 2, Data(variant.prefix(half))))
                        h.radio.notify(fragment(848, 1, 2, Data(variant.dropFirst(half))))
                    }
                    XCTAssertEqual(h.radio.unfinishedMessages, [], "\(name): nothing open")
                    h.radio.send(.wrote(.stopBatch))
                    f.reply(oldest: 33)
                    try await f.until("\(name): idle") { h.engine.phase == .idle }
                }
                h.radio.startResponse = .success
                XCTAssertFalse(h.engine.storageTrialPassed, "\(name): locked until a new trial")
                assertLocked(h, "START never confirmed", name)
                XCTAssertEqual(evidence(h), [], "\(name): nothing from the unconfirmed batch is kept")
                if exit != "disconnect" {
                    try await nextAutomaticDecision(f)
                    XCTAssertEqual(f.writes, [32], "\(name): no storage-free command after the lock")
                }
            }
        }
    }

    /// Sixth review, Gemini detail 1: a matching stop status that does not confirm OFF is reported for an unconfirmed
    /// batch too. It persists no radio bytes, and the STOP still finishes to OFF.
    func testInvalidMatchingStopStatusOfAnUnconfirmedBatchLocks() async throws {
        let f = try await qualifiedAutomatic()
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        h.clock.date += 601
        h.radio.startResponse = .held
        h.engine.syncNow()
        f.connect()
        f.reply(oldest: 33)
        h.engine.cancel()
        XCTAssertEqual(h.engine.phase, .stopping)
        h.radio.send(.wrote(.stopBatch))
        let request = UInt32(h.radio.commands.count)
        h.radio.send(.payload(status(oldest: 33, newest: f.high, request: request, mode: 1)))
        XCTAssertEqual(h.engine.phase, .stopping, "still ON: the stop is not confirmed")
        assertLocked(h, "Invalid matching stop status for request \(request)")
        f.reply(oldest: 33)
        try await f.until("idle") { h.engine.phase == .idle }
        h.radio.startResponse = .success
        XCTAssertFalse(h.engine.storageTrialPassed)
        XCTAssertEqual(evidence(h), [])
    }

    /// The same in an unconfirmed storage-freeing follow-up observation: the invalid status locks, but only a confirmed
    /// observation fails on it, so the STOP still finishes to OFF on this connection and the batch is retired.
    func testInvalidMatchingStopStatusOfAnUnconfirmedFollowUpStillFinishesToOff() async throws {
        let f = try StorageSyncFixture()
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        try await reachHeldFollowUp(f)
        h.engine.cancel()
        XCTAssertEqual(h.engine.phase, .stopping)
        h.radio.send(.wrote(.stopBatch))
        let request = UInt32(h.radio.commands.count)
        h.radio.send(.payload(status(oldest: 33, newest: f.high, request: request, mode: 1)))
        XCTAssertEqual(h.engine.phase, .stopping, "still ON: the stop is not confirmed, and the attempt does not fail")
        assertLocked(h, "Invalid matching stop status for request \(request)")
        f.reply(oldest: 33)
        try await f.until("idle") { h.engine.phase == .idle }
        XCTAssertNil(h.engine.journal.active, "OFF confirmed on this connection: no cleanup reconnect is needed")
        XCTAssertFalse(h.engine.storageTrialPassed)
        XCTAssertEqual(f.writes, [32])
    }

    /// If a process ends before START is confirmed, detected conflicts have already revoked the permit. With no traffic,
    /// the saved hold still revokes the permit at launch. Cleanup finishes normally in either case, even if the
    /// coordinator has to wait for unlock, and no later sync sends a storage-free command.
    func testProcessDeathBeforeStartConfirmationLocksAtRelaunch() async throws {
        for traffic in ["conflicting page held complete", "nothing held", "locked relaunch"] {
            let (root, date): (URL, Date)
            do {
                let f = try await qualifiedAutomatic()
                defer { f.h.close() }
                let h = f.h
                h.clock.date += 601
                h.radio.startResponse = .held
                h.engine.syncNow()
                f.connect()
                f.reply(oldest: 33)
                if traffic != "nothing held" {
                    let variant = notification([archivePage(33, fill: 0xEE)])
                    let half = variant.count / 2
                    h.radio.notify(fragment(921, 0, 2, Data(variant.prefix(half))))
                    h.radio.notify(fragment(921, 1, 2, Data(variant.dropFirst(half))))
                }
                XCTAssertEqual(h.radio.unfinishedMessages, [], traffic)
                XCTAssertEqual(h.engine.journal.active?.held, true, traffic)
                let conflictArrived = traffic != "nothing held"
                XCTAssertEqual(FileManager.default.fileExists(atPath: permit(h).path), !conflictArrived, traffic)
                if conflictArrived {
                    assertLocked(h, "Conflicting archived bytes for page 33", traffic)
                } else {
                    XCTAssertTrue(lockReasons(h).isEmpty, "the launch hold must revoke the permit")
                }
                (root, date) = (h.root, h.clock.date)
            }
            defer { try? FileManager.default.removeItem(at: root) }
            let locked = traffic == "locked relaunch"
            let reopened = try StorageSyncFixture(root: root, date: date, locked: locked)
            defer { reopened.h.close() }
            let h = reopened.h
            XCTAssertFalse(FileManager.default.fileExists(atPath: permit(h).path), "\(traffic): revoked at launch")
            XCTAssertFalse(h.engine.storageTrialPassed, traffic)
            XCTAssertEqual(h.engine.journal.active?.holdLocked, true, traffic)
            if locked { XCTAssertNotNil(h.engine.journal.storageLockPending, "kept for the coordinator installed after unlock") }
            try await relaunchCleanup(reopened)
            XCTAssertNil(h.engine.journal.active, "\(traffic): retired after the lock")
            if locked {
                h.engine.setProtectedDataAvailable(true)
                try await reopened.until("the coordinator records the deferred lock") { h.engine.journal.storageLockPending == nil }
            }
            XCTAssertNil(h.engine.journal.storageLockPending, traffic)
            assertLocked(h, "A batch was never verified (found when the journal was loaded)", traffic)
            h.engine.setAutomaticStorageFreeing(true)
            try await nextDecisions(reopened)
            XCTAssertEqual(reopened.writes, [], "\(traffic): no storage-free command after the relaunch")
        }
    }

    // MARK: Seventh review: the unverified-batch hold

    private func permit(_ h: Harness) -> URL { h.archiveRoot.appending(path: "storage-freeing/owner-trial.permit") }

    /// The active sync's provenance mark, written before START, removed so the first capture writes it again.
    private func removeProvenanceMark(_ h: Harness) throws {
        let id = try XCTUnwrap(h.engine.journal.active?.id)
        try FileManager.default.removeItem(at: h.archiveRoot.appending(path: KeeperArchive.provenanceFolder + "/" + id.uuidString))
    }

    /// Simulated process deaths. After every durable journal write, a copy of the whole data directory: exactly what a
    /// process death right after that write leaves on disk.
    private final class CrashPoints {
        struct Point { let label: String; let root: URL; let held: Bool }
        var root: URL?
        var enabled = false
        private(set) var points: [Point] = []

        func record(_ journal: SyncJournal) {
            guard enabled, let root else { return }
            let copy = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appending(path: "PendantKeeper-crash-" + UUID().uuidString)
            do { try FileManager.default.copyItem(at: root, to: copy) } catch { XCTFail("crash copy: \(error)"); return }
            points.append(Point(label: Self.label(journal, after: points.count + 1), root: copy,
                                held: journal.active?.held == true || journal.storageLockPending != nil))
        }

        static func label(_ journal: SyncJournal, after write: Int) -> String {
            var parts: [String]
            if let record = journal.active {
                parts = [record.batchMayBeActive ? "gate set" : "gate cleared",
                         record.startConfirmed == true ? "START confirmed" : "START unconfirmed",
                         record.held ? (record.holdLocked == true ? "held, lock written" : "held") : "released"]
            } else {
                parts = ["retired"]
            }
            if journal.storageLockPending != nil { parts.append("lock pending") }
            return "write \(write): " + parts.joined(separator: ", ")
        }

        func removeCopies() { for point in points { try? FileManager.default.removeItem(at: point.root) } }
    }

    /// One relaunch from a crash copy: the launch and the cleanup its journal asks for. With `crash`, every journal
    /// write of this launch is a further crash point, from the first one the launch makes.
    private func relaunch(_ root: URL, date: Date, crash: CrashPoints? = nil) async throws -> StorageSyncFixture {
        crash?.root = root
        crash?.enabled = true
        defer { crash?.enabled = false }
        let hook: ((SyncJournal) -> Void)? = crash.map { points in { journal in points.record(journal) } }
        let r = try StorageSyncFixture(root: root, date: date, afterJournalWrite: hook)
        try await relaunchCleanup(r)
        return r
    }

    /// The cleanup a gated record asks for. Once the record is retired an automatic sync may start at once; the next
    /// decision then answers it. `mayFail`: the cleanup may be refused and retried (a lock that cannot be applied yet).
    private func relaunchCleanup(_ r: StorageSyncFixture, mayFail: Bool = false) async throws {
        let h = r.h
        guard h.engine.journal.active?.batchMayBeActive == true, h.engine.phase != .idle else { return }
        r.connect()
        XCTAssertEqual(h.radio.commands.last, .stopBatch)
        h.radio.send(.wrote(.stopBatch))
        r.reply(oldest: 33)
        try await r.until("relaunch cleanup") {
            h.engine.journal.active == nil || h.engine.phase == .idle || (mayFail && h.engine.phase == .finding)
        }
    }

    /// The next automatic decisions: one now and, if it wrote nothing, one a day later, when freshly archived pages
    /// are old enough to free.
    private func nextDecisions(_ r: StorageSyncFixture) async throws {
        try await nextAutomaticDecision(r)
        guard r.writes.isEmpty else { return }
        r.h.clock.date += 86401
        try await nextAutomaticDecision(r)
    }

    private func assertEndsLocked(_ r: StorageSyncFixture, _ label: String, line: UInt = #line) async throws {
        let h = r.h
        XCTAssertFalse(FileManager.default.fileExists(atPath: permit(h).path), "\(label): permit revoked", line: line)
        XCTAssertFalse(h.engine.storageTrialPassed, "\(label): locked until a new trial", line: line)
        XCTAssertNil(h.engine.journal.storageLockPending, "\(label): the coordinator recorded the lock", line: line)
        h.engine.setAutomaticStorageFreeing(true)
        try await nextDecisions(r)
        XCTAssertEqual(r.writes, [], "\(label): no storage-free command past page 32", line: line)
    }

    private func assertStaysQualified(_ r: StorageSyncFixture, _ label: String, line: UInt = #line) async throws {
        let h = r.h
        XCTAssertTrue(FileManager.default.fileExists(atPath: permit(h).path), "\(label): permit kept", line: line)
        XCTAssertTrue(h.engine.storageTrialPassed, "\(label): still qualified", line: line)
        XCTAssertEqual(lockReasons(h).filter { $0.contains("never verified") }, [], "\(label): no hold lock", line: line)
        h.engine.setAutomaticStorageFreeing(true)
        try await nextDecisions(r)
        XCTAssertEqual(r.writes, [36], "\(label): the next sync frees as before", line: line)
    }

    /// The batch under test, on a qualified recorder with automatic freeing off (so the run itself writes nothing):
    /// START held, `held` delivered before its response, then the rest of the window and a correlated OFF. Returns the
    /// crash point after every journal write from the batch's first.
    private func sweepBatch(holding held: Data) async throws -> (points: CrashPoints, date: Date) {
        let f = try await qualifiedAutomatic()
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        h.engine.setAutomaticStorageFreeing(false)
        let crash = CrashPoints()
        crash.root = h.root
        h.store.afterCommit = { crash.record($0) }
        crash.enabled = true
        h.clock.date += 601
        h.radio.startResponse = .held
        h.engine.syncNow()
        f.connect()
        f.reply(oldest: 33)
        h.radio.send(.payload(held))
        h.radio.respondToStart(.success)
        if h.engine.phase == .receiving { f.deliverAndStop(oldest: 33) }
        else if h.engine.phase == .stopping {
            h.radio.send(.wrote(.stopBatch))
            f.reply(oldest: 33)
        }
        try await f.until("the batch under test finished") { h.engine.phase == .idle }
        crash.enabled = false
        h.store.afterCommit = nil
        return (crash, h.clock.date)
    }

    /// Seventh review, Codex 1 and 2, and the crash-point sweep. One notification carrying two different versions of
    /// page 33 is held before the START response. A process death after every journal write of that batch, and again
    /// after every journal write of the relaunch that follows, must end with the permit revoked, the lock recorded and
    /// no storage-free command past page 32. Among the points: right after `confirmStart`, before the held message is
    /// replayed (Codex 1), and a death before confirmation followed by one right after the relaunch's gate clear
    /// (Codex 2).
    func testCrashSweepOverAConflictingHeldPageAlwaysEndsLocked() async throws {
        let (crash, date) = try await sweepBatch(holding: notification([archivePage(33), archivePage(33, fill: 0xEE)]))
        defer { crash.removeCopies() }
        let labels = crash.points.map(\.label)
        print("SWEEP conflicting:", labels)
        XCTAssertTrue(labels.contains { $0.contains("gate set, START confirmed, held") }, "Codex 1's point: \(labels)")
        XCTAssertTrue(crash.points.dropLast().allSatisfy(\.held), "every point before retirement is held: \(labels)")
        XCTAssertEqual(labels.last, "write \(labels.count): retired", "retired only after the run's own lock: \(labels)")
        var second: [String] = []
        for point in crash.points {
            let deeper = CrashPoints()
            defer { deeper.removeCopies() }
            let r = try await relaunch(point.root, date: date, crash: deeper)
            try await assertEndsLocked(r, point.label)
            r.h.close()
            for inner in deeper.points {
                let name = "\(point.label) / then \(inner.label)"
                second.append(name)
                let third = try await relaunch(inner.root, date: date)
                try await assertEndsLocked(third, name)
                third.h.close()
            }
        }
        print("SWEEP conflicting, second deaths:", second)
        XCTAssertTrue(second.contains { $0.hasPrefix(labels[0]) && $0.contains("gate cleared") },
                      "Codex 2's sequence: a death before confirmation, then one after the relaunch's gate clear: \(second)")
    }

    /// The same sweep over a clean batch (the held page matches the archive). A death while the record is still held
    /// locks, since nothing then proves what arrived; once the hold is released, every death keeps qualification.
    func testCrashSweepOverACleanBatchKeepsQualificationOnceReleased() async throws {
        let (crash, date) = try await sweepBatch(holding: notification([archivePage(33)]))
        defer { crash.removeCopies() }
        let labels = crash.points.map(\.label)
        print("SWEEP clean:", labels)
        XCTAssertTrue(labels.contains { $0.contains("released") }, labels.description)
        XCTAssertFalse(crash.points.last?.held ?? true, "the batch ends released: \(labels)")
        for point in crash.points {
            let r = try await relaunch(point.root, date: date)
            if point.held { try await assertEndsLocked(r, point.label) } else { try await assertStaysQualified(r, point.label) }
            r.h.close()
        }
    }

    /// Seventh review, Gemini 1, 2 and 5: a cold relaunch from every crash point of the conflicting batch, as
    /// `SyncEngine.live` launches: no archive, and its opening held. The hold locks before anything touches the record.
    /// With a permit revoker the permit goes at once. With one that throws (ninth review), the lock is still durable in
    /// the journal: cleanup clears the gate and retires the record, the lock stays pending with no trial selectable,
    /// and the coordinator installed when the archive opens records it. No storage-free command follows.
    func testColdRelaunchFromEveryCrashPointLocksBeforeTheArchiveOpens() async throws {
        let (crash, date) = try await sweepBatch(holding: notification([archivePage(33), archivePage(33, fill: 0xEE)]))
        defer { crash.removeCopies() }
        var table: [String] = []
        for point in crash.points {
            for throwing in [false, true] {
                let name = "\(point.label), revoker \(throwing ? "throws" : "works")"
                let copy = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                    .appending(path: "PendantKeeper-cold-" + UUID().uuidString)
                try FileManager.default.copyItem(at: point.root, to: copy)
                defer { try? FileManager.default.removeItem(at: copy) }
                let archiveRoot = copy.appending(path: "Support/Archive")
                let revoke: @MainActor @Sendable () throws -> Void
                if throwing { revoke = { throw CocoaError(.fileWriteNoPermission) } }
                else { revoke = { try KeeperFreeing.revokePermit(in: archiveRoot) } }
                let work = BufferedWork()
                work.hold = true
                let r = try StorageSyncFixture(root: copy, work: work, date: date, cold: true, revokePermit: revoke)
                defer { r.h.close() }
                let h = r.h
                XCTAssertNil(h.engine.library, "\(name): the archive is still opening")
                let record = h.engine.journal.active
                let permitAtLaunch = FileManager.default.fileExists(atPath: permit(h).path)
                if !throwing { XCTAssertFalse(permitAtLaunch, "\(name): revoked before the archive opens") }
                if let record { XCTAssertEqual(record.holdLocked, true, "\(name): the lock is written first") }
                try await relaunchCleanup(r)
                if throwing, permitAtLaunch, record?.held == true {
                    // Ninth review, Codex 1: the gate guards capture, the lock guards freeing. A durable lock that
                    // cannot apply yet stays pending, blocking freeing, but holds back neither the gate nor retirement.
                    XCTAssertNotNil(h.engine.journal.storageLockPending, "\(name): kept pending while the permit may remain")
                    XCTAssertNil(h.engine.journal.active, "\(name): cleanup finished without waiting for the lock to apply")
                    XCTAssertFalse(h.engine.canStartStorageTrial, "\(name): no trial while the lock is pending")
                }
                work.drain()
                try await r.until("\(name): the coordinator records the lock") { h.engine.journal.storageLockPending == nil }
                XCTAssertFalse(h.engine.storageTrialPassed, "\(name): locked")
                XCTAssertFalse(FileManager.default.fileExists(atPath: permit(h).path), "\(name): permit revoked")
                if h.engine.journal.active?.batchMayBeActive == true {
                    if h.engine.phase == .idle { h.engine.stopInterruptedSync() }
                    try await relaunchCleanup(r)
                }
                XCTAssertNil(h.engine.journal.active, "\(name): the record is retired once the lock holds")
                h.engine.setAutomaticStorageFreeing(true)
                try await nextDecisions(r)
                XCTAssertEqual(r.writes, [], "\(name): no storage-free command past page 32")
                table.append("\(name): permit at launch \(permitAtLaunch)")
            }
        }
        print("SWEEP cold:", table)
    }

    /// Gemini 1 and #31: an anomaly while no coordinator exists (a cold launch, the archive still opening) is not lost.
    /// The lock is written to the journal and the permit revoked at once; the coordinator installed when the archive
    /// opens records it with its reason. Here a malformed fragment arrives during the cleanup of a released batch.
    func testAnomalyBeforeTheArchiveOpensIsRecordedByTheNextCoordinator() async throws {
        let (crash, date) = try await sweepBatch(holding: notification([archivePage(33)]))
        defer { crash.removeCopies() }
        let point = try XCTUnwrap(crash.points.first { $0.label.contains("gate set, START confirmed, released") })
        let archiveRoot = point.root.appending(path: "Support/Archive")
        let work = BufferedWork()
        work.hold = true
        let r = try StorageSyncFixture(root: point.root, work: work, date: date, cold: true,
                                       revokePermit: { try KeeperFreeing.revokePermit(in: archiveRoot) })
        defer { r.h.close() }
        let h = r.h
        XCTAssertNil(h.engine.journal.storageLockPending, "a released record needs no lock")
        XCTAssertTrue(FileManager.default.fileExists(atPath: permit(h).path))
        r.connect()
        XCTAssertEqual(h.radio.commands.last, .stopBatch)
        h.radio.notify(malformedFragment())
        XCTAssertNotNil(h.engine.journal.storageLockPending, "the lock is kept in the journal")
        XCTAssertFalse(FileManager.default.fileExists(atPath: permit(h).path), "and the permit revoked at once")
        work.drain()
        try await r.until("the coordinator records the lock") { h.engine.journal.storageLockPending == nil }
        assertLocked(h, "Invalid Pendant fragment")
        XCTAssertFalse(h.engine.storageTrialPassed)
    }

    // MARK: Eighth review: the hold is released only after durable archive success

    /// A qualified recorder with automatic freeing off; START held and a clean page 33 held before its response. `fault`
    /// then injects its failure and brings the batch to its end. The hold must never be released: this process locks
    /// when the gate clears, and a process death after every journal write of the run ends locked at relaunch.
    private func assertFaultedBatchEndsLocked(_ name: String,
                                              _ fault: (StorageSyncFixture, BufferedWork, FaultPolicy) async throws -> Void) async throws {
        let work = BufferedWork()
        let policy = FaultPolicy()
        let f = try StorageSyncFixture(work: work, policy: policy)
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        try await f.passFirstTrial()
        h.engine.setAutomaticStorageFreeing(false)
        let crash = CrashPoints()
        defer { crash.removeCopies() }
        crash.root = h.root
        h.store.afterCommit = { crash.record($0) }
        crash.enabled = true
        h.clock.date += 601
        h.radio.startResponse = .held
        h.engine.syncNow()
        f.connect()
        f.reply(oldest: 33)
        h.radio.send(.payload(notification([archivePage(33)])))
        try await fault(f, work, policy)
        work.drain()
        try await f.until("\(name): the batch ended") { h.engine.phase == .idle && h.engine.journal.active == nil }
        crash.enabled = false
        h.store.afterCommit = nil
        assertLocked(h, "A batch was never verified", name)
        XCTAssertFalse(h.engine.storageTrialPassed, "\(name): locked in this process")
        let labels = crash.points.map(\.label)
        print("SWEEP \(name):", labels)
        XCTAssertTrue(labels.contains { $0.contains("START confirmed, held") }, "\(name): \(labels)")
        XCTAssertFalse(labels.contains { $0.contains("released") }, "\(name): never released: \(labels)")
        for point in crash.points {
            let r = try await relaunch(point.root, date: h.clock.date)
            try await assertEndsLocked(r, "\(name), \(point.label)")
            r.h.close()
        }
    }

    /// Codex 1 (eighth review): the archive becomes unavailable between the held page's delivery and START's
    /// confirmation. The replayed page cannot be saved, and the hold stays.
    func testArchiveUnavailableBeforeStartConfirmationKeepsTheHold() async throws {
        try await assertFaultedBatchEndsLocked("archive unavailable before confirmation") { f, _, policy in
            let h = f.h
            try removeProvenanceMark(h)
            policy.failProvenance = true
            h.radio.respondToStart(.success)
            policy.failProvenance = false
            XCTAssertEqual(h.engine.journal.active?.startConfirmed, true)
            XCTAssertEqual(h.engine.phase, .stopping, "the replayed page could not be saved")
            XCTAssertEqual(h.engine.journal.active?.held, true, "the hold stays")
            h.radio.send(.wrote(.stopBatch))
            f.reply(oldest: 33)
        }
    }

    /// Codex 1 (eighth review): the replayed page's archive write fails after START was confirmed, while its result is
    /// still pending. The release queued behind it finds the failure.
    func testArchiveWriteErrorOnAReplayedPageKeepsTheHold() async throws {
        try await assertFaultedBatchEndsLocked("write error on the replayed page") { f, work, policy in
            let h = f.h
            work.hold = true
            h.radio.respondToStart(.success)
            XCTAssertEqual(h.engine.journal.active?.startConfirmed, true)
            XCTAssertEqual(h.engine.journal.active?.held, true)
            try removeProvenanceMark(h)
            policy.failProvenance = true
            work.drain()
            policy.failProvenance = false
            XCTAssertEqual(h.engine.phase, .stopping, "the archive could not save the page")
            XCTAssertEqual(h.engine.journal.active?.held, true, "the hold stays")
            h.radio.send(.wrote(.stopBatch))
            f.reply(oldest: 33)
        }
    }

    /// Codex 1 and Gemini (eighth review): the link is lost before the replayed page's archive result lands. The page
    /// is saved, but the batch was never confirmed off on that connection: the hold stays. Also when the cleanup runs
    /// before the archive results (its `begin` resets the anomaly flags; the release is dropped with them), and when an
    /// anomaly came first (its report alone is not the hold).
    func testLinkLostBeforeTheReplayedResultsLandKeepsTheHold() async throws {
        for order in ["results, then cleanup", "cleanup, then results", "anomaly, link lost, cleanup, then results"] {
            try await assertFaultedBatchEndsLocked("link lost: \(order)") { f, work, _ in
                let h = f.h
                work.hold = true
                h.radio.respondToStart(.success)
                if order.hasPrefix("anomaly") { h.radio.notify(malformedFragment()) }
                h.radio.drop()
                if order.hasPrefix("results") {
                    work.drain()
                    XCTAssertEqual(h.engine.journal.active?.held, true, "\(order): never released after the link was lost")
                }
                XCTAssertEqual(h.engine.journal.active?.batchMayBeActive, true, order)
                try await f.until("\(order): cleanup") { h.engine.phase == .idle || h.engine.phase == .finding }
                if h.engine.phase == .idle { h.engine.stopInterruptedSync() }
                f.connect()
                XCTAssertEqual(h.radio.commands.last, .stopBatch, order)
                h.radio.send(.wrote(.stopBatch))
                f.reply(oldest: 33)
                assertLocked(h, "A batch was never verified (its batch was confirmed off)", "\(order): the cleanup locks before the gate clears")
            }
        }
    }

    /// Eighth review: a multipart message begun before START's response is unfinished when START is confirmed, with
    /// nothing held. The hold stays until that message completes and its archive result is in; a process death before
    /// then locks at relaunch, one after keeps qualification.
    func testUnfinishedMessageAtStartConfirmationKeepsTheHoldUntilArchived() async throws {
        let f = try await qualifiedAutomatic()
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        h.engine.setAutomaticStorageFreeing(false)
        let crash = CrashPoints()
        defer { crash.removeCopies() }
        crash.root = h.root
        h.store.afterCommit = { crash.record($0) }
        crash.enabled = true
        h.clock.date += 601
        h.radio.startResponse = .held
        h.engine.syncNow()
        f.connect()
        f.reply(oldest: 33)
        let body = notification([archivePage(33)])
        h.radio.notify(fragment(805, 0, 2, Data(body.prefix(body.count - 1))))
        h.radio.respondToStart(.success)
        XCTAssertEqual(h.engine.journal.active?.startConfirmed, true)
        XCTAssertEqual(h.engine.journal.active?.held, true, "a message begun before START is still unfinished")
        h.radio.notify(fragment(806, 0, 2, Data(body.prefix(body.count - 1))))
        h.radio.notify(fragment(805, 1, 2, Data(body.suffix(1))))
        XCTAssertEqual(h.engine.journal.active?.held, false,
                       "released once it completed and was archived; a message begun after START does not count")
        h.radio.notify(fragment(806, 1, 2, Data(body.suffix(1))))
        f.deliverAndStop(oldest: 33)
        try await f.until("the batch finished") { h.engine.phase == .idle && h.engine.journal.active == nil }
        crash.enabled = false
        h.store.afterCommit = nil
        XCTAssertTrue(h.engine.storageTrialPassed, "a clean batch keeps qualification")
        let labels = crash.points.map(\.label)
        print("SWEEP unfinished at confirmation:", labels)
        XCTAssertTrue(labels.contains { $0.contains("START confirmed, held") }, labels.description)
        for point in crash.points {
            let r = try await relaunch(point.root, date: h.clock.date)
            if point.held { try await assertEndsLocked(r, point.label) } else { try await assertStaysQualified(r, point.label) }
            r.h.close()
        }
    }

    /// Codex 2 (eighth review): an OFF-confirmed record that cannot be retired, because journal writes keep failing,
    /// blocks syncing as on `main`: idle, Retry shown, no recorder lookup. Retry retires it once writes work again.
    func testStoppedRecordThatCannotBeRetiredBlocksSyncingBehindRetry() async throws {
        let (crash, date) = try await sweepBatch(holding: notification([archivePage(33)]))
        defer { crash.removeCopies() }
        let point = try XCTUnwrap(crash.points.first { $0.label.contains("gate cleared") && $0.label.contains("released") })
        let policy = FaultPolicy()
        policy.failJournal = true
        let r = try StorageSyncFixture(root: point.root, date: date, policy: policy, cold: true)
        defer { r.h.close() }
        let h = r.h
        XCTAssertNotNil(h.engine.library, "the archive opened")
        XCTAssertEqual(h.engine.journalProblem, SyncEngine.retirementProblem)
        XCTAssertTrue(h.engine.storageFreeingNotice?.contains("could not be closed") == true,
                      "the coordinator's notice does not replace the failure: \(h.engine.storageFreeingNotice ?? "nil")")
        XCTAssertNotNil(h.engine.journal.active, "not retired")
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertFalse(h.engine.canSync)
        h.engine.syncNow()
        h.engine.setAutomaticEnabled(true)
        h.clock.date += 3600
        h.engine.wakeAutomatic(.launch)
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(h.radio.lookups, [], "no recorder lookup while the record cannot be retired")
        XCTAssertEqual(h.engine.journalProblem, SyncEngine.retirementProblem, "Retry stays")
        policy.failJournal = false
        h.engine.reloadJournal()
        h.engine.launch()
        XCTAssertNil(h.engine.journalProblem)
        XCTAssertNil(h.engine.journal.active, "retired on Retry")
        try await assertStaysQualified(r, "after Retry")
    }

    /// Eighth review: an anomaly on a cold launch while journal writes fail. The deferred lock cannot be written, but
    /// the permit is still revoked. If that fails too, the lock is kept in memory and no gate clears until it is saved.
    func testAnomalyWhoseDeferredLockCannotBeWrittenStillRevokesThePermit() async throws {
        let (crash, date) = try await sweepBatch(holding: notification([archivePage(33)]))
        defer { crash.removeCopies() }
        let source = try XCTUnwrap(crash.points.first { $0.label.contains("gate set, START confirmed, released") })
        for revokerFails in [false, true] {
            let name = revokerFails ? "the revoker fails too" : "the revoker works"
            let copy = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appending(path: "PendantKeeper-defer-" + UUID().uuidString)
            try FileManager.default.copyItem(at: source.root, to: copy)
            defer { try? FileManager.default.removeItem(at: copy) }
            let archiveRoot = copy.appending(path: "Support/Archive")
            let revoker = FailureSwitch()
            let revoke: @MainActor @Sendable () throws -> Void = {
                if revoker.failing { throw CocoaError(.fileWriteNoPermission) }
                try KeeperFreeing.revokePermit(in: archiveRoot)
            }
            let policy = SwitchablePolicy()
            let work = BufferedWork()
            work.hold = true
            let r = try StorageSyncFixture(root: copy, work: work, date: date, policy: policy, cold: true, revokePermit: revoke)
            defer { r.h.close() }
            let h = r.h
            XCTAssertTrue(FileManager.default.fileExists(atPath: permit(h).path), name)
            r.connect()
            XCTAssertEqual(h.radio.commands.last, .stopBatch, name)
            policy.failing = true
            revoker.failing = revokerFails
            h.radio.notify(malformedFragment())
            policy.failing = false
            XCTAssertNil(h.engine.journal.storageLockPending, "\(name): the journal write failed")
            XCTAssertEqual(FileManager.default.fileExists(atPath: permit(h).path), revokerFails,
                           "\(name): the permit is revoked whether or not the journal write succeeded")
            if revokerFails {
                // Ninth review: the lock, kept in memory, is written to the journal before the gate clears. Once it is
                // durable the gate does not wait for the permit's removal: it stays pending, blocking freeing.
                if h.engine.phase == .idle { h.engine.stopInterruptedSync() }
                try await relaunchCleanup(r)
                XCTAssertNotEqual(h.engine.journal.active?.batchMayBeActive, true, "\(name): the gate cleared")
                XCTAssertNotNil(h.engine.journal.storageLockPending, "\(name): the lock is now in the journal")
                XCTAssertFalse(h.engine.canStartStorageTrial, "\(name): no trial while the lock is pending")
            }
            if h.engine.journal.active?.batchMayBeActive == true {
                try await r.until("\(name): ready for cleanup") { h.engine.phase == .idle || h.engine.phase == .finding }
                if h.engine.phase == .idle { h.engine.stopInterruptedSync() }
                try await relaunchCleanup(r)
            }
            work.drain()
            try await r.until("\(name): retired") { h.engine.journal.active == nil && h.engine.phase == .idle }
            try await r.until("\(name): the coordinator records the lock") { h.engine.journal.storageLockPending == nil }
            XCTAssertFalse(FileManager.default.fileExists(atPath: permit(h).path), "\(name): permit revoked")
            XCTAssertFalse(h.engine.storageTrialPassed, "\(name): locked until a new trial")
            h.engine.setAutomaticStorageFreeing(true)
            try await nextDecisions(r)
            XCTAssertEqual(r.writes, [], "\(name): no storage-free command")
        }
    }

    /// Gemini (eighth review): held traffic whose anomaly was reported before START was confirmed is never released,
    /// whatever later resets the attempt's flags. The batch ends with the hold's own lock, not only the anomaly's,
    /// so the hold stands even if the anomaly's report had not persisted.
    func testAnomalousHeldTrafficIsNeverReleased() async throws {
        let f = try await qualifiedAutomatic()
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        h.engine.setAutomaticStorageFreeing(false)
        h.clock.date += 601
        h.radio.startResponse = .held
        h.engine.syncNow()
        f.connect()
        f.reply(oldest: 33)
        h.radio.notify(malformedFragment())
        h.radio.send(.payload(notification([archivePage(33)])))
        h.radio.respondToStart(.success)
        XCTAssertEqual(h.engine.journal.active?.startConfirmed, true)
        XCTAssertEqual(h.engine.journal.active?.held, true, "an anomaly before confirmation keeps the hold")
        if h.engine.phase == .receiving { f.deliverAndStop(oldest: 33) }
        else if h.engine.phase == .stopping {
            h.radio.send(.wrote(.stopBatch))
            f.reply(oldest: 33)
        }
        try await f.until("the batch ended") { h.engine.phase == .idle || h.engine.phase == .finding }
        assertLocked(h, "A batch was never verified")
        XCTAssertFalse(h.engine.storageTrialPassed)
    }

    /// Gemini (eighth review), the retirement backstops: a batch confirmed off while its own release was still
    /// pending, whose replayed page then fails in the archive. The gate is already clear, so only retirement can lock.
    /// First with the journal working (`commit` settles the hold), then with the lock's journal write failing at
    /// retirement: the record stays, unretired and unlocked, until the next attempt retires it, locking first.
    func testReleaseFailingAfterTheGateClearsLocksAtRetirement() async throws {
        for journalFails in [false, true] {
            let name = journalFails ? "the lock fails at retirement, then succeeds" : "the lock succeeds at retirement"
            let policy = FaultPolicy()
            let work = BufferedWork()
            let f = try StorageSyncFixture(work: work, policy: policy)
            defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
            let h = f.h
            try await f.passFirstTrial()
            h.engine.setAutomaticStorageFreeing(false)
            h.clock.date += 601
            h.radio.startResponse = .held
            h.engine.syncNow()
            f.connect()
            f.reply(oldest: 33)
            h.radio.send(.payload(notification([archivePage(33)])))
            work.hold = true
            h.radio.respondToStart(.success)
            XCTAssertEqual(h.engine.journal.active?.held, true, name)
            h.scheduler.fire() // No page counted yet: the first-page timeout stops the batch.
            XCTAssertEqual(h.engine.phase, .stopping, name)
            h.radio.send(.wrote(.stopBatch))
            f.reply(oldest: 33)
            XCTAssertEqual(h.engine.journal.active?.batchMayBeActive, false, "\(name): confirmed off while the release was pending")
            XCTAssertEqual(h.engine.journal.active?.held, true, name)
            XCTAssertNotEqual(h.engine.journal.active?.holdLocked, true, "\(name): the gate clear waited for the release")
            try removeProvenanceMark(h)
            policy.failProvenance = true
            policy.failJournal = journalFails
            work.drain()
            policy.failProvenance = false
            policy.failJournal = false
            try await f.until("\(name): idle") { h.engine.phase == .idle }
            if journalFails {
                XCTAssertEqual(h.engine.journal.active?.held, true, "\(name): not retired without its lock")
                XCTAssertNotEqual(h.engine.journal.active?.holdLocked, true, name)
                XCTAssertTrue(h.engine.storageTrialPassed, "\(name): the lock is not applied yet")
                // The next attempt retires it first (automatic sync starts without reloading the journal).
                h.engine.setAutomaticEnabled(true)
                XCTAssertNil(h.engine.journal.active, "\(name): retired before the next attempt searched")
                try await f.until("\(name): the next attempt") { h.engine.phase != .idle || h.engine.journal.active == nil }
                h.engine.cancel()
                try await f.until("\(name): cancelled") { h.engine.phase == .idle }
            }
            XCTAssertNil(h.engine.journal.active, "\(name): retired")
            assertLocked(h, "A batch was never verified (it was retired)", name)
            XCTAssertFalse(h.engine.storageTrialPassed, "\(name): locked until a new trial")
        }
    }

    /// Gemini (eighth review), the launch backstop, as revised by the ninth review's Codex 1: a record confirmed off and
    /// locked by its hold whose lock is still pending (no coordinator recorded it). On a cold relaunch whose revoker
    /// fails, the record is retired anyway, since its lock is durable in the journal; the lock stays pending and
    /// storage freeing blocked until the coordinator installed when the archive opens records it.
    func testStoppedRecordWithAPendingLockIsRetiredWithFreeingBlocked() async throws {
        // Start with a clean held page so the fixture still has its permit when the failed revoker runs.
        let (crash, date) = try await sweepBatch(holding: notification([archivePage(33)]))
        defer { crash.removeCopies() }
        let source = try XCTUnwrap(crash.points.first { $0.label.contains("gate set, START confirmed, held") })
        let support = source.root.appending(path: "Support")
        let crafted = SyncJournalStore(directory: support, policy: TestFilePolicy())
        let id = try XCTUnwrap(try crafted.load().active?.id)
        try crafted.lockHold(id, reason: SyncEngine.holdReason("crafted"))
        try crafted.clearGate(peripheral: device, requestID: 9, fresh: false)
        XCTAssertEqual(crafted.journal.active?.batchMayBeActive, false)
        XCTAssertNotNil(crafted.journal.storageLockPending)
        let archiveRoot = source.root.appending(path: "Support/Archive")
        let revoker = FailureSwitch()
        revoker.failing = true
        let revoke: @MainActor @Sendable () throws -> Void = {
            if revoker.failing { throw CocoaError(.fileWriteNoPermission) }
            try KeeperFreeing.revokePermit(in: archiveRoot)
        }
        let work = BufferedWork()
        work.hold = true
        let r = try StorageSyncFixture(root: source.root, work: work, date: date, cold: true, revokePermit: revoke)
        defer { r.h.close() }
        let h = r.h
        XCTAssertNil(h.engine.journal.active, "retired: the lock is durable in the journal")
        XCTAssertNil(h.engine.journalProblem)
        XCTAssertNotNil(h.engine.journal.storageLockPending, "pending until a coordinator records it")
        XCTAssertTrue(FileManager.default.fileExists(atPath: permit(h).path), "the revoker failed")
        XCTAssertFalse(h.engine.canStartStorageTrial)
        work.drain()
        try await r.until("the coordinator records the lock") { h.engine.journal.storageLockPending == nil }
        XCTAssertFalse(FileManager.default.fileExists(atPath: permit(h).path), "the coordinator revoked the permit")
        if h.engine.phase != .idle { h.engine.cancel() }
        try await r.until("idle") { h.engine.phase == .idle }
        try await assertEndsLocked(r, "once recorded")
    }

    // MARK: Ninth review: the gate needs a durable lock, not an applied one

    private func copyOf(_ root: URL, _ tag: String) throws -> URL {
        let copy = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "PendantKeeper-\(tag)-" + UUID().uuidString)
        try FileManager.default.copyItem(at: root, to: copy)
        return copy
    }

    /// Puts a directory holding one file where the permit belongs: a damaged or foreign entry under its name.
    private func damagePermit(in root: URL) throws -> URL {
        let entry = root.appending(path: "Support/Archive/storage-freeing/owner-trial.permit")
        if FileManager.default.fileExists(atPath: entry.path) { try FileManager.default.removeItem(at: entry) }
        try FileManager.default.createDirectory(at: entry, withIntermediateDirectories: false)
        try Data("kept".utf8).write(to: entry.appending(path: "kept"))
        return entry
    }

    private func quarantined(_ h: Harness) -> [URL] {
        let folder = h.archiveRoot.appending(path: "storage-freeing")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { $0.hasPrefix("owner-trial.permit.quarantine-") }.map { folder.appending(path: $0) }
    }

    /// Ninth review, Codex 1: the permit is a directory, not a file. Revoking it never deletes what it holds: it is
    /// renamed aside in the same directory. If even that fails, the hold's lock is still durable in the journal, so the
    /// first correlated OFF clears the gate, as on `main`, and the next sync completes. Storage freeing stays blocked:
    /// the lock is pending until a coordinator records it, and here none can open, as on `main`.
    func testDamagedPermitNeverHoldsTheGateAndSyncCompletesWithFreeingBlocked() async throws {
        let (crash, date) = try await sweepBatch(holding: notification([archivePage(33), archivePage(33, fill: 0xEE)]))
        defer { crash.removeCopies() }
        let source = try XCTUnwrap(crash.points.first { $0.label.contains("gate set, START confirmed, held") })
        for renameFails in [false, true] {
            let name = renameFails ? "the rename fails too" : "set aside"
            let copy = try copyOf(source.root, "damaged")
            defer { try? FileManager.default.removeItem(at: copy) }
            let entry = try damagePermit(in: copy)
            let archiveRoot = copy.appending(path: "Support/Archive")
            let revoke: @MainActor @Sendable () throws -> Void
            if renameFails { revoke = { throw CocoaError(.fileWriteNoPermission) } }
            else { revoke = { try KeeperFreeing.revokePermit(in: archiveRoot) } }
            let work = BufferedWork()
            work.hold = true
            let r = try StorageSyncFixture(root: copy, work: work, date: date, cold: true, revokePermit: revoke)
            defer { r.h.close() }
            let h = r.h
            if renameFails { h.engine.makeFreeing = { _, _ in throw CocoaError(.fileReadCorruptFile) } }
            XCTAssertEqual(h.engine.journal.active?.holdLocked, true, "\(name): the lock is written first")
            XCTAssertNotNil(h.engine.journal.storageLockPending, name)
            XCTAssertEqual(FileManager.default.fileExists(atPath: entry.path), renameFails, "\(name): set aside at launch")
            try await relaunchCleanup(r)
            XCTAssertEqual(h.radio.commands.filter { $0 == .stopBatch }.count, 1, "\(name): one STOP")
            XCTAssertNil(h.engine.journal.active, "\(name): the first OFF cleared the gate and the record retired")
            XCTAssertNotNil(h.engine.journal.storageLockPending, "\(name): the lock is still pending")
            XCTAssertFalse(h.engine.canStartStorageTrial, "\(name): no trial while the lock is pending")
            work.drain()
            if !renameFails {
                try await r.until("\(name): the coordinator records the lock") { h.engine.journal.storageLockPending == nil }
            }
            if h.engine.phase != .idle { h.engine.cancel() }
            try await r.until("\(name): idle") { h.engine.phase == .idle }
            h.engine.setAutomaticStorageFreeing(true)
            try await nextAutomaticDecision(r)
            try await r.until("\(name): the next sync") { h.engine.phase == .idle }
            XCTAssertEqual(h.engine.lastOutcome?.result, .complete, "\(name): the next sync completes")
            XCTAssertNil(h.engine.journal.active, name)
            XCTAssertEqual(r.writes, [], "\(name): no storage-free command")
            XCTAssertFalse(h.engine.storageTrialPassed, "\(name): storage freeing blocked")
            if renameFails {
                XCTAssertNotNil(h.engine.journal.storageLockPending, "\(name): pending while no coordinator records it")
                XCTAssertEqual(try Data(contentsOf: entry.appending(path: "kept")), Data("kept".utf8), "\(name): nothing deleted")
            } else {
                let aside = quarantined(h)
                XCTAssertEqual(aside.count, 1, name)
                XCTAssertEqual(try aside.first.map { try Data(contentsOf: $0.appending(path: "kept")) }, Data("kept".utf8),
                               "\(name): kept, under the quarantine name")
                assertLocked(h, "A batch was never verified", name)
            }
        }
    }

    // MARK: Tenth review: a pending lock blocks storage freeing, never ordinary sync, and is recorded once

    /// Breaks the installed coordinator's saves: its state file is replaced by a directory, so recording a lock fails
    /// and the journal's lock stays pending.
    private func breakCoordinatorSaves(_ h: Harness) throws {
        let state = h.archiveRoot.appending(path: "storage-freeing/state.json")
        try? FileManager.default.removeItem(at: state)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
    }

    /// The same for the coordinator installed next: it opens, then can never save.
    private func installCoordinatorThatCannotRecord(_ h: Harness) {
        guard let original = h.engine.makeFreeing else { return }
        h.engine.makeFreeing = { library, notify in
            let made = try original(library, notify)
            let state = library.archive.root.appending(path: "storage-freeing/state.json")
            try? FileManager.default.removeItem(at: state)
            try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
            return made
        }
    }

    private func reviewCount(_ root: URL) -> Int {
        let folder = root.appending(path: "Support/Archive/storage-freeing")
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix("review-") }.count
    }

    /// Codex 1 (tenth review): a storage-free write is pending reconciliation and a lock the coordinator cannot record
    /// is pending too. The lock blocks the check, so every Sync now is an ordinary capture, as on `main` where storage
    /// freeing was unavailable: a new recorder lookup and a completed sync. The storage request is kept for later, and
    /// nothing is freed.
    func testPendingLockNeverTurnsSyncNowIntoAReconciliationItCannotStart() async throws {
        let f = try await qualifiedAutomatic()
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        h.clock.date += 601
        let pre = try await f.reachPrewrite(oldest: 33, trial: false)
        h.radio.send(.statusWritten(pre))
        f.reply(oldest: 33)
        try await f.until("automatic submission") { f.writes == [32, 36] }
        h.radio.drop()
        try await f.until("disconnected") { h.engine.phase == .idle }
        XCTAssertTrue(h.engine.storagePending)
        try breakCoordinatorSaves(h)
        try h.store.deferStorageLock("Synthetic lock the coordinator cannot record")
        for tap in 1...3 {
            let lookups = h.radio.lookups.count
            // The owner's Sync now runs once the interrupted storage job has unwound.
            try await f.until("tap \(tap): an ordinary capture searches") {
                h.engine.syncNow()
                return h.radio.lookups.count > lookups
            }
            XCTAssertEqual(h.radio.lookups.count, lookups + 1, "tap \(tap)")
            XCTAssertEqual(h.engine.phase, .finding, "tap \(tap): a sync, not a storage check")
            f.connect()
            f.reply(oldest: 37)
            f.deliverAndStop(oldest: 37)
            try await f.until("tap \(tap): the sync finished") { h.engine.phase == .idle }
            XCTAssertEqual(h.engine.lastOutcome?.result, .complete, "tap \(tap)")
        }
        // An automatic wake runs an ordinary capture too.
        let lookups = h.radio.lookups.count
        h.engine.setAutomaticEnabled(true)
        h.clock.date += 3600
        h.engine.wakeAutomatic(.launch)
        try await f.until("an automatic capture searches") { h.radio.lookups.count > lookups }
        f.connect()
        f.reply(oldest: 37)
        f.deliverAndStop(oldest: 37)
        try await f.until("the automatic sync finished") { h.engine.phase == .idle }
        XCTAssertEqual(h.engine.lastOutcome?.result, .complete, "automatic")
        XCTAssertNotNil(h.engine.journal.storageLockPending, "still pending: the coordinator cannot record it")
        XCTAssertTrue(h.engine.storagePending, "the storage request is kept for later")
        XCTAssertEqual(f.writes, [32, 36], "no storage-free command")
        XCTAssertFalse(h.engine.canStartStorageTrial)
    }

    /// Codex (tenth review): with a coordinator installed while a lock is pending, no trial is selectable and an ordinary
    /// sync opens no storage-freeing reservation. Pins `storageLockOutstanding`.
    func testPendingLockWithACoordinatorBlocksTrialsAndReservations() async throws {
        let f = try StorageSyncFixture()
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        try await f.initialSync()
        XCTAssertTrue(h.engine.canStartStorageTrial, "selectable before the lock")
        try breakCoordinatorSaves(h)
        try h.store.deferStorageLock("Synthetic lock the coordinator cannot record")
        h.engine.reloadJournal()
        XCTAssertNotNil(h.engine.journal.storageLockPending)
        XCTAssertFalse(h.engine.canStartStorageTrial, "no trial while the lock is pending")
        h.engine.startStorageTrial()
        XCTAssertEqual(h.engine.phase, .idle, "no trial started")
        h.engine.syncNow()
        f.connect()
        f.reply(oldest: 1)
        f.deliverAndStop(oldest: 1)
        XCTAssertNotEqual(h.engine.phase, .freeing, "no reservation opened")
        try await f.until("the sync finished") { h.engine.phase == .idle }
        XCTAssertEqual(h.engine.lastOutcome?.result, .complete)
        XCTAssertEqual(f.writes, [])
    }

    /// A storage-free write left pending reconciliation by a dropped link, ready for the eleventh-review tests.
    private func pendingWrite(_ f: StorageSyncFixture, _ name: String = "") async throws {
        let h = f.h
        h.clock.date += 601
        let pre = try await f.reachPrewrite(oldest: 33, trial: false)
        h.radio.send(.statusWritten(pre))
        f.reply(oldest: 33)
        try await f.until("\(name): automatic submission") { f.writes == [32, 36] }
        h.radio.drop()
        try await f.until("\(name): disconnected") { h.engine.phase == .idle }
        XCTAssertTrue(h.engine.storagePending, name)
    }

    private func statusRequests(_ h: Harness) -> Int { h.radio.commands.filter { $0 == .status }.count }

    /// Codex P2 (eleventh review), swept, after the twelfth review's scope cut: with a storage-free write pending, one
    /// coordinator state save fails while it records a lock. The faulted coordinator refuses every check until a fresh
    /// launch opens it, as on `main`, so no check is chosen meanwhile. Whether the state file is restored or still
    /// broken, Sync now and an automatic wake each run an ordinary capture that completes, the storage request is kept
    /// and nothing is freed. After a relaunch with the state file restored, the first Sync now checks the pending write.
    func testFaultedCoordinatorKeepsTheRequestUntilRelaunch() async throws {
        for restored in [true, false] {
            for automatic in [false, true] {
                let name = "\(restored ? "restored" : "still broken"), \(automatic ? "automatic wake" : "Sync now")"
                let f = try await qualifiedAutomatic()
                defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
                let h = f.h
                try await pendingWrite(f, name)
                let stateFile = h.archiveRoot.appending(path: "storage-freeing/state.json")
                let saved = try Data(contentsOf: stateFile)
                try breakCoordinatorSaves(h)
                try h.store.deferStorageLock("Synthetic lock")
                h.engine.reloadJournal()
                XCTAssertNotNil(h.engine.journal.storageLockPending, "\(name): the coordinator could not save it")
                XCTAssertTrue(h.engine.storageFreeingNotice?.contains("could not be applied yet") == true,
                              "\(name): \(h.engine.storageFreeingNotice ?? "nil")")
                if restored {
                    try FileManager.default.removeItem(at: stateFile)
                    try saved.write(to: stateFile)
                    let reviews = reviewCount(h.root)
                    h.engine.reloadJournal()
                    XCTAssertNil(h.engine.journal.storageLockPending, "\(name): recorded once the state file is back")
                    XCTAssertEqual(reviewCount(h.root), reviews + 1, name)
                }
                let lookups = h.radio.lookups.count
                if automatic {
                    h.engine.setAutomaticEnabled(true)
                    h.clock.date += 3600
                    h.engine.wakeAutomatic(.launch)
                }
                try await f.until("\(name): a search starts") {
                    if !automatic { h.engine.syncNow() }
                    return h.radio.lookups.count > lookups
                }
                XCTAssertEqual(h.radio.lookups.count, lookups + 1, name)
                f.connect()
                XCTAssertEqual(h.engine.phase, .checkingStatus, "\(name): an ordinary capture, not a check")
                let notice = h.engine.storageFreeingNotice
                f.reply(oldest: 37)
                f.deliverAndStop(oldest: 37)
                XCTAssertNotEqual(h.engine.phase, .freeing, "\(name): no reservation while the coordinator is faulted")
                try await f.until("\(name): the sync finished") { h.engine.phase == .idle }
                // Still broken, the lock's own retry rewrites the notice; otherwise nothing replaces it.
                if restored { XCTAssertEqual(h.engine.storageFreeingNotice, notice, "\(name): the notice is kept") }
                XCTAssertEqual(h.engine.lastOutcome?.result, .complete, name)
                XCTAssertTrue(h.engine.storagePending, "\(name): the storage request is kept")
                if !restored { XCTAssertNotNil(h.engine.journal.storageLockPending, "\(name): the journal lock survives the capture") }
                XCTAssertEqual(f.writes, [32, 36], "\(name): no storage-free command")
                guard restored, !automatic else { continue }
                let copy = try copyOf(h.root, "faulted-relaunch")
                defer { try? FileManager.default.removeItem(at: copy) }
                let r = try StorageSyncFixture(root: copy, date: h.clock.date)
                defer { r.h.close() }
                if r.h.engine.phase != .idle { r.h.engine.cancel() }
                try await r.until("\(name): relaunched idle") { r.h.engine.phase == .idle }
                let relaunched = r.h.radio.lookups.count
                try await r.until("\(name): the relaunch's Sync now searches") {
                    r.h.engine.syncNow()
                    return r.h.radio.lookups.count > relaunched
                }
                r.connect()
                try await r.until("\(name): the relaunch checks the pending write") { r.h.engine.phase == .freeing }
                r.h.radio.drop()
                try await r.until("\(name): relaunch idle") { r.h.engine.phase == .idle }
                XCTAssertEqual(r.writes, [], "\(name): nothing freed after the relaunch")
            }
        }
    }

    /// Codex P3 (eleventh review): the owner's Sync now, kept while a lock blocks the check, stays the owner's. Once the
    /// lock is cleared from the journal, the next chance to check, here the end of an export, dispatches it at once
    /// without waiting out the backoff of a failed automatic attempt.
    func testOwnersKeptRequestIsDispatchedWhenAnExportEnds() async throws {
        let services = AutomationSpy()
        let policy = FaultPolicy()
        let f = try StorageSyncFixture(services: services, policy: policy)
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        try await f.passFirstTrial()
        h.engine.setAutomaticStorageFreeing(true)
        h.engine.setAutomaticEnabled(true)
        try await pendingWrite(f)
        // The coordinator records the lock, but the journal keeps it: the check stays blocked.
        try h.store.deferStorageLock("Synthetic lock")
        policy.failJournal = true
        h.engine.reloadJournal()
        XCTAssertNotNil(h.engine.journal.storageLockPending)
        // An automatic attempt, an ordinary capture while the lock blocks the check, fails and backs off.
        var lookups = h.radio.lookups.count
        h.clock.date += 3600
        h.engine.wakeAutomatic(.launch)
        try await f.until("an automatic capture searches") { h.radio.lookups.count > lookups }
        f.connect()
        h.radio.drop()
        try await f.until("the automatic attempt ended") { h.engine.phase == .idle }
        XCTAssertTrue(services.state.retryAt.map { $0 > h.clock.date } == true, "a backoff is pending")
        lookups = h.radio.lookups.count
        try await f.until("the owner's ordinary capture searches") {
            h.engine.syncNow()
            return h.radio.lookups.count > lookups
        }
        h.engine.cancel()
        try await f.until("cancelled") { h.engine.phase == .idle }
        policy.failJournal = false
        h.engine.reloadJournal()
        XCTAssertNil(h.engine.journal.storageLockPending, "cleared")
        let before = h.radio.lookups.count
        let documents = h.root.appending(path: "Documents")
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        h.engine.exportArchive(documents: documents)
        try await f.until("the owner's check is dispatched") { h.radio.lookups.count > before }
        f.connect()
        try await f.until("the pending write is checked") { h.engine.phase == .freeing }
        h.radio.drop()
        try await f.until("idle") { h.engine.phase == .idle }
        XCTAssertEqual(f.writes, [32, 36])
    }

    /// Codex P1 (twelfth review): turning automatic freeing off fails twice, saving the setting and removing the
    /// permit, because the coordinator's directory is read-only. Once it is writable again, no Sync now in this process
    /// sends a storage-free command past the trial's page 32: the faulted coordinator refuses until a fresh launch.
    /// Needs a non-root user, for whom directory permissions apply.
    func testFailedTurnOffSendsNothingPastTheTrialInProcess() async throws {
        guard getuid() != 0 else { throw XCTSkip("Directory permissions do not bind the root user") }
        let f = try await qualifiedAutomatic()
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        let folder = h.archiveRoot.appending(path: "storage-freeing")
        XCTAssertEqual(chmod(folder.path, 0o555), 0)
        h.engine.setAutomaticStorageFreeing(false)
        XCTAssertEqual(chmod(folder.path, 0o755), 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appending(path: "owner-trial.permit").path),
                      "the permit survived")
        for tap in 1...2 {
            h.clock.date += 601
            let lookups = h.radio.lookups.count
            try await f.until("tap \(tap): searches") {
                h.engine.syncNow()
                return h.radio.lookups.count > lookups
            }
            f.connect()
            f.reply(oldest: 33)
            f.deliverAndStop(oldest: 33)
            try await f.until("tap \(tap): idle") { h.engine.phase == .idle }
            XCTAssertEqual(f.writes, [32], "tap \(tap): nothing past the trial")
        }
    }

    /// Codex P2 (eleventh review) and Gemini P1 (twelfth review): a lock an older build saved without an incident gets
    /// a new one, saved to the journal before it is reported. While the journal cannot be written nothing is reported,
    /// the permit is revoked and the lock stays pending, so retries write no review record. Once it can, the lock is
    /// recorded once. A second such lock with the same reason is a different incident and is recorded too.
    func testRetriedLockWithoutAnIncidentIsRecordedOnce() async throws {
        let policy = FaultPolicy()
        let f = try StorageSyncFixture(policy: policy)
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        try await f.passFirstTrial()
        let before = reviewCount(h.root)
        func saveLegacyLock() throws {
            var legacy = h.engine.journal
            legacy.storageLockPending = "Synthetic incident from an older build"
            legacy.storageLockIncident = nil
            try JSONEncoder.keeper.encode(legacy).write(to: h.engine.journalURL)
        }
        try saveLegacyLock()
        policy.failJournal = true
        for _ in 0..<5 { h.engine.reloadJournal() }
        XCTAssertNotNil(h.engine.journal.storageLockPending)
        XCTAssertNil(h.engine.journal.storageLockIncident, "the older form")
        XCTAssertEqual(reviewCount(h.root), before, "nothing reported without a saved incident")
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.archiveRoot.appending(path: "storage-freeing/owner-trial.permit").path),
                       "the permit is revoked meanwhile")
        policy.failJournal = false
        h.engine.reloadJournal()
        XCTAssertNil(h.engine.journal.storageLockPending)
        XCTAssertEqual(reviewCount(h.root), before + 1, "recorded once")
        XCTAssertEqual(h.engine.storageFreeingNotice?.contains("could not be"), false,
                       "the lock's own notice replaces the failure: \(h.engine.storageFreeingNotice ?? "nil")")
        assertLocked(h, "Synthetic incident from an older build")
        try saveLegacyLock()
        h.engine.reloadJournal()
        XCTAssertNil(h.engine.journal.storageLockPending)
        XCTAssertEqual(reviewCount(h.root), before + 2, "the same reason, a different incident")
    }

    /// Codex P2 (eleventh review): a trial chosen from the journal in memory, while the journal on disk holds a lock
    /// the coordinator cannot record, does not start: the reload comes first, then the eligibility check.
    func testTrialIsCheckedAgainstTheReloadedJournal() async throws {
        let f = try StorageSyncFixture()
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        try await f.initialSync()
        XCTAssertTrue(h.engine.canStartStorageTrial, "selectable from the journal in memory")
        try breakCoordinatorSaves(h)
        var locked = h.engine.journal
        locked.storageLockPending = "Synthetic lock found on reload"
        locked.storageLockIncident = UUID()
        try JSONEncoder.keeper.encode(locked).write(to: h.engine.journalURL)
        h.engine.startStorageTrial()
        XCTAssertEqual(h.engine.phase, .idle, "no trial started")
        XCTAssertNotNil(h.engine.journal.storageLockPending)
        XCTAssertFalse(h.engine.canStartStorageTrial)
        h.engine.syncNow()
        f.connect()
        f.reply(oldest: 1)
        f.deliverAndStop(oldest: 1)
        try await f.until("the sync finished") { h.engine.phase == .idle }
        XCTAssertEqual(f.writes, [], "nothing freed")
    }

    /// Gemini Low 1 (thirteenth review): a coordinator state save fails while it records a lock. Once the state file is
    /// back the lock is recorded and cleared, but the faulted coordinator offers no supervised trial until a relaunch.
    func testFaultedCoordinatorOffersNoTrial() async throws {
        let f = try StorageSyncFixture()
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        try await f.passFirstTrial()
        let stateFile = h.archiveRoot.appending(path: "storage-freeing/state.json")
        let saved = try Data(contentsOf: stateFile)
        try breakCoordinatorSaves(h)
        try h.store.deferStorageLock("Synthetic lock")
        h.engine.reloadJournal()
        XCTAssertNotNil(h.engine.journal.storageLockPending)
        try FileManager.default.removeItem(at: stateFile)
        try saved.write(to: stateFile)
        h.engine.reloadJournal()
        XCTAssertNil(h.engine.journal.storageLockPending, "recorded")
        XCTAssertFalse(h.engine.storagePending)
        XCTAssertFalse(h.engine.canStartStorageTrial, "faulted until a relaunch")
    }

    /// Codex P2 (thirteenth review): the coordinator records a lock's incident, removing it from the journal fails, and
    /// the review record is then damaged (truncated to nothing, or corrupt). Once the journal can be written, the damaged
    /// record is set aside with its bytes kept, a valid one replaces it, the lock clears once, and a new supervised
    /// trial can start, as on `main`.
    func testDamagedReviewRecordIsSetAsideAndTheLockClearsOnce() async throws {
        for damage in [Data(), Data("{\"trunc".utf8)] {
            let name = damage.isEmpty ? "truncated" : "corrupt"
            let policy = FaultPolicy()
            let f = try StorageSyncFixture(policy: policy)
            defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
            let h = f.h
            try await f.passFirstTrial()
            let folder = h.archiveRoot.appending(path: "storage-freeing")
            let incident = UUID()
            let review = folder.appending(path: "review-\(incident.uuidString).json")
            try h.store.deferStorageLock("Synthetic incident", incident: incident)
            policy.failJournal = true
            h.engine.reloadJournal()
            XCTAssertNotNil(h.engine.journal.storageLockPending, name)
            XCTAssertTrue(FileManager.default.fileExists(atPath: review.path), "\(name): recorded")
            try damage.write(to: review)
            policy.failJournal = false
            for _ in 0..<5 { h.engine.reloadJournal() }
            XCTAssertNil(h.engine.journal.storageLockPending, "\(name): the lock clears")
            XCTAssertFalse(try JSONDecoder().decode(String.self, from: Data(contentsOf: review)).isEmpty, name)
            let aside = try FileManager.default.contentsOfDirectory(atPath: folder.path)
                .filter { $0.hasPrefix(review.lastPathComponent + ".quarantine-") }
            XCTAssertEqual(aside.count, 1, "\(name): set aside once")
            XCTAssertEqual(try aside.first.map { try Data(contentsOf: folder.appending(path: $0)) }, damage, "\(name): its bytes kept")
            XCTAssertTrue(h.engine.canStartStorageTrial, "\(name): a new supervised trial can start")
            let lookups = h.radio.lookups.count
            h.engine.startStorageTrial()
            try await f.until("\(name): the trial searches") { h.radio.lookups.count > lookups }
            h.engine.cancel()
            try await f.until("\(name): cancelled") { h.engine.phase == .idle }
        }
    }

    /// Codex P2 (thirteenth review): a lock from an older build gets its incident saved, and that journal's rename lands
    /// but its directory sync fails. The incident read back is not reported until it is durable, so a power loss back to
    /// the last durable journal, without it, never leaves a record for an incident the journal no longer names. Repeated
    /// three times, nothing is recorded; once the directory syncs, the lock is recorded once.
    func testIncidentVisibleBeforeItsDirectorySyncIsNotReported() async throws {
        struct DirectorySyncFailed: Error {}
        let f = try StorageSyncFixture()
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        try await f.passFirstTrial()
        let before = reviewCount(h.root)
        var legacy = h.engine.journal
        legacy.storageLockPending = "Synthetic incident from an older build"
        legacy.storageLockIncident = nil
        let durable = try JSONEncoder.keeper.encode(legacy)
        try durable.write(to: h.engine.journalURL)
        h.store.directorySyncFault = { throw DirectorySyncFailed() }
        for round in 1...3 {
            h.engine.reloadJournal()
            XCTAssertNotNil(try JSONDecoder.keeper.decode(SyncJournal.self, from: Data(contentsOf: h.engine.journalURL)).storageLockIncident,
                            "round \(round): the incident is visible")
            h.engine.reloadJournal()
            XCTAssertEqual(reviewCount(h.root), before, "round \(round): nothing recorded")
            XCTAssertNotNil(h.engine.journal.storageLockPending, "round \(round)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: h.archiveRoot.appending(path: "storage-freeing/owner-trial.permit").path),
                           "round \(round): the permit is revoked meanwhile")
            try durable.write(to: h.engine.journalURL)
        }
        h.store.directorySyncFault = nil
        h.engine.reloadJournal()
        XCTAssertNil(h.engine.journal.storageLockPending)
        XCTAssertEqual(reviewCount(h.root), before + 1, "recorded once")
        assertLocked(h, "Synthetic incident from an older build")
    }

    /// Codex Low (thirteenth review): Sync now reloads the journal during an export and finds a stopped record. It is
    /// retired only when the export ends, and nothing syncs before then. Codex P2 (fourteenth review): the owner's tap is
    /// kept, so the export's end starts exactly one ordinary lookup for it, as `main` honours the tap, whether automatic
    /// sync is off or on. A reload alone (Retry) during the export starts nothing; the export's end still retires.
    func testStoppedRecordIsRetiredWhenTheExportEnds() async throws {
        for (automatic, tap) in [(false, true), (true, true), (false, false)] {
            let name = "\(automatic ? "automatic sync on" : "automatic sync off"), \(tap ? "Sync now" : "a journal reload only")"
            let work = BufferedWork()
            let f = try StorageSyncFixture(work: work)
            defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
            let h = f.h
            try await f.initialSync()
            h.engine.setAutomaticEnabled(automatic)
            // Turning automatic sync on searches at once; that attempt is not the one under test.
            if h.engine.phase != .idle { h.engine.cancel() }
            try await f.until("\(name): idle") { h.engine.phase == .idle }
            var stopped = h.engine.journal
            let window = SyncWindow(oldest: 100, newest: 105, session: 5, freePages: 94, totalPages: 100)
            stopped.active = SyncRecord(id: UUID(), peripheral: device, window: window, started: .distantPast, batchMayBeActive: false)
            try JSONEncoder.keeper.encode(stopped).write(to: h.engine.journalURL)
            let documents = h.root.appending(path: "Documents")
            try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
            try await f.until("\(name): other work finished") { !h.engine.maintainingStorage && h.engine.phase == .idle }
            let lookups = h.radio.lookups.count
            work.hold = true
            h.engine.exportArchive(documents: documents)
            XCTAssertTrue(h.engine.exporting, h.engine.exportMessage ?? "nil")
            if tap { h.engine.syncNow() } else { h.engine.reloadJournal() }
            XCTAssertNotNil(h.engine.journal.active, "\(name): kept during the export")
            XCTAssertEqual(h.engine.phase, .idle, name)
            XCTAssertEqual(h.radio.lookups.count, lookups, "\(name): nothing synced during the export")
            work.drain()
            XCTAssertFalse(h.engine.exporting, name)
            XCTAssertNil(h.engine.journal.active, "\(name): retired when the export ended")
            for _ in 0..<20 { await Task.yield() }
            let expected = lookups + (tap ? 1 : 0)
            XCTAssertEqual(h.radio.lookups.count, expected, "\(name): exactly one lookup for a kept tap, none without")
            XCTAssertEqual(h.engine.phase, tap ? .finding : .idle, name)
            h.engine.cancel()
            try await f.until("\(name): cancelled") { h.engine.phase == .idle }
            XCTAssertEqual(h.radio.lookups.count, expected, name)
        }
    }

    /// Codex P2 (fifteenth review): the owner's Sync now kept during an export is dropped when the owner leaves Keeper,
    /// so no lookup starts after the export; and a retirement that fails when the export ends keeps the tap, so Retry,
    /// once it retires the record, starts exactly one lookup for it.
    func testKeptTapIsDroppedOnDepartureAndKeptThroughRetry() async throws {
        for departure in [true, false] {
            let name = departure ? "the owner left" : "retirement failed, then Retry"
            let work = BufferedWork()
            let policy = FaultPolicy()
            let f = try StorageSyncFixture(work: work, policy: policy)
            defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
            let h = f.h
            try await f.initialSync()
            var stopped = h.engine.journal
            let window = SyncWindow(oldest: 100, newest: 105, session: 5, freePages: 94, totalPages: 100)
            stopped.active = SyncRecord(id: UUID(), peripheral: device, window: window, started: .distantPast, batchMayBeActive: false)
            try JSONEncoder.keeper.encode(stopped).write(to: h.engine.journalURL)
            let documents = h.root.appending(path: "Documents")
            try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
            try await f.until("\(name): other work finished") { !h.engine.maintainingStorage && h.engine.phase == .idle }
            let lookups = h.radio.lookups.count
            work.hold = true
            h.engine.exportArchive(documents: documents)
            XCTAssertTrue(h.engine.exporting, name)
            h.engine.syncNow()
            XCTAssertNotNil(h.engine.journal.active, "\(name): kept during the export")
            if departure { h.engine.setStorageForeground(false) } else { policy.failJournal = true }
            work.drain()
            for _ in 0..<20 { await Task.yield() }
            XCTAssertEqual(h.radio.lookups.count, lookups, "\(name): no lookup when the export ends")
            XCTAssertEqual(h.engine.phase, .idle, name)
            if departure {
                XCTAssertNil(h.engine.journal.active, "\(name): retired")
                h.engine.setStorageForeground(true)
                h.engine.launch()
                for _ in 0..<20 { await Task.yield() }
                XCTAssertEqual(h.radio.lookups.count, lookups, "\(name): nothing on return either")
                continue
            }
            XCTAssertNotNil(h.engine.journal.active, "\(name): not retired yet")
            XCTAssertNotNil(h.engine.journalProblem, name)
            policy.failJournal = false
            h.engine.reloadJournal()
            h.engine.launch()
            for _ in 0..<20 { await Task.yield() }
            XCTAssertNil(h.engine.journal.active, "\(name): retired by Retry")
            XCTAssertEqual(h.radio.lookups.count, lookups + 1, "\(name): exactly one lookup for the kept tap")
            h.engine.cancel()
            try await f.until("\(name): cancelled") { h.engine.phase == .idle }
            h.engine.reloadJournal()
            h.engine.launch()
            for _ in 0..<20 { await Task.yield() }
            XCTAssertEqual(h.radio.lookups.count, lookups + 1, "\(name): spent once")
        }
    }

    /// Round 17 (`main` parity, the owner's decision): a lock found on a journal reload during an export is applied at
    /// once, as on `main`: the review record is written, the permit revoked and nothing stays pending. A relaunch
    /// finds the recorder no longer qualified.
    func testLockFoundDuringAnExportIsAppliedAtOnce() async throws {
        let work = BufferedWork()
        let f = try StorageSyncFixture(work: work)
        let root = f.h.root
        defer { try? FileManager.default.removeItem(at: root) }
        let h = f.h
        try await f.passFirstTrial()
        let before = reviewCount(h.root)
        var locked = h.engine.journal
        locked.storageLockPending = "Synthetic lock found during an export"
        locked.storageLockIncident = UUID()
        try JSONEncoder.keeper.encode(locked).write(to: h.engine.journalURL)
        let documents = h.root.appending(path: "Documents")
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        try await f.until("other work finished") { !h.engine.maintainingStorage && h.engine.phase == .idle }
        work.hold = true
        h.engine.exportArchive(documents: documents)
        XCTAssertTrue(h.engine.exporting)
        h.engine.reloadJournal()
        XCTAssertNil(h.engine.journal.storageLockPending, "applied during the export")
        XCTAssertEqual(reviewCount(h.root), before + 1, "recorded at once")
        XCTAssertFalse(FileManager.default.fileExists(atPath: permit(h).path), "the permit is revoked at once")
        XCTAssertFalse(h.engine.storageTrialPassed)
        assertLocked(h, "Synthetic lock found during an export")
        work.drain()
        XCTAssertFalse(h.engine.exporting)
        h.engine.reloadJournal()
        XCTAssertEqual(reviewCount(h.root), before + 1, "exactly once")
        let date = h.clock.date
        h.close()
        let reopened = try StorageSyncFixture(root: root, date: date)
        defer { reopened.h.close() }
        XCTAssertFalse(reopened.h.engine.storageTrialPassed, "not qualified after reopening")
    }

    /// Gemini Low (fifteenth review): "Choose a different Pendant" while a stopped record waits for an export to end
    /// would connect and then fail to start its batch. The choice is refused until the export ends; after the record
    /// is retired, the same choice connects and syncs.
    func testChoosingAPendantWaitsForADeferredRetirement() async throws {
        let work = BufferedWork()
        let f = try StorageSyncFixture(work: work)
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        try await f.initialSync()
        var stopped = h.engine.journal
        let window = SyncWindow(oldest: 100, newest: 105, session: 5, freePages: 94, totalPages: 100)
        stopped.active = SyncRecord(id: UUID(), peripheral: device, window: window, started: .distantPast, batchMayBeActive: false)
        try JSONEncoder.keeper.encode(stopped).write(to: h.engine.journalURL)
        let documents = h.root.appending(path: "Documents")
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        try await f.until("other work finished") { !h.engine.maintainingStorage && h.engine.phase == .idle }
        work.hold = true
        h.engine.exportArchive(documents: documents)
        h.engine.reloadJournal()
        XCTAssertNotNil(h.engine.journal.active, "kept during the export")
        h.engine.chooseDifferentPendant()
        XCTAssertEqual(h.engine.phase, .idle, "no choice while the record waits")
        work.drain()
        XCTAssertNil(h.engine.journal.active, "retired when the export ended")
        h.engine.chooseDifferentPendant()
        XCTAssertEqual(h.engine.phase, .choosing)
        f.connect()
        f.reply(oldest: 1)
        XCTAssertEqual(h.engine.phase, .receiving, "the batch starts")
        f.deliverAndStop(oldest: 1)
        try await f.until("the sync finished") { h.engine.phase == .idle }
        XCTAssertEqual(h.engine.lastOutcome?.result, .complete)
    }

    /// Round 17 (`main` parity, the owner's decision): a sync runs during an export, and its connection drops
    /// mid-preflight with a message still open, a storage anomaly. As on `main`, the coordinator records the lock and
    /// revokes the permit at once, during the export; `journalFails` is Codex's P1 (seventeenth review), with every
    /// sync journal write failing meanwhile, which the coordinator's lock never needs. A relaunch finds the recorder
    /// no longer qualified.
    func testAnomalyDuringAnExportRevokesThePermitAtOnce() async throws {
        for journalFails in [false, true] {
            let name = journalFails ? "journal writes fail" : "journal writes work"
            let work = BufferedWork()
            let policy = FaultPolicy()
            let f = try StorageSyncFixture(work: work, policy: policy)
            let root = f.h.root
            defer { try? FileManager.default.removeItem(at: root) }
            let h = f.h
            try await f.passFirstTrial()
            let before = reviewCount(h.root)
            let documents = h.root.appending(path: "Documents")
            try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
            try await f.until("\(name): other work finished") { !h.engine.maintainingStorage && h.engine.phase == .idle }
            XCTAssertTrue(FileManager.default.fileExists(atPath: permit(h).path), name)
            work.hold = true
            h.engine.exportArchive(documents: documents)
            XCTAssertTrue(h.engine.exporting, name)
            h.clock.date += 601
            h.engine.syncNow()
            f.connect()
            f.reply(oldest: 33)
            XCTAssertEqual(h.engine.phase, .checkingStatus, "\(name): the preflight waits for the archive")
            policy.failJournal = journalFails
            h.radio.notify(fragment(700, 0, 2, Data([1])))
            h.radio.drop()
            for _ in 0..<20 { await Task.yield() }
            XCTAssertTrue(h.engine.exporting, name)
            XCTAssertFalse(FileManager.default.fileExists(atPath: permit(h).path), "\(name): revoked during the export")
            XCTAssertEqual(reviewCount(h.root), before + 1, "\(name): recorded during the export")
            XCTAssertFalse(h.engine.storageTrialPassed, name)
            assertLocked(h, "1 unfinished message(s)", name)
            policy.failJournal = false
            try await f.until("\(name): idle") { work.drain(); return h.engine.phase == .idle }
            XCTAssertFalse(h.engine.exporting, name)
            XCTAssertEqual(reviewCount(h.root), before + 1, "\(name): recorded once")
            let date = h.clock.date
            h.close()
            let reopened = try StorageSyncFixture(root: root, date: date)
            defer { reopened.h.close() }
            XCTAssertFalse(reopened.h.engine.storageTrialPassed, "\(name): not qualified after reopening")
            XCTAssertFalse(FileManager.default.fileExists(atPath: permit(reopened.h).path), name)
            XCTAssertEqual(reviewCount(root), before + 1, "\(name): one incident")
        }
    }

    /// Codex P2 (seventeenth review): an anomaly with no coordinator yet. Its lock's journal rename lands but the
    /// directory sync fails, and removing the permit fails too, so the lock is also kept in memory. Both name the same
    /// incident, so the coordinator installed when the archive opens leaves exactly one review record.
    func testLockWhoseJournalSyncFailsIsOneIncident() async throws {
        struct DirectorySyncFailed: Error {}
        let (crash, date) = try await sweepBatch(holding: notification([archivePage(33)]))
        defer { crash.removeCopies() }
        let source = try XCTUnwrap(crash.points.first { $0.label.contains("gate set, START confirmed, released") })
        let copy = try copyOf(source.root, "one incident")
        defer { try? FileManager.default.removeItem(at: copy) }
        let before = reviewCount(copy)
        let revoker = FailureSwitch()
        let revoke: @MainActor @Sendable () throws -> Void = {
            if revoker.failing { throw CocoaError(.fileWriteNoPermission) }
        }
        let work = BufferedWork()
        work.hold = true
        let r = try StorageSyncFixture(root: copy, work: work, date: date, cold: true, revokePermit: revoke)
        defer { r.h.close() }
        let h = r.h
        r.connect()
        XCTAssertEqual(h.radio.commands.last, .stopBatch)
        h.store.directorySyncFault = { throw DirectorySyncFailed() }
        revoker.failing = true
        h.radio.notify(malformedFragment())
        let onDisk = try JSONDecoder.keeper.decode(SyncJournal.self, from: Data(contentsOf: h.engine.journalURL))
        XCTAssertNotNil(onDisk.storageLockIncident, "the rename landed")
        XCTAssertFalse(h.engine.canStartStorageTrial)
        h.store.directorySyncFault = nil
        revoker.failing = false
        if h.engine.phase != .idle { h.engine.cancel() }
        work.drain()
        try await r.until("the archive opened") { work.drain(); return h.engine.library != nil && h.engine.phase == .idle }
        h.engine.reloadJournal()
        h.engine.reloadJournal()
        assertLocked(h, "Invalid Pendant fragment")
        XCTAssertNil(h.engine.journal.storageLockPending)
        XCTAssertEqual(reviewCount(copy), before + 1, "one incident, one review record")
    }

    /// Round 17 (`main` parity): with automatic freeing on, a sync during an export that ends with a confirmed stop
    /// opens its reservation, as without an export.
    func testStopDuringAnExportReservesAsOnMain() async throws {
        for exporting in [false, true] {
            let name = exporting ? "during an export" : "control"
            let work = ExportHeldWork()
            let f = try StorageSyncFixture(work: work)
            defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
            let h = f.h
            try await f.passFirstTrial()
            h.engine.setAutomaticStorageFreeing(true)
            let documents = h.root.appending(path: "Documents")
            try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
            try await f.until("\(name): other work finished") { !h.engine.maintainingStorage && h.engine.phase == .idle }
            if exporting {
                work.holdNext = true
                h.engine.exportArchive(documents: documents)
                XCTAssertTrue(h.engine.exporting, name)
            }
            h.clock.date += 601
            h.engine.syncNow()
            f.connect()
            f.reply(oldest: 33)
            h.radio.send(.payload(notification((33...f.high).map { archivePage($0) })))
            XCTAssertEqual(h.engine.phase, .stopping, name)
            h.radio.send(.wrote(.stopBatch))
            work.hold = true
            f.reply(oldest: 33)
            XCTAssertEqual(h.engine.phase, .freeing, "\(name): a confirmed stop reserves")
            h.engine.cancel()
            try await f.until("\(name): idle") { work.drain(); return h.engine.phase == .idle }
            work.release()
            XCTAssertFalse(h.engine.exporting, name)
        }
    }

    func testEarlyInspectionLeavesArchiveWritableUntilConfirmedIngestion() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let library = try XCTUnwrap(h.engine.library)
        _ = try library.ingest(archivePage(33), device: device)
        let primary = try XCTUnwrap(library.storageEntries.first { $0.index == 33 })
        let primaryURL = h.archiveRoot.appending(path: primary.rawPath)
        let damagedPrimary = Data("damaged synthetic primary".utf8)
        try damagedPrimary.write(to: primaryURL)
        let clean = archivePage(32)
        let conflict = archivePage(33, fill: 0xEE)
        let conflictFile = h.archiveRoot.appending(path: "conflicts/33-\(KeeperArchive.hash(conflict)).page")

        h.radio.startResponse = .held
        startSync(h, oldest: 32, newest: 100)
        h.radio.send(.payload(notification([clean, conflict])))
        XCTAssertNil(h.engine.journal.active?.startConfirmed)
        XCTAssertEqual(library.state, .ready, "early inspection must leave archive state alone")
        XCTAssertFalse(library.storageEntries.contains { $0.index == 32 })
        XCTAssertFalse(FileManager.default.fileExists(atPath: conflictFile.path))

        h.radio.respondToStart(.success)
        let archived = try XCTUnwrap(library.storageEntries.first { $0.index == 32 })
        XCTAssertEqual(try Data(contentsOf: h.archiveRoot.appending(path: archived.rawPath)), clean)
        XCTAssertEqual(try Data(contentsOf: conflictFile), conflict)
        XCTAssertEqual(try Data(contentsOf: primaryURL), damagedPrimary)
        XCTAssertEqual(library.state, .faulted(.integrity), "confirmed ingestion still reports the corrupt primary")
    }

    func testHeldAnomalyEnvelopeIsPreservedOnReplayWithoutCoordinator() async throws {
        let page = archivePage(5)
        let wrongSession = scalar(2, 9) + page.dropFirst(2)
        let anomalies = [
            (page: page, evidenceIndex: 5, reason: "Page 5 outside 33–100"),
            (page: wrongSession, evidenceIndex: 0, reason: "Unexpected page 5, session 9"),
        ]
        for anomaly in anomalies {
            for coordinatorRecovers in [false, true] {
                let h = try Harness()
                defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
                h.engine.makeFreeing = { _, _ in throw CocoaError(.fileReadCorruptFile) }
                h.engine.setStorageForeground(true)
                h.engine.setProtectedDataAvailable(true)
                let delivery = notification([anomaly.page])
                let file = "unverified/\(anomaly.evidenceIndex)-\(KeeperArchive.hash(delivery)).page"

                h.radio.startResponse = .held
                startSync(h, oldest: 33, newest: 100)
                h.radio.send(.payload(delivery))
                let reason = try XCTUnwrap(h.engine.journal.storageLockPending)
                XCTAssertTrue(reason.contains(anomaly.reason), reason)
                let incident = try XCTUnwrap(h.engine.journal.storageLockIncident)
                XCTAssertNil(h.engine.journal.active?.startConfirmed)

                if coordinatorRecovers {
                    h.engine.makeFreeing = { library, notify in
                        try KeeperFreeing(archive: library.archive, verifyAudio: { _ in false }, prepareBackup: {}, notify: notify)
                    }
                    h.engine.setProtectedDataAvailable(true)
                    XCTAssertNil(h.engine.journal.storageLockPending, "the coordinator applied the deferred lock")
                    assertLocked(h, reason)
                    XCTAssertEqual(lockReasons(h).count, 1)
                }
                XCTAssertTrue(evidence(h).isEmpty, "evidence cannot be written before START confirmation")

                h.radio.respondToStart(.success)
                XCTAssertTrue(h.engine.library?.storageEntries.contains { $0.index == 5 } == true)
                XCTAssertEqual(evidence(h).filter { $0.hasPrefix("unverified/") }, [file])
                XCTAssertEqual(try Data(contentsOf: h.archiveRoot.appending(path: file)), delivery)
                if coordinatorRecovers {
                    XCTAssertNil(h.engine.journal.storageLockPending)
                    assertLocked(h, reason)
                    XCTAssertEqual(lockReasons(h).count, 1, "replay did not report a second lock")
                } else {
                    XCTAssertEqual(h.engine.journal.storageLockPending, reason)
                    XCTAssertEqual(h.engine.journal.storageLockIncident, incident, "replay did not raise another incident")
                }
            }
        }
    }

    // MARK: PR #30 nineteenth review: an anomaly locks on arrival, as on main

    /// Nineteenth review (`main` parity): every delivery `main` examines on arrival is examined on arrival here too, even
    /// while it is held before its START is confirmed. An anomaly revokes the permit on disk and locks storage freeing
    /// before the next radio step, whatever any later journal write says. The replay after START is confirmed does not
    /// report it again.
    func testHeldAnomalyRevokesThePermitBeforeTheNextRadioStep() async throws {
        var wrongSession = scalar(2, 9)
        wrongSession.append(archivePage(40).dropFirst(2)) // `archivePage` starts with session 3, two bytes.
        var unverified = realPage(40, session: 3, boundary: 9)
        unverified[unverified.count - 1] = 2
        for site in ["conflicting page", "unverified page", "page below the window", "wrong-session page",
                     "two held copies that differ", "invalid fragment"] {
            let f = try await qualifiedAutomatic()
            defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
            let h = f.h
            h.clock.date += 601
            h.radio.startResponse = .held
            h.engine.syncNow()
            f.connect()
            f.reply(oldest: 33, newest: site == "two held copies that differ" ? 105 : nil)
            XCTAssertEqual(h.engine.phase, .receiving, site)
            XCTAssertNil(h.engine.journal.active?.startConfirmed, "\(site): START unconfirmed")
            XCTAssertTrue(FileManager.default.fileExists(atPath: permit(h).path), site)
            switch site {
            case "conflicting page": h.radio.send(.payload(notification([archivePage(33, fill: 0xEE)])))
            case "unverified page": h.radio.send(.payload(notification([unverified])))
            case "page below the window": h.radio.send(.payload(notification([archivePage(5)])))
            case "wrong-session page": h.radio.send(.payload(notification([wrongSession])))
            case "two held copies that differ":
                h.radio.send(.payload(notification([archivePage(102)])))
                XCTAssertTrue(FileManager.default.fileExists(atPath: permit(h).path), "\(site): one copy alone is no anomaly")
                h.radio.send(.payload(notification([archivePage(102, fill: 0xEE)])))
            default: h.radio.notify(malformedFragment())
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: permit(h).path), "\(site): revoked on arrival")
            XCTAssertFalse(h.engine.storageTrialPassed, site)
            XCTAssertNil(h.engine.journal.active?.startConfirmed, "\(site): before any later radio step")
            // The replay once START is confirmed reports nothing again.
            let reviews = reviewCount(h.root)
            h.radio.respondToStart(.success)
            XCTAssertEqual(h.engine.journal.active?.startConfirmed, true, site)
            XCTAssertEqual(reviewCount(h.root), reviews, "\(site): reported once")
            finishStop(f, newest: site == "two held copies that differ" ? 105 : nil)
            try await f.until("\(site): idle") { h.engine.phase == .idle }
        }
    }

    /// Cancels the attempt and answers its STOP with the OFF status, so it ends.
    private func finishStop(_ f: StorageSyncFixture, newest: UInt32? = nil) {
        f.h.engine.cancel()
        guard f.h.engine.phase == .stopping else { return }
        f.h.radio.send(.wrote(.stopBatch))
        f.reply(oldest: 33, newest: newest)
    }

    /// Relaunches a copy of a process's files, as after a crash, once it has settled.
    private func relaunch(_ root: URL, date: Date, _ name: String) async throws -> StorageSyncFixture {
        let r = try StorageSyncFixture(root: root, date: date)
        try await r.until("\(name): launched") {
            r.h.engine.library != nil && !r.h.engine.maintainingStorage && [.idle, .finding].contains(r.h.engine.phase)
        }
        if r.h.engine.phase != .idle { r.h.engine.cancel() }
        try await r.until("\(name): idle") { r.h.engine.phase == .idle }
        return r
    }

    /// Codex P1s (nineteenth review): a conflicting page 33 arrives before START is confirmed, and the process ends. The
    /// copy of its journal then loses the record that held the batch (`active` removed), or keeps only recognised keys
    /// that wrongly release it (`startConfirmed` renamed to `verified` or `holdLocked` in a snapshot taken after START was
    /// confirmed, before the replay), or is an older journal that kept `holdLocked` without its lock. As on `main`, the
    /// permit was revoked when the conflict arrived, so each relaunch finds the recorder not qualified, and nothing is
    /// freed.
    func testConflictBeforeACrashLocksWhateverTheJournalSays() async throws {
        for damage in ["active removed", "startConfirmed renamed to verified", "startConfirmed renamed to holdLocked",
                       "older journal: holdLocked without its lock"] {
            let f = try await qualifiedAutomatic()
            defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
            let h = f.h
            var snapshot: URL?
            defer { snapshot.map { try? FileManager.default.removeItem(at: $0) } }
            let afterConfirmation = damage.hasPrefix("startConfirmed")
            h.store.afterCommit = { journal in
                guard afterConfirmation, snapshot == nil, journal.active?.startConfirmed == true else { return }
                snapshot = try? self.copyOf(h.root, "confirmed")
            }
            h.clock.date += 601
            h.radio.startResponse = .held
            h.engine.syncNow()
            f.connect()
            f.reply(oldest: 33)
            h.radio.send(.payload(notification([archivePage(33, fill: 0xEE)])))
            if afterConfirmation { h.radio.respondToStart(.success) } else { snapshot = try copyOf(h.root, "held") }
            let copy = try XCTUnwrap(snapshot, damage)
            let url = copy.appending(path: "Support/sync-journal.json")
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            var active = object["active"] as? [String: Any] ?? [:]
            switch damage {
            case "active removed": object.removeValue(forKey: "active")
            case "older journal: holdLocked without its lock":
                active["holdLocked"] = true
                object["active"] = active
                object.removeValue(forKey: "storageLockPending")
                object.removeValue(forKey: "storageLockIncident")
            default:
                let value = active.removeValue(forKey: "startConfirmed")
                active[damage.hasSuffix("verified") ? "verified" : "holdLocked"] = value
                object["active"] = active
            }
            XCTAssertEqual(SyncJournalStore.unrecognisedKeys(in: try JSONSerialization.data(withJSONObject: object)), [],
                           "\(damage): only recognised keys")
            try JSONSerialization.data(withJSONObject: object).write(to: url)
            let r = try await relaunch(copy, date: h.clock.date, damage)
            defer { r.h.close() }
            XCTAssertFalse(r.h.engine.storageTrialPassed, "\(damage): not qualified after relaunch")
            XCTAssertFalse(FileManager.default.fileExists(atPath: permit(r.h).path), "\(damage): no permit")
            if damage == "active removed" {
                r.h.engine.syncNow()
                r.connect()
                r.reply(oldest: 33)
                r.deliverAndStop(oldest: 33)
                try await r.until("\(damage): the sync finished") { r.h.engine.phase == .idle }
                XCTAssertEqual(r.writes, [], "\(damage): no storage-free command")
            }
            finishStop(f)
            try await f.until("\(damage): idle") { h.engine.phase == .idle }
        }
    }

    // MARK: PR #30 eighteenth review: journal damage that still decodes fails closed for storage freeing

    /// A qualified recorder with automatic freeing on, its journal replaced by `damage` of `journal` (as JSON), then
    /// reopened. Returns the reopened fixture once any pending lock is recorded, and the review count before.
    private func reopenDamaged(_ name: String, _ journal: (SyncJournal) -> SyncJournal,
                               _ damage: (inout [String: Any]) -> Void) async throws -> (StorageSyncFixture, Int) {
        let root: URL, date: Date, before: Int
        do {
            // Scoped, so this process's archive and coordinator are released before the relaunch.
            let f = try StorageSyncFixture()
            defer { f.h.close() }
            let h = f.h
            try await f.passFirstTrial()
            h.engine.setAutomaticStorageFreeing(true)
            try await f.until("\(name): other work finished") { !h.engine.maintainingStorage && h.engine.phase == .idle }
            XCTAssertTrue(h.engine.storageTrialPassed, name)
            before = reviewCount(h.root)
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder.keeper.encode(journal(h.engine.journal))) as? [String: Any])
            damage(&object)
            (root, date) = (h.root, h.clock.date)
            try JSONSerialization.data(withJSONObject: object).write(to: h.engine.journalURL)
        }
        let r = try StorageSyncFixture(root: root, date: date)
        try await r.until("\(name): launched") {
            r.h.engine.library != nil && !r.h.engine.maintainingStorage && !r.h.engine.journal.storageLockIsPending
                && [.idle, .finding].contains(r.h.engine.phase)
        }
        // Automatic sync searches at launch; the ordinary sync under test is the owner's own.
        if r.h.engine.phase != .idle { r.h.engine.cancel() }
        try await r.until("\(name): idle") { r.h.engine.phase == .idle }
        return (r, before)
    }

    /// An ordinary sync after reopening: it captures as usual and sends no storage-free command.
    private func assertOrdinarySyncCaptures(_ r: StorageSyncFixture, _ name: String) async throws {
        let h = r.h
        h.engine.syncNow()
        r.connect()
        r.reply(oldest: 33)
        r.deliverAndStop(oldest: 33)
        try await r.until("\(name): the sync finished") { h.engine.phase == .idle }
        XCTAssertEqual(h.engine.lastOutcome?.result, .complete, "\(name): captured")
        XCTAssertEqual(r.writes, [], "\(name): no storage-free command")
    }

    /// Codex P1 (eighteenth review): Keeper journals a lock and its incident, then ends before revoking the permit, and
    /// a bit flip changes one lock key's case (or the reason is missing outright). The JSON still decodes. Either
    /// surviving field keeps the lock: after
    /// reopening, the recorder is not qualified, the lock is recorded (under the surviving incident when it is the
    /// one left) and an ordinary sync captures and frees nothing.
    func testJournalLockMissingOneFieldStillLocks() async throws {
        for (flipped, dropped) in [("storageLockPending", false), ("storageLockIncident", false), ("storageLockPending", true)] {
            let name = "\(flipped) \(dropped ? "missing" : "case-flipped")"
            let incident = UUID()
            let (r, before) = try await reopenDamaged(name, { journal in
                var locked = journal
                locked.storageLockPending = "Synthetic lock journaled before the process ended"
                locked.storageLockIncident = incident
                return locked
            }, { object in
                let value = object.removeValue(forKey: flipped)
                // Missing outright leaves no unknown key: only the surviving incident shows the lock.
                if !dropped { object[flipped.prefix(1).uppercased() + flipped.dropFirst()] = value }
            })
            defer { r.h.close(); try? FileManager.default.removeItem(at: r.h.root) }
            let h = r.h
            XCTAssertFalse(h.engine.storageTrialPassed, "\(name): not qualified after reopening")
            XCTAssertFalse(FileManager.default.fileExists(atPath: permit(h).path), "\(name): the permit is revoked")
            XCTAssertEqual(reviewCount(h.root), before + 1, "\(name): recorded once")
            if flipped == "storageLockPending" {
                let review = h.archiveRoot.appending(path: "storage-freeing/review-\(incident.uuidString).json")
                XCTAssertTrue(FileManager.default.fileExists(atPath: review.path), "\(name): under the surviving incident")
            } else {
                assertLocked(h, "Synthetic lock journaled before the process ended", name)
            }
            try await assertOrdinarySyncCaptures(r, name)
        }
    }

    /// Eighteenth review: a key no build wrote, at the top level or in the active record, may be a lock or hold field
    /// whose name was damaged. A lock is recorded and the recorder is no longer qualified; ordinary capture goes on.
    func testUnrecognisedJournalKeyLocksAndCaptureGoesOn() async throws {
        for place in ["top level", "active record"] {
            let name = "unknown key at the \(place)"
            let (r, before) = try await reopenDamaged(name, { journal in
                var next = journal
                if place == "active record" {
                    let window = SyncWindow(oldest: 33, newest: 100, session: 3, freePages: 956, totalPages: 1024)
                    var record = SyncRecord(id: UUID(), peripheral: device, window: window, started: .distantPast, batchMayBeActive: false)
                    record.startConfirmed = true
                    record.verified = true
                    next.active = record
                }
                return next
            }, { object in
                if place == "top level" { object["storageLockPendinG"] = "flipped" } else {
                    var active = object["active"] as? [String: Any] ?? [:]
                    active["holdLockeD"] = false
                    object["active"] = active
                }
            })
            defer { r.h.close(); try? FileManager.default.removeItem(at: r.h.root) }
            let h = r.h
            XCTAssertNil(h.engine.journal.active, "\(name): a stopped record is retired as usual")
            XCTAssertFalse(h.engine.storageTrialPassed, "\(name): not qualified after reopening")
            XCTAssertEqual(reviewCount(h.root), before + 1, "\(name): recorded once")
            assertLocked(h, "does not recognise", name)
            try await assertOrdinarySyncCaptures(r, name)
        }
    }

    /// Eighteenth review: journals without damage raise no lock. A journal in `main`'s format (only its six keys), one
    /// written as this build and earlier rounds write it, and one with a stopped, verified record each load and keep
    /// the recorder qualified.
    func testJournalsWithoutDamageLoadWithoutALock() async throws {
        for format in ["main", "this build", "verified stopped record"] {
            let (r, before) = try await reopenDamaged(format, { journal in
                var next = journal
                if format == "verified stopped record" {
                    let window = SyncWindow(oldest: 33, newest: 100, session: 3, freePages: 956, totalPages: 1024)
                    var record = SyncRecord(id: UUID(), peripheral: device, window: window, started: .distantPast, batchMayBeActive: false)
                    record.startConfirmed = true
                    record.verified = true
                    next.active = record
                }
                return next
            }, { object in
                if format == "main" { object = object.filter { ["version", "pendant", "active", "history", "events", "outstanding"].contains($0.key) } }
            })
            defer { r.h.close(); try? FileManager.default.removeItem(at: r.h.root) }
            let h = r.h
            XCTAssertNil(h.engine.journal.active, format)
            XCTAssertTrue(h.engine.storageTrialPassed, "\(format): still qualified")
            XCTAssertEqual(reviewCount(h.root), before, "\(format): no lock")
            XCTAssertTrue(FileManager.default.fileExists(atPath: permit(h).path), format)
        }
    }

    /// Eighteenth review: the known keys are exactly what a fully populated journal encodes, so a field added later
    /// without its key fails closed in this test rather than in an owner's journal.
    func testJournalFieldKeysMatchTheEncoding() async throws {
        var journal = SyncJournal()
        journal.pendant = RememberedPendant(id: device, name: "Synthetic")
        let window = SyncWindow(oldest: 1, newest: 2, session: 3, freePages: 4, totalPages: 6)
        var record = SyncRecord(id: UUID(), peripheral: device, window: window, started: .distantPast, batchMayBeActive: true)
        record.startConfirmed = true
        record.verified = true
        record.holdLocked = true
        record.origin = .automatic
        journal.active = record
        journal.setAside = [record]
        journal.outstanding = []
        journal.storageLockPending = "Synthetic"
        journal.storageLockIncident = UUID()
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder.keeper.encode(journal)) as? [String: Any])
        XCTAssertEqual(Set(object.keys), SyncJournal.fieldKeys)
        XCTAssertEqual(Set((object["active"] as? [String: Any] ?? [:]).keys), SyncRecord.fieldKeys)
        XCTAssertEqual(Set((object["setAside"] as? [[String: Any]])?.first?.keys.map { $0 } ?? []), SyncRecord.fieldKeys)
        XCTAssertEqual(SyncJournalStore.unrecognisedKeys(in: try JSONEncoder.keeper.encode(journal)), [])
    }

    /// Gemini Low 1 (sixteenth review): the tap kept during an export is spent once the record it waited for is
    /// retired, even when its attempt ends at once (Bluetooth unavailable). A later export starts nothing.
    func testKeptTapIsSpentWhenItsAttemptEndsAtOnce() async throws {
        let work = BufferedWork()
        let f = try StorageSyncFixture(work: work)
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        try await f.initialSync()
        var stopped = h.engine.journal
        let window = SyncWindow(oldest: 100, newest: 105, session: 5, freePages: 94, totalPages: 100)
        stopped.active = SyncRecord(id: UUID(), peripheral: device, window: window, started: .distantPast, batchMayBeActive: false)
        try JSONEncoder.keeper.encode(stopped).write(to: h.engine.journalURL)
        let documents = h.root.appending(path: "Documents")
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        try await f.until("other work finished") { !h.engine.maintainingStorage && h.engine.phase == .idle }
        let lookups = h.radio.lookups.count
        work.hold = true
        h.engine.exportArchive(documents: documents)
        h.engine.syncNow()
        let off = "Bluetooth is off or unavailable."
        h.radio.unavailable = off
        work.drain()
        XCTAssertNil(h.engine.journal.active, "retired")
        XCTAssertEqual(h.engine.message, off, "the kept tap's one attempt")
        XCTAssertEqual(h.engine.phase, .idle)
        h.radio.unavailable = nil
        work.hold = true
        h.engine.exportArchive(documents: documents)
        work.drain()
        h.engine.launch()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(h.radio.lookups.count, lookups, "no second attempt")
        XCTAssertEqual(h.engine.phase, .idle)
    }

    /// Codex P2 (sixteenth review): the sync journal never keeps an unbounded lock reason for every retry to publish.
    func testJournalKeepsABoundedLockReason() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        try h.store.deferStorageLock(String(repeating: "\u{1}", count: 100_000))
        let saved = try XCTUnwrap(h.store.journal.storageLockPending)
        XCTAssertLessThanOrEqual(saved.unicodeScalars.count, 4096 + 32)
        XCTAssertTrue(saved.hasSuffix("[reason truncated]"))
    }

    /// Codex 2 (tenth review): the coordinator records a pending lock, but removing it from the sync journal fails. Each
    /// retry repeats only that removal: the lock is recorded once, under its incident, however often it is retried.
    /// The failure is reported, and the lock stays pending until the journal can be written.
    func testRetriedLockWhoseJournalClearFailsIsRecordedOnce() async throws {
        let policy = FaultPolicy()
        let f = try StorageSyncFixture(policy: policy)
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        try await f.passFirstTrial()
        let before = reviewCount(h.root)
        try h.store.deferStorageLock("Synthetic incident")
        policy.failJournal = true
        for _ in 0..<5 { h.engine.reloadJournal() }
        XCTAssertEqual(reviewCount(h.root), before + 1, "recorded once")
        XCTAssertNotNil(h.engine.journal.storageLockPending, "only the journal update is retried")
        XCTAssertTrue(h.engine.storageFreeingNotice?.contains("sync journal could not be updated") == true,
                      h.engine.storageFreeingNotice ?? "nil")
        XCTAssertFalse(h.engine.storageTrialPassed)
        policy.failJournal = false
        h.engine.reloadJournal()
        XCTAssertNil(h.engine.journal.storageLockPending)
        XCTAssertEqual(reviewCount(h.root), before + 1)
        assertLocked(h, "Synthetic incident")
    }

    /// Tenth review, the first fault swept: a supervised trial wrote through page 32 and the process died after any
    /// journal write of the run. The relaunch's coordinator opens but can never record a lock. Every point retires its
    /// record; where a lock is pending, Sync now is still an ordinary capture that completes; nothing is freed.
    func testRelaunchSweepOverAnInterruptedTrialWithAnUnrecordableLock() async throws {
        let f = try StorageSyncFixture()
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        try await f.initialSync()
        let crash = CrashPoints()
        defer { crash.removeCopies() }
        crash.root = h.root
        h.store.afterCommit = { crash.record($0) }
        crash.enabled = true
        let pre = try await f.reachPrewrite(oldest: 1, trial: true)
        h.radio.send(.statusWritten(pre))
        f.reply(oldest: 1)
        try await f.until("trial submission") { f.writes == [32] }
        h.radio.send(.storageFreeWritten)
        let post = try await f.waitForGET(after: Int(pre))
        h.radio.send(.statusWritten(post))
        f.reply(oldest: 33)
        try await f.until("trial observation") { h.engine.phase == .receiving }
        f.deliverAndStop(oldest: 33)
        try await f.until("qualified") { h.engine.phase == .idle && h.engine.storageTrialPassed }
        crash.enabled = false
        h.store.afterCommit = nil
        let date = h.clock.date
        var table: [String] = []
        for point in crash.points {
            let name = point.label
            let copy = try copyOf(point.root, "trial-sweep")
            defer { try? FileManager.default.removeItem(at: copy) }
            let r = try StorageSyncFixture(root: copy, date: date, locked: true)
            defer { r.h.close() }
            let rh = r.h
            installCoordinatorThatCannotRecord(rh)
            rh.engine.setProtectedDataAvailable(true)
            try await relaunchCleanup(r)
            if rh.engine.phase != .idle { rh.engine.cancel() }
            try await r.until("\(name): idle") { rh.engine.phase == .idle }
            XCTAssertNil(rh.engine.journal.active, "\(name): retired")
            let pending = rh.engine.journal.storageLockPending != nil
            let reconciling = rh.engine.storagePending
            if pending {
                XCTAssertFalse(rh.engine.canStartStorageTrial, "\(name): no trial")
                let lookups = rh.radio.lookups.count
                rh.engine.syncNow()
                XCTAssertEqual(rh.radio.lookups.count, lookups + 1, "\(name): an ordinary capture searches")
                guard rh.radio.lookups.count == lookups + 1 else { continue }
                r.connect()
                r.reply(oldest: 33)
                r.deliverAndStop(oldest: 33)
                try await r.until("\(name): the sync finished") { rh.engine.phase == .idle }
                XCTAssertEqual(rh.engine.lastOutcome?.result, .complete, name)
                XCTAssertFalse(rh.engine.storageTrialPassed, "\(name): locked")
                XCTAssertEqual(rh.engine.storagePending, reconciling, "\(name): the storage request is kept")
            }
            if pending || !reconciling {
                rh.engine.setAutomaticStorageFreeing(true)
                try await nextDecisions(r)
            }
            XCTAssertEqual(r.writes, [], "\(name): no storage-free command past page 32")
            table.append("\(name): lock pending \(pending), request pending \(reconciling)")
        }
        print("SWEEP interrupted trial:", table)
        XCTAssertTrue(table.contains { $0.contains("lock pending true, request pending true") },
                      "a point with both a lock and a storage request pending: \(table)")
    }

    /// Tenth review, the second fault swept: a relaunch from every crash point of the conflicting batch while the sync
    /// journal cannot be written, retried four times. Each lock is recorded at most once; once writes work again every
    /// point ends locked with nothing freed past page 32 and no further review record for the same lock.
    func testRelaunchSweepWithAJournalThatCannotBeUpdatedRecordsEachLockOnce() async throws {
        let (crash, date) = try await sweepBatch(holding: notification([archivePage(33), archivePage(33, fill: 0xEE)]))
        defer { crash.removeCopies() }
        var table: [String] = []
        for point in crash.points {
            let name = point.label
            let copy = try copyOf(point.root, "clear-sweep")
            defer { try? FileManager.default.removeItem(at: copy) }
            let before = reviewCount(copy)
            let policy = FaultPolicy()
            policy.failJournal = true
            let r = try StorageSyncFixture(root: copy, date: date, policy: policy)
            defer { r.h.close() }
            let h = r.h
            if h.engine.phase != .idle { h.engine.cancel() }
            try await r.until("\(name): idle") { h.engine.phase == .idle }
            for _ in 0..<4 { h.engine.reloadJournal() }
            let added = reviewCount(copy) - before
            XCTAssertLessThanOrEqual(added, 1, "\(name): each lock recorded once")
            policy.failJournal = false
            if h.engine.journalProblem != nil {
                h.engine.reloadJournal()
                h.engine.launch()
            }
            if h.engine.journal.active?.batchMayBeActive == true {
                if h.engine.phase == .idle { h.engine.stopInterruptedSync() }
                try await relaunchCleanup(r)
            }
            if h.engine.phase != .idle { h.engine.cancel() }
            try await r.until("\(name): idle again") { h.engine.phase == .idle }
            XCTAssertNil(h.engine.journal.active, "\(name): retired")
            XCTAssertNil(h.engine.journal.storageLockPending, "\(name): recorded and cleared")
            XCTAssertEqual(reviewCount(copy) - before, added, "\(name): no second record once writes work")
            try await assertEndsLocked(r, name)
            table.append("\(name): \(added) record")
        }
        print("SWEEP journal update fails:", table)
        XCTAssertTrue(table.contains { $0.hasSuffix("1 record") }, table.description)
    }

    /// Gemini (tenth review): a damaged permit (a directory, a symbolic link, a dangling one) with no lock pending. As on
    /// `main`, no coordinator opens over it, so no recovery trial can start and nothing is written under the storage
    /// folder, not even a temporary; ordinary sync completes.
    func testNoTrialStartsOverADamagedPermit() async throws {
        let f = try StorageSyncFixture()
        defer { try? FileManager.default.removeItem(at: f.h.root) }
        try await f.initialSync()
        let date = f.h.clock.date
        f.h.close()
        for kind in ["directory", "symbolic link", "dangling symbolic link"] {
            let copy = try copyOf(f.h.root, "trial-over-damage")
            defer { try? FileManager.default.removeItem(at: copy) }
            let entry = copy.appending(path: "Support/Archive/storage-freeing/owner-trial.permit")
            try? FileManager.default.removeItem(at: entry)
            switch kind {
            case "directory": _ = try damagePermit(in: copy)
            case "symbolic link":
                let target = copy.appending(path: "elsewhere")
                try Data("owner-trial-v1".utf8).write(to: target)
                try FileManager.default.createSymbolicLink(at: entry, withDestinationURL: target)
            default: try FileManager.default.createSymbolicLink(at: entry, withDestinationURL: copy.appending(path: "missing"))
            }
            let r = try StorageSyncFixture(root: copy, date: date)
            defer { r.h.close() }
            let h = r.h
            XCTAssertNil(h.engine.journal.storageLockPending, kind)
            // The launch's own automatic sync is not under test here.
            if h.engine.phase != .idle { h.engine.cancel() }
            try await r.until("\(kind): idle") { h.engine.phase == .idle }
            XCTAssertFalse(h.engine.canStartStorageTrial, "\(kind): no trial")
            h.engine.startStorageTrial()
            XCTAssertEqual(h.engine.phase, .idle, "\(kind): no trial started")
            h.engine.syncNow()
            r.connect()
            r.reply(oldest: 1)
            r.deliverAndStop(oldest: 1)
            try await r.until("\(kind): the sync finished") { h.engine.phase == .idle }
            XCTAssertEqual(h.engine.lastOutcome?.result, .complete, kind)
            XCTAssertFalse(h.engine.storagePending, "\(kind): no storage request")
            XCTAssertEqual(r.writes, [], kind)
            let folder = copy.appending(path: "Support/Archive/storage-freeing")
            XCTAssertEqual(((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
                .filter { $0.hasPrefix(".pending-") }, [], "\(kind): no temporary left behind")
        }
    }

    /// Gemini (tenth review): OFF for a released record while both the anomaly's journal write and the permit revoker
    /// still fail. The lock exists only in memory, so the gate stays; once the journal can be written, the next OFF
    /// saves the lock, clears the gate, and the coordinator records it.
    func testOffWhileTheJournalAndTheRevokerBothFailKeepsTheGate() async throws {
        let (crash, date) = try await sweepBatch(holding: notification([archivePage(33)]))
        defer { crash.removeCopies() }
        let source = try XCTUnwrap(crash.points.first { $0.label.contains("gate set, START confirmed, released") })
        let copy = try copyOf(source.root, "both-fail")
        defer { try? FileManager.default.removeItem(at: copy) }
        let revoker = FailureSwitch()
        let revoke: @MainActor @Sendable () throws -> Void = {
            if revoker.failing { throw CocoaError(.fileWriteNoPermission) }
        }
        let policy = SwitchablePolicy()
        let work = BufferedWork()
        work.hold = true
        let r = try StorageSyncFixture(root: copy, work: work, date: date, policy: policy, cold: true, revokePermit: revoke)
        defer { r.h.close() }
        let h = r.h
        r.connect()
        XCTAssertEqual(h.radio.commands.last, .stopBatch)
        policy.failing = true
        revoker.failing = true
        h.radio.notify(malformedFragment())
        XCTAssertNil(h.engine.journal.storageLockPending, "the journal write failed")
        XCTAssertEqual(h.engine.journal.active?.batchMayBeActive, true)
        if h.engine.phase == .idle { h.engine.stopInterruptedSync() }
        try await relaunchCleanup(r, mayFail: true)
        XCTAssertEqual(h.engine.journal.active?.batchMayBeActive, true, "the gate stays while the lock is only in memory")
        XCTAssertFalse(h.engine.canStartStorageTrial)
        policy.failing = false
        try await r.until("ready for cleanup") { h.engine.phase == .idle || h.engine.phase == .finding }
        if h.engine.phase == .idle { h.engine.stopInterruptedSync() }
        try await relaunchCleanup(r)
        XCTAssertNil(h.engine.journal.active, "retired once the lock is saved")
        work.drain()
        try await r.until("the coordinator records the lock") { h.engine.journal.storageLockPending == nil }
        assertLocked(h, "Invalid Pendant fragment")
        XCTAssertFalse(h.engine.storageTrialPassed)
    }

    /// Gemini (ninth review, Low 1): OFF arrives while a multipart message that was unfinished when START was confirmed
    /// is still open, so the hold's release was never queued. The gate clear does not wait for it: the hold is locked
    /// before the gate clears.
    func testOffBeforeAnAwaitedMessageCompletesLocksBeforeTheGateClears() async throws {
        final class Log { var journals: [SyncJournal] = [] }
        let f = try await qualifiedAutomatic()
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        h.engine.setAutomaticStorageFreeing(false)
        let log = Log()
        h.store.afterCommit = { log.journals.append($0) }
        h.clock.date += 601
        h.radio.startResponse = .held
        h.engine.syncNow()
        f.connect()
        f.reply(oldest: 33)
        let body = notification([archivePage(33)])
        h.radio.notify(fragment(805, 0, 2, Data(body.prefix(body.count - 1))))
        h.radio.respondToStart(.success)
        XCTAssertEqual(h.engine.journal.active?.held, true, "the release awaits the unfinished message")
        XCTAssertEqual(h.engine.phase, .receiving)
        h.engine.cancel()
        XCTAssertEqual(h.engine.phase, .stopping)
        h.radio.send(.wrote(.stopBatch))
        f.reply(oldest: 33)
        try await f.until("the batch ended") { h.engine.phase == .idle }
        h.store.afterCommit = nil
        let cleared = try XCTUnwrap(log.journals.first { $0.active?.startConfirmed == true && $0.active?.batchMayBeActive == false })
        XCTAssertEqual(cleared.active?.holdLocked, true, "locked before the gate cleared")
        assertLocked(h, "A batch was never verified")
        XCTAssertFalse(h.engine.storageTrialPassed)
    }

    /// Gemini (ninth review, Low 2): an anomaly with no coordinator whose lock reached neither the journal nor the
    /// permit is kept in memory. The coordinator installed when the archive opens records it, without waiting for a
    /// gate clear or retirement to drain it.
    func testLockKeptInMemoryIsRecordedByTheNextCoordinator() async throws {
        let (crash, date) = try await sweepBatch(holding: notification([archivePage(33)]))
        defer { crash.removeCopies() }
        let source = try XCTUnwrap(crash.points.first { $0.label.contains("gate set, START confirmed, released") })
        let copy = try copyOf(source.root, "memory")
        defer { try? FileManager.default.removeItem(at: copy) }
        let revoker = FailureSwitch()
        let revoke: @MainActor @Sendable () throws -> Void = {
            if revoker.failing { throw CocoaError(.fileWriteNoPermission) }
        }
        let policy = SwitchablePolicy()
        let work = BufferedWork()
        work.hold = true
        let r = try StorageSyncFixture(root: copy, work: work, date: date, policy: policy, cold: true, revokePermit: revoke)
        defer { r.h.close() }
        let h = r.h
        r.connect()
        XCTAssertEqual(h.radio.commands.last, .stopBatch)
        policy.failing = true
        revoker.failing = true
        h.radio.notify(malformedFragment())
        XCTAssertNil(h.engine.journal.storageLockPending, "the journal write failed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: permit(h).path), "the revoker failed")
        XCTAssertEqual(h.engine.journal.active?.batchMayBeActive, true, "no OFF: nothing settled the hold")
        // Retry while both still fail: the attempt to apply it fails, and the lock stays in memory.
        if h.engine.phase != .idle { h.engine.cancel() }
        try await r.until("idle") { h.engine.phase == .idle }
        h.engine.reloadJournal()
        XCTAssertNil(h.engine.journal.storageLockPending)
        XCTAssertFalse(h.engine.canStartStorageTrial)
        policy.failing = false
        work.drain()
        try await r.until("the archive opened") { h.engine.library != nil }
        assertLocked(h, "Invalid Pendant fragment")
        XCTAssertFalse(FileManager.default.fileExists(atPath: permit(h).path), "the coordinator revoked the permit")
        XCTAssertFalse(h.engine.storageTrialPassed)
    }

    /// Ninth review, Codex 2: at relaunch the journal reads, but writing the hold's lock fails (a full disk). That is
    /// not an unreadable journal: the validated record still drives the cleanup STOP, at launch and on an explicit
    /// cleanup, as on `main`. The lock is kept in memory (and the permit revoked); the gate stays until it is saved.
    func testFullJournalAtRelaunchStillSendsTheCleanupStop() async throws {
        let (crash, date) = try await sweepBatch(holding: notification([archivePage(33), archivePage(33, fill: 0xEE)]))
        defer { crash.removeCopies() }
        let source = try XCTUnwrap(crash.points.first { $0.label.contains("gate set, START confirmed, held") })
        let copy = try copyOf(source.root, "full")
        defer { try? FileManager.default.removeItem(at: copy) }
        let policy = FaultPolicy()
        policy.failJournal = true
        let r = try StorageSyncFixture(root: copy, date: date, policy: policy)
        defer { r.h.close() }
        let h = r.h
        XCTAssertNil(h.engine.journalProblem, "the journal was read: \(h.engine.message)")
        XCTAssertTrue(h.engine.recoveryNeeded)
        XCTAssertNotEqual(h.engine.journal.active?.holdLocked, true, "the lock's write failed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: permit(h).path), "the permit is revoked instead")
        XCTAssertFalse(h.engine.storageTrialPassed)
        XCTAssertFalse(h.engine.canStartStorageTrial, "storage freeing blocked")
        r.connect()
        XCTAssertEqual(h.radio.commands.last, .stopBatch, "STOP at launch")
        h.radio.send(.wrote(.stopBatch))
        r.reply(oldest: 33)
        try await r.until("the cleanup ends") { h.engine.phase == .idle || h.engine.phase == .finding }
        XCTAssertEqual(h.engine.journal.active?.batchMayBeActive, true, "the gate stays until the lock is saved")
        XCTAssertNil(h.engine.journalProblem)
        if h.engine.phase != .idle { h.engine.cancel() }
        try await r.until("idle") { h.engine.phase == .idle }
        let stops = h.radio.commands.filter { $0 == .stopBatch }.count
        h.engine.stopInterruptedSync()
        r.connect()
        XCTAssertEqual(h.radio.commands.filter { $0 == .stopBatch }.count, stops + 1, "STOP on an explicit cleanup")
        // Space again: the next OFF saves the lock, clears the gate and retires the record.
        policy.failJournal = false
        h.radio.send(.wrote(.stopBatch))
        r.reply(oldest: 33)
        try await r.until("retired") { h.engine.journal.active == nil }
        assertLocked(h, "A batch was never verified", "full journal")
        try await assertEndsLocked(r, "full journal")
    }

    /// Ninth review: a relaunch from every crash point of the conflicting batch with a damaged permit, once with the
    /// permit set aside and once with every revocation failing and no coordinator able to open. Cleanup always
    /// finishes, and nothing is freed past page 32.
    func testRelaunchSweepWithADamagedPermitEndsLocked() async throws {
        let (crash, date) = try await sweepBatch(holding: notification([archivePage(33), archivePage(33, fill: 0xEE)]))
        defer { crash.removeCopies() }
        var table: [String] = []
        for point in crash.points {
            for renameFails in [false, true] {
                let name = "\(point.label), \(renameFails ? "rename fails" : "set aside")"
                let copy = try copyOf(point.root, "damaged-sweep")
                defer { try? FileManager.default.removeItem(at: copy) }
                let entry = try damagePermit(in: copy)
                let archiveRoot = copy.appending(path: "Support/Archive")
                let revoke: @MainActor @Sendable () throws -> Void
                if renameFails { revoke = { throw CocoaError(.fileWriteNoPermission) } }
                else { revoke = { try KeeperFreeing.revokePermit(in: archiveRoot) } }
                let work = BufferedWork()
                work.hold = true
                let r = try StorageSyncFixture(root: copy, work: work, date: date, cold: true, revokePermit: revoke)
                defer { r.h.close() }
                let h = r.h
                if renameFails { h.engine.makeFreeing = { _, _ in throw CocoaError(.fileReadCorruptFile) } }
                try await relaunchCleanup(r)
                XCTAssertNotEqual(h.engine.journal.active?.batchMayBeActive, true, "\(name): the gate cleared")
                XCTAssertNil(h.engine.journalProblem, name)
                work.drain()
                try await r.until("\(name): archive open") { h.engine.library != nil }
                if renameFails {
                    if h.engine.phase != .idle { h.engine.cancel() }
                    try await r.until("\(name): idle") { h.engine.phase == .idle }
                    XCTAssertNil(h.engine.journal.active, "\(name): retired")
                    XCTAssertFalse(h.engine.storageTrialPassed, name)
                    h.engine.setAutomaticStorageFreeing(true)
                    try await nextDecisions(r)
                    XCTAssertEqual(r.writes, [], "\(name): no storage-free command past page 32")
                    XCTAssertEqual(try Data(contentsOf: entry.appending(path: "kept")), Data("kept".utf8), "\(name): kept")
                } else {
                    try await r.until("\(name): recorded") { h.engine.journal.storageLockPending == nil }
                    XCTAssertNil(h.engine.journal.active, "\(name): retired")
                    // Where the original run had already recorded its lock nothing is pending, so nothing touches the
                    // directory: the coordinator simply opens locked on it.
                    var isDirectory: ObjCBool = false
                    if FileManager.default.fileExists(atPath: entry.path, isDirectory: &isDirectory) {
                        XCTAssertTrue(isDirectory.boolValue, "\(name): left as it was")
                        XCTAssertEqual(try Data(contentsOf: entry.appending(path: "kept")), Data("kept".utf8), name)
                    }
                    XCTAssertFalse(h.engine.storageTrialPassed, "\(name): locked until a new trial")
                    h.engine.setAutomaticStorageFreeing(true)
                    try await nextDecisions(r)
                    XCTAssertEqual(r.writes, [], "\(name): no storage-free command past page 32")
                    XCTAssertTrue(quarantined(h).allSatisfy { FileManager.default.fileExists(atPath: $0.appending(path: "kept").path) },
                                  "\(name): kept")
                }
                table.append("\(name): pending \(h.engine.journal.storageLockPending != nil)")
            }
        }
        print("SWEEP damaged permit:", table)
    }

    /// Ninth review: a relaunch from every crash point of the conflicting batch while journal writes fail. A gated
    /// record still gets its cleanup STOP and keeps its gate; a stopped one waits behind Retry. Once writes work again,
    /// every point ends locked with nothing freed past page 32.
    func testRelaunchSweepWithAFullJournalEndsLocked() async throws {
        let (crash, date) = try await sweepBatch(holding: notification([archivePage(33), archivePage(33, fill: 0xEE)]))
        defer { crash.removeCopies() }
        var table: [String] = []
        for point in crash.points {
            let name = point.label
            let copy = try copyOf(point.root, "full-sweep")
            defer { try? FileManager.default.removeItem(at: copy) }
            let policy = FaultPolicy()
            policy.failJournal = true
            let r = try StorageSyncFixture(root: copy, date: date, policy: policy)
            defer { r.h.close() }
            let h = r.h
            let gated = h.engine.journal.active?.batchMayBeActive == true
            if gated {
                XCTAssertNil(h.engine.journalProblem, "\(name): not reported unreadable")
                XCTAssertTrue(h.engine.recoveryNeeded, name)
                r.connect()
                XCTAssertEqual(h.radio.commands.last, .stopBatch, "\(name): STOP at launch")
                h.radio.send(.wrote(.stopBatch))
                r.reply(oldest: 33)
                try await r.until("\(name): the cleanup ends") { h.engine.phase == .idle || h.engine.phase == .finding }
                XCTAssertEqual(h.engine.journal.active?.batchMayBeActive, true, "\(name): the gate stays")
            }
            XCTAssertFalse(h.engine.storageTrialPassed, "\(name): blocked while writes fail")
            policy.failJournal = false
            if h.engine.phase != .idle { h.engine.cancel() }
            try await r.until("\(name): idle") { h.engine.phase == .idle }
            if h.engine.journalProblem != nil {
                h.engine.reloadJournal()
                h.engine.launch()
            }
            if h.engine.journal.active?.batchMayBeActive == true {
                if h.engine.phase == .idle { h.engine.stopInterruptedSync() }
                try await relaunchCleanup(r)
            }
            XCTAssertNil(h.engine.journal.active, "\(name): retired")
            try await assertEndsLocked(r, name)
            table.append("\(name): gated \(gated)")
        }
        print("SWEEP full journal:", table)
    }

    /// The incoming page can arrive while the archive queue is busy. Keep the hold through START confirmation while
    /// the comparison is still queued. As soon as that comparison finds the conflict, revoke the permit. A process
    /// death before the result still locks at the next launch.
    func testHoldWaitsForTheReplayedPagesArchiveResults() async throws {
        let work = BufferedWork()
        let f = try StorageSyncFixture(work: work)
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        try await f.passFirstTrial()
        h.engine.setAutomaticStorageFreeing(false)
        h.clock.date += 601
        h.radio.startResponse = .held
        h.engine.syncNow()
        f.connect()
        f.reply(oldest: 33)
        work.hold = true
        h.radio.send(.payload(notification([archivePage(33, fill: 0xEE)])))
        XCTAssertTrue(FileManager.default.fileExists(atPath: permit(h).path), "the archive comparison is queued")
        h.radio.respondToStart(.success)
        XCTAssertEqual(h.engine.journal.active?.startConfirmed, true)
        XCTAssertTrue(lockReasons(h).isEmpty, "the conflict is not known before its archive result")
        XCTAssertEqual(h.engine.journal.active?.held, true, "the release waits for the archive results")
        let crash = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "PendantKeeper-crash-" + UUID().uuidString)
        try FileManager.default.copyItem(at: h.root, to: crash)
        defer { try? FileManager.default.removeItem(at: crash) }
        work.drain()
        assertLocked(h, "Conflicting archived bytes for page 33")
        XCTAssertFalse(FileManager.default.fileExists(atPath: permit(h).path), "revoked when the comparison found the conflict")
        XCTAssertEqual(h.engine.journal.active?.held, true, "never released after an anomaly")
        let r = try StorageSyncFixture(root: crash, date: h.clock.date)
        defer { r.h.close() }
        try await relaunchCleanup(r)
        try await assertEndsLocked(r, "a death before the archive result")
    }

    /// Seventh review, Codex 3 and Gemini 4: a START write that throws, or background time running out between the
    /// journal entry and the write, submits nothing. The hold is released, and the correlated, control-only OFF that the
    /// cleanup STOP asks for is not late traffic: qualification survives, as on `main`. A page arriving during that
    /// STOP still locks.
    func testStartWriteThatThrowsKeepsQualificationThroughTheOffReply() async throws {
        for (name, late) in [("START write throws", false), ("START write throws, page during the STOP", true),
                             ("background time ran out before the START write", false)] {
            let f = try await qualifiedAutomatic()
            defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
            let h = f.h
            h.clock.date += 601
            let starts = h.radio.commands.filter { $0 == .startBatch }.count
            if name.hasPrefix("background") { h.background.remainingBackgroundTime = 2 }
            else { h.radio.failingWrite = .startBatch }
            h.engine.syncNow()
            f.connect()
            f.reply(oldest: 33)
            h.background.remainingBackgroundTime = nil
            XCTAssertEqual(h.engine.phase, .stopping, name)
            XCTAssertEqual(h.radio.commands.filter { $0 == .startBatch }.count, starts, "\(name): no START was submitted")
            XCTAssertEqual(h.engine.journal.active?.held, false, "\(name): the hold is released")
            h.radio.send(.wrote(.stopBatch))
            if late { h.radio.send(.payload(notification([archivePage(33, fill: 0xEE)]))) }
            f.reply(oldest: 33)
            try await f.until("idle") { h.engine.phase == .idle }
            if late {
                XCTAssertFalse(h.engine.storageTrialPassed, "\(name): a page during the STOP locks")
                XCTAssertFalse(lockReasons(h).isEmpty, name)
            } else {
                XCTAssertTrue(h.engine.storageTrialPassed, "\(name): the OFF reply alone keeps qualification")
                XCTAssertEqual(lockReasons(h), [], name)
                try await nextAutomaticDecision(f)
                XCTAssertEqual(f.writes, [32, 36], name)
            }
        }
    }

    /// Sixth review, Codex 3: a malformed fragment held before START is confirmed is reported once, when it arrives.
    /// Its replay keeps only the evidence and the failure.
    func testHeldMalformedFragmentIsReportedOnce() async throws {
        let f = try StorageSyncFixture()
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        h.radio.startResponse = .held
        h.engine.syncNow()
        f.connect()
        f.reply(oldest: 1)
        func records() -> Int { lockReasons(h).filter { $0.contains("Invalid Pendant fragment") }.count }
        XCTAssertEqual(records(), 0)
        h.radio.notify(fragment(929, 8, 2, Data([3])))
        XCTAssertEqual(records(), 1)
        h.radio.respondToStart(.success)
        XCTAssertEqual(records(), 1, "the replay does not report it again")
        XCTAssertNotEqual(h.engine.phase, .receiving, "the replay still fails the attempt")
    }

    /// Fifth review, Gemini 2: the notification that crosses the early-traffic limit is consumed before the
    /// reassembler sees it. One that would complete, or would poison, a group already open therefore leaves the group
    /// open for the overflow to drop and report. Either way storage freeing locks.
    func testCrossingNotificationNeverCompletesOrPoisonsAnOpenGroup() async throws {
        let limit = SyncEngine.earlyTrafficLimit.notifications
        for crossing in ["completes the group", "poisons the group"] {
            let f = try StorageSyncFixture()
            defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
            let h = f.h
            h.radio.startResponse = .held
            h.engine.syncNow()
            f.connect()
            f.reply(oldest: 1, newest: 10)
            h.radio.notify(fragment(700, 0, 2, Data([1])))
            for _ in 0..<(limit - 1) { h.radio.notify(fragment(900, 0, 1, Data())) }
            XCTAssertEqual(h.engine.phase, .receiving, crossing)
            XCTAssertEqual(h.radio.unfinishedMessages.map(\.index), [700], crossing)
            h.radio.notify(fragment(700, crossing == "completes the group" ? 1 : 0, 2, Data([9])))
            XCTAssertEqual(h.engine.phase, .stopping, crossing)
            XCTAssertEqual(h.radio.droppedPartials.map(\.index), [700], "\(crossing): the open group was dropped and reported")
            assertLocked(h, "1 unfinished message(s)", crossing)
        }
    }

    /// Fifth review, Gemini 3: a message open when a pending write settles on a later connection. The reconciliation's
    /// commit refuses: the write is not recorded as confirmed and storage freeing locks.
    func testMessageOpenWhenAPendingWriteReconcilesLocks() async throws {
        let f = try await qualifiedAutomatic()
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        h.clock.date += 601
        let pre = try await f.reachPrewrite(oldest: 33, trial: false)
        h.radio.send(.statusWritten(pre))
        f.reply(oldest: 33)
        try await f.until("automatic submission") { f.writes == [32, 36] }
        h.radio.drop()
        try await f.until("disconnected") { h.engine.phase == .idle }
        XCTAssertTrue(h.engine.storagePending)
        let sent = h.radio.commands.count
        // The owner's Sync now checks the pending request once the interrupted storage job has unwound.
        try await f.until("reconciliation starts") { h.engine.syncNow(); return h.engine.phase != .idle }
        f.connect()
        let request = try await f.waitForGET(after: sent)
        h.radio.notify(fragment(851, 0, 2, Data([1])))
        h.radio.send(.statusWritten(request))
        f.reply(oldest: 37)
        try await f.until("settled") { !h.engine.storagePending && h.engine.phase == .idle }
        XCTAssertEqual(f.writes, [32, 36], "nothing is sent again")
        XCTAssertFalse(h.engine.storageTrialPassed, "locked until a new trial")
        assertLocked(h, "still open at the pending write's settlement")
    }

    /// Re-review finding 2 (Codex's replay probe): held malformed fragments replayed after the confirmation. The
    /// first stops the batch, the second fails the stop and schedules the cleanup reconnect; anything after that is
    /// dropped, and nothing replaces the scheduled cleanup, not even a live malformed fragment that fails the attempt
    /// again while disconnecting. STOP is sent once, the cleanup lookup starts after the link closes, and no page is
    /// archived. A fragment replayed while the confirmed batch receives or stops is kept as evidence, as live
    /// traffic is; a dropped one is not.
    func testReplayNeverCancelsTheScheduledCleanupReconnect() async throws {
        for (held, live) in [(2, false), (3, false), (2, true)] {
            let f = try StorageSyncFixture()
            defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
            let h = f.h
            let name = "\(held) held, live fragment while disconnecting: \(live)"
            h.radio.startResponse = .held
            h.radio.delaysDisconnect = true
            h.engine.syncNow()
            f.connect()
            f.reply(oldest: 1, newest: 10)
            let lookups = h.radio.lookups.count
            for n in 0..<held { h.radio.notify(malformedFragment(UInt8(n))) } // Distinct bytes, distinct evidence.
            XCTAssertEqual(h.engine.phase, .receiving, name)
            h.radio.respondToStart(.success)
            XCTAssertEqual(h.engine.phase, .disconnecting, name)
            XCTAssertEqual(h.engine.journal.active?.batchMayBeActive, true, name)
            if live { // A second `end` while the cleanup reconnect is scheduled.
                h.radio.notify(malformedFragment(9))
                XCTAssertEqual(h.engine.phase, .disconnecting, name)
            }
            XCTAssertEqual(h.radio.commands.filter { $0 == .stopBatch }.count, 1, "\(name): STOP sent once")
            XCTAssertEqual(evidence(h).filter { $0.hasPrefix("unverified/") }.count, live ? 3 : 2,
                           "\(name): a dropped held item kept nothing")
            h.radio.drop()
            XCTAssertEqual(h.engine.phase, .finding, "\(name): the scheduled cleanup reconnect runs")
            XCTAssertEqual(h.radio.lookups.count, lookups + 1, name)
            XCTAssertEqual(h.engine.library?.storageEntries.count, 0, name)
        }
    }

    private func evidence(_ h: Harness) -> [String] {
        ["unverified", "evidence-inventory/unverified"].flatMap { folder in
            ((try? FileManager.default.contentsOfDirectory(atPath: h.archiveRoot.appending(path: folder).path)) ?? []).map { folder + "/" + $0 }
        }
    }

    /// Follow-up finding 1: START is confirmed only by a successful GATT write response. A write error that arrives
    /// after the write was accepted stops the batch with nothing confirmed, and a page delivered after it is never
    /// archived. The OFF that follows opens no reservation.
    func testAsyncStartWriteErrorPersistsNothingAfterIt() async throws {
        // PR #30 Gemini 3: in its own fixture, a malformed fragment after the write error keeps nothing either.
        for malformed in [false, true] {
            let work = BufferedWork()
            let f = try StorageSyncFixture(work: work)
            defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
            let h = f.h
            h.radio.startResponse = .failure
            h.engine.syncNow()
            f.connect()
            f.reply(oldest: 1, newest: 10)
            XCTAssertEqual(h.radio.commands.last, .startBatch, "the write was accepted for sending")
            XCTAssertEqual(h.engine.journal.active?.startConfirmed, nil)
            if malformed {
                h.radio.respondToStart(.failure)
                XCTAssertEqual(h.engine.phase, .stopping)
                XCTAssertEqual(h.radio.commands.last, .stopBatch)
                h.radio.notify(malformedFragment()) // It fails the attempt, which reconnects to stop the batch.
                work.drain()
                XCTAssertEqual(evidence(h), [], "no unverified evidence after the write error")
                XCTAssertEqual(h.engine.library?.storageEntries.count, 0)
                XCTAssertNotEqual(h.engine.journal.active?.startConfirmed, true)
                continue
            }
            h.radio.send(.payload(notification([archivePage(1), archivePage(2)]))) // The write error arrives first.
            XCTAssertEqual(h.engine.phase, .stopping)
            XCTAssertEqual(h.radio.commands.last, .stopBatch)
            h.radio.send(.payload(notification([archivePage(3)])))
            XCTAssertEqual(work.pendingCount, 0, "nothing was submitted for capture")
            h.radio.send(.wrote(.stopBatch))
            work.hold = true
            f.reply(oldest: 1, newest: 10)
            XCTAssertNotEqual(h.engine.phase, .freeing)
            h.radio.send(.payload(notification([archivePage(4)])))
            work.drain()
            try await f.until("idle after the write error") { h.engine.phase == .idle }
            work.drain()
            XCTAssertEqual(h.engine.library?.storageEntries.count, 0)
            XCTAssertEqual(evidence(h), [])
            XCTAssertNil(h.engine.journal.active)
            XCTAssertTrue(f.writes.isEmpty)
        }
    }

    /// Follow-up finding 2: a storage-freeing follow-up observation whose START throws, with the trial's reservation
    /// still open. The cleanup OFF never selects `.freeing`, and a page delivered while the archive drains is not
    /// written, not even byte for byte as unverified evidence.
    func testFailedFollowUpStartWithAReservationPersistsNothing() async throws {
        // PR #30 Gemini 3: the START write throws, or (asynchronous) is accepted and then fails with held traffic.
        for asynchronous in [false, true] {
            let work = BufferedWork()
            let f = try StorageSyncFixture(work: work)
            defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
            let h = f.h
            try await f.initialSync()
            let pre = try await f.reachPrewrite(oldest: 1, trial: true)
            h.radio.send(.statusWritten(pre))
            f.reply(oldest: 1)
            try await f.until("trial submission") { f.writes == [32] }
            h.radio.send(.storageFreeWritten)
            let post = try await f.waitForGET(after: Int(pre))
            h.radio.send(.statusWritten(post))
            let archived = h.engine.library?.storageEntries.count
            let before = evidence(h)
            if asynchronous { h.radio.startResponse = .held } else { h.radio.failingWrite = .startBatch }
            f.reply(oldest: 33)
            if asynchronous {
                try await f.until("follow-up observation") { h.engine.phase == .receiving }
                XCTAssertEqual(h.radio.commands.last, .startBatch)
                h.radio.send(.payload(notification([archivePage(34, fill: 0xEE)]))) // Held, then discarded.
                h.radio.respondToStart(.failure)
            }
            try await f.until("follow-up stop") { h.engine.phase == .stopping }
            XCTAssertEqual(h.radio.commands.last, .stopBatch)
            h.radio.send(.wrote(.stopBatch))
            work.hold = true
            f.reply(oldest: 33)
            XCTAssertNotEqual(h.engine.phase, .freeing, "cleanup never selects storage freeing")
            h.radio.send(.payload(notification([archivePage(40)])))
            work.drain()
            try await f.until("idle after the failed follow-up") { h.engine.phase == .idle }
            work.drain()
            let name = "asynchronous: \(asynchronous)"
            XCTAssertEqual(h.engine.library?.storageEntries.count, archived, name)
            XCTAssertEqual(evidence(h), before, name)
            XCTAssertEqual(f.writes, [32], "\(name): no further storage-free write")
            XCTAssertFalse(h.engine.storageTrialPassed, name)
        }
    }

    /// Follow-up finding 3: a failed START, then a STOP that is never confirmed, so the attempt ends and reconnects
    /// to stop the interrupted batch. The unconfirmed START is on the journal entry, so a malformed fragment on the
    /// cleanup connection is not saved.
    func testCleanupReconnectAfterAFailedStartKeepsRefusingPersistence() async throws {
        // Separate fixtures: the malformed fragment fails the attempt, so each delivery gets a live cleanup connection.
        for malformed in [false, true] {
            let work = BufferedWork()
            let f = try StorageSyncFixture(work: work)
            defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
            let h = f.h
            h.radio.failingWrite = .startBatch
            h.engine.syncNow()
            f.connect()
            f.reply(oldest: 1, newest: 10)
            XCTAssertEqual(h.engine.phase, .stopping)
            h.scheduler.fire() // The STOP is never confirmed.
            XCTAssertEqual(h.engine.journal.active?.batchMayBeActive, true)
            XCTAssertNotEqual(h.engine.journal.active?.startConfirmed, true)
            XCTAssertEqual(h.engine.phase, .finding, "reconnecting to stop the interrupted batch")
            let commands = h.radio.commands.count
            f.connect()
            XCTAssertEqual(Array(h.radio.commands.dropFirst(commands)), [.stopBatch])
            XCTAssertEqual(h.engine.phase, .stoppingInterrupted, "delivered to a live cleanup connection")
            if malformed { h.radio.notify(malformedFragment()) }
            else {
                h.radio.send(.payload(notification([archivePage(2)])))
                XCTAssertEqual(h.engine.phase, .stoppingInterrupted)
            }
            work.drain()
            let name = "malformed: \(malformed)"
            XCTAssertEqual(evidence(h), [], name)
            XCTAssertEqual(h.engine.library?.storageEntries.count, 0, name)
            XCTAssertTrue(f.writes.isEmpty, name)
        }
    }

    /// Follow-up: no over-blocking. A batch whose START was acknowledged archives its pages, and a delivery after
    /// its STOP, during the storage-freeing session that follows (after its journal entry completed), is still kept
    /// as evidence, as on main.
    func testConfirmedBatchStillArchivesAndKeepsQuiescentEvidence() async throws {
        let work = BufferedWork()
        let f = try StorageSyncFixture(work: work)
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        h.engine.syncNow()
        f.connect()
        f.reply(oldest: 1)
        h.radio.send(.payload(notification((1...f.high).map { archivePage($0) })))
        XCTAssertEqual(h.engine.phase, .stopping, "every page arrived")
        h.radio.send(.wrote(.stopBatch))
        work.hold = true
        f.reply(oldest: 1)
        XCTAssertEqual(h.engine.phase, .freeing, "a confirmed batch opens its reservation")
        XCTAssertEqual(h.engine.journal.active?.startConfirmed, true)
        work.drain()
        XCTAssertNil(h.engine.journal.active, "the batch's entry has completed")
        XCTAssertEqual(h.engine.phase, .freeing)
        XCTAssertEqual(h.engine.library?.storageEntries.count, Int(f.high))
        h.radio.send(.payload(notification([archivePage(7)])))
        XCTAssertEqual(evidence(h).filter { $0.hasPrefix("unverified/") }.count, 1, "kept as evidence")
        try await f.until("idle") { h.engine.phase == .idle }
    }

    // MARK: PR #30 Gemini: held traffic in the follow-up observation, and late START responses

    /// `passFirstTrial` up to the storage-freeing follow-up observation, with that observation's START response held.
    private func reachHeldFollowUp(_ f: StorageSyncFixture) async throws {
        let h = f.h
        try await f.initialSync()
        let pre = try await f.reachPrewrite(oldest: 1, trial: true)
        h.radio.send(.statusWritten(pre))
        f.reply(oldest: 1)
        try await f.until("trial submission") { f.writes == [32] }
        h.radio.send(.storageFreeWritten)
        let post = try await f.waitForGET(after: Int(pre))
        h.radio.send(.statusWritten(post))
        h.radio.startResponse = .held
        f.reply(oldest: 33)
        try await f.until("follow-up observation") { h.engine.phase == .receiving }
        XCTAssertEqual(h.radio.commands.last, .startBatch)
    }

    /// Gemini 1(b): a notification that arrives before the follow-up observation's START response is held, then
    /// replayed through the live path once START is confirmed. It reaches `StorageFreeingBatch` and locks storage
    /// freeing: the trial does not pass and no further storage-free write is made.
    func testHeldFollowUpTrafficReachesTheObservationAndLocksStorageFreeing() async throws {
        var wrongSession = scalar(2, 9)
        wrongSession.append(archivePage(40).dropFirst(2)) // `archivePage` starts with session 3, two bytes.
        // The control holds nothing, so the held response alone does not lock storage freeing.
        for name in ["control", "redelivered page at or below upTo", "out-of-window page", "wrong-session page", "malformed envelope"] {
            let work = BufferedWork()
            let f = try StorageSyncFixture(work: work)
            defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
            let h = f.h
            try await reachHeldFollowUp(f)
            switch name {
            case "redelivered page at or below upTo": h.radio.send(.payload(notification([archivePage(5)])))
            case "out-of-window page": h.radio.send(.payload(notification([archivePage(150)])))
            case "wrong-session page": h.radio.send(.payload(notification([wrongSession])))
            case "malformed envelope": h.radio.notify(malformedFragment())
            default: break
            }
            XCTAssertEqual(h.engine.phase, .receiving, "\(name): held")
            XCTAssertNotEqual(h.engine.journal.active?.startConfirmed, true, name)
            h.radio.respondToStart(.success)
            XCTAssertEqual(h.engine.journal.active?.startConfirmed, true, name)
            if h.engine.phase == .receiving {
                h.radio.send(.payload(notification((33...f.high).map { archivePage($0) })))
            }
            XCTAssertEqual(h.engine.phase, .stopping, name)
            XCTAssertEqual(h.radio.commands.last, .stopBatch, name)
            h.radio.send(.wrote(.stopBatch))
            work.hold = true
            f.reply(oldest: 33)
            // `.freeing` only with a confirmed batch, a sound reservation, no anomaly and a stopped witness.
            if name == "control" { XCTAssertEqual(h.engine.phase, .freeing, name) }
            else { XCTAssertNotEqual(h.engine.phase, .freeing, "\(name): an observed anomaly never selects `.freeing`") }
            try await f.until("\(name): idle") { work.drain(); return h.engine.phase == .idle }
            if name == "control" {
                XCTAssertTrue(h.engine.storageTrialPassed, "the held response alone does not block the trial")
                continue
            }
            XCTAssertFalse(h.engine.storageTrialPassed, name)
            XCTAssertEqual(f.writes, [32], "\(name): no storage-free write over the observed anomaly")
            XCTAssertNotNil(h.engine.storageFreeingNotice, name)
        }
    }

    /// Gemini 2: Stop pressed before START's write response. The late success is cleanup only: it journals no
    /// `startConfirmed`, replays nothing, and the STOP completes without a reservation or `.freeing`.
    func testLateStartSuccessAfterStopIsCleanupOnly() async throws {
        let work = BufferedWork()
        let f = try StorageSyncFixture(work: work)
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        try await f.initialSync()
        let archived = h.engine.library?.storageEntries.count
        let before = evidence(h)
        h.radio.startResponse = .held
        h.engine.startStorageTrial()
        f.connect()
        f.reply(oldest: 1)
        XCTAssertEqual(h.radio.commands.last, .startBatch)
        h.radio.send(.payload(notification([archivePage(1, fill: 0xEE)]))) // Held.
        h.engine.cancel()
        XCTAssertEqual(h.engine.phase, .stopping)
        XCTAssertEqual(h.radio.commands.last, .stopBatch)
        h.radio.respondToStart(.success)
        XCTAssertEqual(h.engine.phase, .stopping)
        XCTAssertNil(h.engine.journal.active?.startConfirmed)
        let saved = try SyncJournalStore(directory: h.root.appending(path: "Support"), policy: TestFilePolicy()).load()
        XCTAssertEqual(saved.active?.id, h.engine.journal.active?.id)
        XCTAssertNil(saved.active?.startConfirmed, "nothing confirmed on disk")
        h.radio.send(.payload(notification([archivePage(2, fill: 0xEE)])))
        XCTAssertEqual(work.pendingCount, 0, "nothing was replayed or submitted for capture")
        h.radio.send(.wrote(.stopBatch))
        work.hold = true
        f.reply(oldest: 1)
        XCTAssertNotEqual(h.engine.phase, .freeing)
        work.drain()
        try await f.until("idle after the stop") { h.engine.phase == .idle }
        work.drain()
        XCTAssertNil(h.engine.journal.active, "the STOP completed")
        XCTAssertEqual(h.engine.library?.storageEntries.count, archived)
        XCTAssertEqual(evidence(h), before)
        XCTAssertTrue(f.writes.isEmpty)
        XCTAssertFalse(h.engine.storageTrialPassed)
    }

    /// Gemini 2: START's write response succeeds but `startConfirmed` cannot be journaled. Nothing held is replayed,
    /// the batch stops unconfirmed, and its STOP completes without a reservation or `.freeing`.
    func testStartSuccessWhoseJournalWriteFailsPersistsNothing() async throws {
        let policy = SwitchablePolicy()
        let work = BufferedWork()
        let f = try StorageSyncFixture(work: work, policy: policy)
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        try await f.initialSync()
        let archived = h.engine.library?.storageEntries.count
        let before = evidence(h)
        h.radio.startResponse = .held
        h.engine.startStorageTrial()
        f.connect()
        f.reply(oldest: 1)
        XCTAssertEqual(h.radio.commands.last, .startBatch)
        h.radio.send(.payload(notification([archivePage(1, fill: 0xEE)]))) // Held.
        policy.failing = true
        h.radio.respondToStart(.success)
        policy.failing = false
        XCTAssertEqual(h.engine.phase, .stopping, "the confirmation could not be saved")
        XCTAssertEqual(h.radio.commands.last, .stopBatch)
        XCTAssertNil(h.engine.journal.active?.startConfirmed)
        let saved = try SyncJournalStore(directory: h.root.appending(path: "Support"), policy: TestFilePolicy()).load()
        XCTAssertNil(saved.active?.startConfirmed)
        XCTAssertEqual(work.pendingCount, 0, "nothing was replayed")
        h.radio.send(.payload(notification([archivePage(2, fill: 0xEE)])))
        XCTAssertEqual(work.pendingCount, 0)
        h.radio.send(.wrote(.stopBatch))
        work.hold = true
        f.reply(oldest: 1)
        XCTAssertNotEqual(h.engine.phase, .freeing)
        work.drain()
        try await f.until("idle after the stop") { h.engine.phase == .idle }
        work.drain()
        XCTAssertNil(h.engine.journal.active, "the STOP completed")
        XCTAssertEqual(h.engine.library?.storageEntries.count, archived)
        XCTAssertEqual(evidence(h), before)
        XCTAssertTrue(f.writes.isEmpty)
        XCTAssertFalse(h.engine.storageTrialPassed)
    }

    /// PR #30 finding 1: ATT lets a notification arrive before START's write response. A conflicting page 1 that
    /// arrives then is held, replayed after the confirmation is journaled, and caught as a conflict, so the storage
    /// trial submits no storage-free command over it.
    func testEarlyConflictingPageIsReplayedAndBlocksStorageFreeing() async throws {
        let f = try StorageSyncFixture()
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        try await f.initialSync()
        h.radio.startResponse = .held
        h.engine.startStorageTrial()
        f.connect()
        f.reply(oldest: 1)
        XCTAssertEqual(h.radio.commands.last, .startBatch)
        let different = archivePage(1, fill: 0xEE) // Same page and session, different valid audio.
        h.radio.send(.payload(notification([different])))
        XCTAssertNil(h.engine.journal.active?.startConfirmed, "held until the write response")
        h.radio.respondToStart(.success)
        XCTAssertEqual(h.engine.journal.active?.startConfirmed, true)
        f.deliverAndStop(oldest: 1)
        try await f.until("idle without storage freeing") { h.engine.phase == .idle }
        XCTAssertEqual(h.engine.lastOutcome?.conflicts, 1, "the early page was examined")
        XCTAssertTrue(f.writes.isEmpty, "no storage-free command over unseen conflicting data")
        XCTAssertFalse(h.engine.storageTrialPassed)
    }

    /// PR #30 finding 1: more early traffic than Keeper holds stops the batch, unconfirmed, keeps nothing and says
    /// why. A write response after that confirms nothing.
    func testEarlyTrafficOverflowStopsTheBatchAndKeepsNothing() async throws {
        let work = BufferedWork()
        let f = try StorageSyncFixture(work: work)
        defer { f.h.close(); try? FileManager.default.removeItem(at: f.h.root) }
        let h = f.h
        h.radio.startResponse = .held
        h.engine.syncNow()
        f.connect()
        f.reply(oldest: 1, newest: 200)
        for index in 1...UInt32(SyncEngine.earlyTrafficLimit.notifications) {
            h.radio.send(.payload(notification([archivePage(index)])))
        }
        XCTAssertEqual(h.engine.phase, .receiving, "at the limit, still held")
        h.radio.send(.payload(notification([archivePage(200)])))
        XCTAssertEqual(h.engine.phase, .stopping, "over the limit")
        XCTAssertEqual(h.radio.commands.last, .stopBatch)
        h.radio.respondToStart(.success)
        XCTAssertNotEqual(h.engine.journal.active?.startConfirmed, true, "a response after STOP confirms nothing")
        h.radio.send(.wrote(.stopBatch))
        f.reply(oldest: 1, newest: 200)
        XCTAssertNotEqual(h.engine.phase, .freeing)
        work.drain()
        try await f.until("idle after the overflow") { h.engine.phase == .idle }
        XCTAssertEqual(h.engine.library?.storageEntries.count, 0)
        XCTAssertEqual(evidence(h), [])
        XCTAssertTrue(h.engine.lastOutcome?.note.contains("more than Keeper holds") == true, "\(String(describing: h.engine.lastOutcome?.note))")
        XCTAssertTrue(f.writes.isEmpty)
    }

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
        XCTAssertEqual(engine.automation?.state.lastAutomatic, f.h.clock.date)
        XCTAssertEqual(engine.lastOutcome?.confirmedRecordingGrowth, true)
        XCTAssertEqual(engine.automation?.state.lastVerified, prior)
        XCTAssertEqual(engine.automation?.state.lastCheck, f.h.clock.date)
        XCTAssertEqual(engine.automation?.state.failures, 0)

        // A duplicate foreground wake leaves the newly archived audio time
        // for speech. It must not credit the growth as verified or free it.
        let lookups = f.h.radio.lookups.count
        engine.wakeAutomatic(.foreground)
        XCTAssertEqual(engine.phase, .idle)
        XCTAssertEqual(f.h.radio.lookups.count, lookups)
        XCTAssertEqual(engine.automation?.state.lastVerified, prior)
        XCTAssertEqual(f.writes, [32])
        f.h.clock.date += AutoSyncScheduler.appSwitchSpacing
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

    /// Leaves an owner's storage trial pending on its recorder, with no reconciliation search running.
    private func pendingTrial(_ f: StorageSyncFixture) async throws {
        let h = f.h
        let request = try await f.reachPrewrite(oldest: 1, trial: true)
        h.radio.send(.statusWritten(request))
        f.reply(oldest: 1)
        try await f.until("pending request") { h.engine.storagePending }
        h.radio.drop()
        try await f.until("storage job relinquished the connection") { h.engine.canSync || h.engine.phase == .finding }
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
            try await pendingTrial(f)
            if h.engine.phase == .finding { h.engine.backgroundTimeExpiring() }
            XCTAssertEqual(h.engine.phase, .idle)
            XCTAssertTrue(h.engine.storagePending)
            XCTAssertEqual(h.radio.standing, device)

            h.clock.date += 301
            h.background.remainingBackgroundTime = grant
            let writes = f.writes
            let lookups = h.radio.lookups.count
            let timers = h.scheduler.timers.count
            h.engine.backgroundRefresh { _ in }
            XCTAssertEqual(h.radio.lookups.count, lookups, "\(grant) s leaves under five seconds to search")
            XCTAssertEqual(h.engine.phase, .idle)
            XCTAssertNil(h.background.expiration, "The background assertion is released")
            XCTAssertEqual(h.scheduler.timers.count, timers, "\(grant): the deferral arms no search or reconciliation timer")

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
            XCTAssertEqual(h.scheduler.live?.seconds, 300, "\(grant): spaced five minutes from the search that started")
            h.clock.date += 1
            h.engine.wakeAutomatic(.reconnect)
            XCTAssertEqual(h.radio.lookups.count, lookups + 1)
            XCTAssertEqual(f.writes, writes)
            XCTAssertTrue(h.engine.storagePending)
        }
    }

    /// Review finding (PR 11, P2, and the Codex thread "Honor standby-failure backoff during pending
    /// reconciliation"): with a storage request pending, a real fault's backoff did not hold the automatic check.
    /// No timer was armed for the retry, a launch, refresh or the recorder's return during the backoff searched, and
    /// the reconciliation timer fired at its five-minute spacing before the retry. The owner's Sync now is not held.
    /// On main a verified attempt clears the backoff, so the two meet after a relaunch: two automatic attempts with
    /// Bluetooth off leave a ten-minute retry, the owner's trial sends a storage request, and iOS ends Keeper
    /// before that attempt ends. The relaunch finds the saved retry and the durable pending request.
    func testAutomaticReconciliationWaitsOutARealFaultBackoff() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "PendantKeeper-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let off = "Bluetooth is off or unavailable."
        var saved = AutoSyncScheduler.State()
        var start = Date()
        do {
            let f = try StorageSyncFixture(root: root)
            let h = f.h
            defer { h.close() }
            try await f.initialSync()
            let automation = try XCTUnwrap(h.engine.automation)
            XCTAssertTrue(automation.state.enabled)
            h.radio.unavailable = off
            h.clock.date += 3600
            h.engine.wakeAutomatic(.refresh)
            h.clock.date = try XCTUnwrap(automation.state.retryAt)
            h.engine.wakeAutomatic(.refresh)
            XCTAssertEqual(h.engine.message, off)
            XCTAssertEqual(automation.state.failures, 2)
            start = h.clock.date
            XCTAssertEqual(automation.state.retryAt, start + 600)
            h.radio.unavailable = nil
            let request = try await f.reachPrewrite(oldest: 1, trial: true)
            h.radio.send(.statusWritten(request))
            f.reply(oldest: 1)
            try await f.until("pending request") { h.engine.storagePending }
            // iOS ends Keeper here. The state it last saved still holds the retry.
            saved = try JSONDecoder().decode(AutoSyncScheduler.State.self, from: JSONEncoder().encode(automation.state))
            h.radio.drop()
            try await f.until("storage job relinquished the connection") { h.engine.canSync || h.engine.phase == .finding }
        }
        await Task.yield()
        let retry = try XCTUnwrap(saved.retryAt)
        XCTAssertEqual(retry, start + 600)
        XCTAssertEqual(saved.failures, 2)
        let services = AutomationSpy()
        services.state = saved
        let f = try StorageSyncFixture(root: root, services: services, date: start)
        let h = f.h
        defer { h.close() }

        // The launch finds the pending request during the backoff. No check has run on it.
        XCTAssertTrue(h.engine.storagePending)
        XCTAssertEqual(h.engine.phase, .idle, "An automatic check waits for the retry")
        XCTAssertEqual(services.state.retryAt, retry)
        XCTAssertEqual(h.scheduler.live?.seconds, 600, "With no check spaced yet, the retry times the next one")
        let writes = f.writes
        let lookups = h.radio.lookups.count

        // A refresh, the recorder's return, the archive callback and an interval wake all wait for the retry.
        h.clock.date += 1
        h.background.remainingBackgroundTime = 30
        h.engine.backgroundRefresh { _ in }
        h.engine.wakeAutomatic(.reconnect)
        h.radio.onConnection?(device, .returned)
        h.engine.refreshSummary()
        h.engine.wakeAutomatic(.interval)
        XCTAssertEqual(h.radio.lookups.count, lookups, "Automatic checks wait for the retry")
        XCTAssertEqual(h.engine.phase, .idle)

        // The owner's Sync now checks at once. The retry, 599 s out, is later than the new spacing.
        h.engine.syncNow()
        XCTAssertEqual(h.engine.phase, .finding)
        XCTAssertEqual(h.radio.lookups.count, lookups + 1)
        XCTAssertEqual(h.radio.freshLookups.last, true, "A reconciliation search")
        XCTAssertEqual(h.engine.message, "Checking the previous storage-free request…")
        h.engine.cancel()
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(services.state.retryAt, retry, "The owner's check does not touch the backoff")
        XCTAssertEqual(h.scheduler.live?.seconds, 599, "The later of the spacing and the retry")

        // The spacing has passed but the retry has not. Automatic wakes still wait.
        h.clock.date = start + 302
        h.engine.wakeAutomatic(.reconnect)
        h.engine.backgroundRefresh { _ in }
        h.engine.refreshSummary()
        XCTAssertEqual(h.radio.lookups.count, lookups + 1, "The due check waits for the retry")
        XCTAssertEqual(h.engine.phase, .idle)

        // The owner checks again 100 s before the retry. Now the spacing is the later one.
        h.clock.date = retry - 100
        h.engine.syncNow()
        XCTAssertEqual(h.radio.lookups.count, lookups + 2)
        h.engine.cancel()
        XCTAssertEqual(h.scheduler.live?.seconds, 300, "The later of the spacing and the retry")

        // After the retry, only the spacing holds the check. When it is due, the timer checks before any sync.
        h.clock.date = retry
        h.engine.wakeAutomatic(.reconnect)
        XCTAssertEqual(h.radio.lookups.count, lookups + 2)
        h.clock.date = retry + 200
        h.scheduler.fire()
        XCTAssertEqual(h.engine.phase, .finding)
        XCTAssertEqual(h.radio.lookups.count, lookups + 3)
        XCTAssertEqual(h.radio.freshLookups.last, true)
        XCTAssertEqual(h.engine.message, "Checking the previous storage-free request…")
        XCTAssertEqual(f.writes, writes)
        XCTAssertTrue(h.engine.storagePending)
    }

    /// Reviewer probe (PR 11 round 1, P3): a refresh deferred for a short grant was spent twice when archive
    /// readiness started the check. The reconciliation search consumed it in `wake`, but `refreshSummary` kept it,
    /// so an ordinary sync search followed the check. Both paths now spend it on the one search.
    func testArchiveReadinessSpendsADeferredWakeOnlyOnce() async throws {
        for viaSummary in [false, true] {
            let f = try StorageSyncFixture()
            let h = f.h
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            try await f.initialSync()
            try await pendingTrial(f)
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

    /// Reviewer probes (PR 11 round 2, P3): when archive readiness deferred the pending reconciliation, the same
    /// callback went on to `wake` with the deferred refresh and read the remaining time again. Readings of 12 s then
    /// 11 s were both consumed, and readings of 12 s then 30 s started a search in that callback. The deferral is
    /// handled once, and the wake is kept for the next run with enough time.
    func testArchiveReadinessReadsADeferredReconciliationGrantOnce() async throws {
        for readings: [TimeInterval] in [[12, 11, 10], [12, 30, 30]] {
            let f = try StorageSyncFixture()
            let h = f.h
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            try await f.initialSync()
            try await pendingTrial(f)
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

// Review findings on PR #13 (owner paths): a queued Sync now must not wait for automatic spacing, and an
// owner-dispatched reconciliation spends pending wakes like an automatic one.
@MainActor
final class OwnerSpacingReviewTests: XCTestCase, @unchecked Sendable {
    func testDeferredForegroundOwnerRequestUsesNextReturnedLink() async throws {
        let work = BufferedWork()
        let f = try StorageSyncFixture(work: work)
        let h = f.h
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        try await f.initialSync()
        let request = try await f.reachPrewrite(oldest: 1, trial: true)
        h.radio.send(.statusWritten(request))
        f.reply(oldest: 1)
        try await f.until("pending") { h.engine.storagePending }
        h.radio.drop()
        try await f.until("freeing relinquished") { h.engine.canSync || h.engine.phase == .finding }
        if h.engine.phase == .finding { h.engine.cancel() }
        // An earlier unsuccessful check sets the next automatic check five minutes away.
        h.engine.syncNow()
        XCTAssertEqual(h.engine.phase, .finding)
        h.engine.cancel()
        XCTAssertEqual(h.scheduler.live?.seconds, 300)
        h.clock.date += 1
        // Both UI actions are in the foreground, with an unlimited execution grant.
        work.hold = true
        h.engine.exportArchive(documents: h.documents)
        XCTAssertTrue(h.engine.exporting)
        XCTAssertTrue(h.engine.canSync)
        h.engine.syncNow()
        XCTAssertEqual(h.engine.phase, .idle)
        // Archive tab's outstanding summary arrives after the owner backgrounds Keeper.
        h.engine.refreshSummary()
        h.engine.setStorageForeground(false)
        h.background.remainingBackgroundTime = 12
        work.hold = false
        work.drain()
        XCTAssertFalse(h.engine.exporting)
        let prior = h.radio.lookups.count
        h.clock.date += 1
        h.background.remainingBackgroundTime = 30
        h.radio.onConnection?(device, .returned)
        XCTAssertEqual(h.engine.phase, .finding, "The queued owner request should use the next adequate BLE wake.")
        XCTAssertEqual(h.radio.freshLookups.last, true)
    }
}


@MainActor
final class OwnerWakeConsumptionTests: XCTestCase, @unchecked Sendable {
    func testOnlyOneSearchWhenADeferredRefreshIsResumedByArchiveReadiness() async throws {
        do {
            let f = try StorageSyncFixture()
            let h = f.h
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            try await f.initialSync()
            let pre = try await f.reachPrewrite(oldest: 1, trial: true)
            h.radio.send(.statusWritten(pre))
            f.reply(oldest: 1)
            try await f.until("pending") { h.engine.storagePending }
            h.radio.drop()
            try await f.until("idle or finding") { h.engine.canSync || h.engine.phase == .finding }
            if h.engine.phase == .finding { h.engine.backgroundTimeExpiring() }
            h.clock.date += 301
            let searches = h.radio.lookups.count
            h.background.remainingBackgroundTime = 10
            var outcomes: [Bool] = []
            h.engine.backgroundRefresh { outcomes.append($0) }
            XCTAssertEqual(outcomes.count, 1)
            XCTAssertEqual(h.radio.lookups.count, searches)
            h.background.remainingBackgroundTime = nil
            h.engine.syncNow()
            XCTAssertEqual(h.radio.lookups.count, searches + 1)
            XCTAssertEqual(h.radio.freshLookups.last, true)
            let n = h.radio.commands.count
            f.connect()
            let r = try await f.waitForGET(after: n)
            h.radio.send(.statusWritten(r))
            f.reply(oldest: 1)
            try await f.until("reconciliation completed") { !h.engine.storagePending && (h.engine.canSync || h.engine.phase == .finding) }
            XCTAssertEqual(h.radio.lookups.count, searches + 1, "The pending refresh was consumed by the fresh reconciliation search")
        }
    }
}

// Owner follow-up on PR #13: a queued Sync now retries when the export that held it finishes, and turning
// automatic sync off does not let an implicit storage check skip a saved retry.
@MainActor
final class AutoSyncOwnerFollowupTests: XCTestCase, @unchecked Sendable {
    /// Leaves an owner's storage trial pending on its recorder, with no reconciliation search running.
    private func pendingTrial(_ f: StorageSyncFixture, saving state: ((AutoSyncScheduler.State) -> Void)? = nil) async throws {
        let h = f.h
        let request = try await f.reachPrewrite(oldest: 1, trial: true)
        h.radio.send(.statusWritten(request))
        f.reply(oldest: 1)
        try await f.until("pending request") { h.engine.storagePending }
        if let state, let automation = h.engine.automation { state(automation.state) }
        h.radio.drop()
        try await f.until("storage job relinquished the connection") { h.engine.canSync || h.engine.phase == .finding }
        if h.engine.phase == .finding { h.engine.cancel() }
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertTrue(h.engine.storagePending)
    }

    /// Review finding (PR 13, P2, SyncEngine.swift:665): the owner tapped Sync now during an export, which
    /// recorded the reconciliation request. Export completion only checked the deferred wakes, so with automatic
    /// sync off the engine stayed idle: no lookup, no timer and no standing link to wake it later.
    func testSyncNowQueuedDuringAnExportChecksWhenTheExportFinishesWithAutomaticSyncOff() async throws {
        let work = BufferedWork()
        let f = try StorageSyncFixture(work: work)
        let h = f.h
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        try await f.initialSync()
        try await pendingTrial(f)
        h.engine.setAutomaticEnabled(false)
        XCTAssertEqual(h.engine.automation?.state.enabled, false)
        XCTAssertNil(h.radio.standing, "With automatic sync off no recorder return can wake Keeper")
        let lookups = h.radio.lookups.count
        let writes = f.writes

        work.hold = true
        h.engine.exportArchive(documents: h.documents)
        XCTAssertTrue(h.engine.exporting)
        h.engine.syncNow()
        XCTAssertEqual(h.engine.phase, .idle, "The export holds the archive, so the owner's request is queued")
        XCTAssertEqual(h.radio.lookups.count, lookups)

        work.drain()
        XCTAssertFalse(h.engine.exporting)
        XCTAssertNotNil(h.engine.exportMessage)
        XCTAssertEqual(h.engine.phase, .finding, "The queued owner request checks once the export finishes")
        XCTAssertEqual(h.radio.lookups.count, lookups + 1)
        XCTAssertEqual(h.radio.lookups.last, device)
        XCTAssertEqual(h.radio.freshLookups.last, true, "A reconciliation search, not a sync")
        XCTAssertEqual(h.engine.message, "Checking the previous storage-free request…")

        // The request was spent on that one search. Ending it does not start another.
        h.engine.cancel()
        XCTAssertEqual(h.engine.phase, .idle)
        h.engine.refreshSummary()
        XCTAssertEqual(h.radio.lookups.count, lookups + 1, "One search for one request, no loop")
        XCTAssertEqual(f.writes, writes, "Reconciliation never resends the storage request")
        XCTAssertTrue(h.engine.storagePending)
    }

    /// Without a storage request pending, Sync now during an export is not queued: it starts at once, as before.
    func testOrdinarySyncNowDuringAnExportIsNotQueued() async throws {
        let work = BufferedWork()
        let f = try StorageSyncFixture(work: work)
        let h = f.h
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        try await f.initialSync()
        h.engine.setAutomaticEnabled(false)
        XCTAssertFalse(h.engine.storagePending)
        let lookups = h.radio.lookups.count
        work.hold = true
        h.engine.exportArchive(documents: h.documents)
        XCTAssertTrue(h.engine.exporting)
        h.engine.syncNow()
        XCTAssertEqual(h.engine.phase, .finding)
        XCTAssertEqual(h.radio.lookups.count, lookups + 1)
        XCTAssertEqual(h.radio.freshLookups.last, false, "An ordinary sync search")
        h.engine.cancel()
        work.drain()
        XCTAssertFalse(h.engine.exporting)
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(h.radio.lookups.count, lookups + 1, "Nothing was left queued to start after the export")
    }

    /// Review finding (PR 13, P2, SyncEngine.swift:531): `backoffPending` ignored a saved `retryAt` while automatic
    /// sync was off, yet launch, foreground and refresh wakes still check a pending storage request. With 599 s left
    /// on the persisted retry, a relaunch or foreground started a fresh radio search without the owner's Sync now.
    /// The check still runs while automatic sync is off, because it resolves a pending deletion read-only, but only
    /// after the retry. The owner's Sync now is exempt.
    func testAutomaticSyncOffStillHonorsASavedRetryBeforeAnImplicitStorageCheck() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "PendantKeeper-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var saved = AutoSyncScheduler.State()
        var start = Date()
        do {
            let f = try StorageSyncFixture(root: root)
            let h = f.h
            defer { h.close() }
            try await f.initialSync()
            try await pendingTrial(f) { state in
                saved = (try? JSONDecoder().decode(AutoSyncScheduler.State.self, from: JSONEncoder().encode(state))) ?? state
            }
            start = h.clock.date
        }
        await Task.yield()
        XCTAssertTrue(saved.qualified)
        // The owner turned automatic sync off after a real fault left a ten-minute retry, then iOS ended Keeper.
        saved.enabled = false
        saved.failures = 2
        let retry = start + 600
        saved.retryAt = retry
        let services = AutomationSpy()
        services.state = saved
        let f = try StorageSyncFixture(root: root, services: services, date: start + 1)
        let h = f.h
        defer { h.close() }
        let engine = h.engine

        XCTAssertTrue(engine.storagePending)
        XCTAssertEqual(engine.automation?.state.enabled, false)
        XCTAssertEqual(engine.phase, .idle, "Launch and archive readiness wait for the saved retry")
        XCTAssertTrue(h.radio.lookups.isEmpty)

        // 599 s before the retry: foreground, refresh, unlock and the archive callback all wait.
        engine.wakeAutomatic(.foreground)
        engine.backgroundRefresh { _ in }
        engine.wakeAutomatic(.unlock)
        engine.refreshSummary()
        XCTAssertEqual(engine.phase, .idle)
        XCTAssertTrue(h.radio.lookups.isEmpty, "No radio search without the owner's Sync now")
        XCTAssertNil(h.scheduler.live, "With automatic sync off no timer is armed")

        // The owner's Sync now is not held, and does not touch the saved retry.
        engine.syncNow()
        XCTAssertEqual(engine.phase, .finding)
        XCTAssertEqual(h.radio.lookups.count, 1)
        XCTAssertEqual(h.radio.freshLookups.last, true, "A reconciliation search")
        engine.cancel()
        XCTAssertEqual(engine.phase, .idle)
        XCTAssertEqual(services.state.retryAt, retry)

        // After the retry and the five-minute spacing, a foreground check of the pending request runs again.
        h.clock.date = retry - 1
        engine.wakeAutomatic(.foreground)
        XCTAssertEqual(h.radio.lookups.count, 1)
        h.clock.date = retry
        engine.wakeAutomatic(.foreground)
        XCTAssertEqual(engine.phase, .finding)
        XCTAssertEqual(h.radio.lookups.count, 2)
        XCTAssertEqual(h.radio.freshLookups.last, true)
        XCTAssertEqual(engine.message, "Checking the previous storage-free request…")
        XCTAssertTrue(f.writes.isEmpty)
    }
}
#endif

// MARK: - Status rejection diagnostics and quiet storage-freeing notices

@MainActor
final class StatusDiagnosticsTests: XCTestCase, @unchecked Sendable {
    private func diagnosticsJSON(_ h: Harness) throws -> [String: Any] {
        let bytes = try Data(contentsOf: h.engine.diagnosticsURL)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    }

    private func installFreeing(_ h: Harness) {
        h.engine.makeFreeing = { library, notify in
            try KeeperFreeing(archive: library.archive, verifyAudio: { _ in false }, prepareBackup: {}, notify: notify)
        }
        h.engine.setStorageForeground(true)
        h.engine.setProtectedDataAvailable(true)
    }

    func testPreflightRejectionRecordsDiagnosisAndStructuralDump() async throws {
        let storage = scalar(1, 0) + scalar(2, 9) + scalar(3, 3) + scalar(4, 99_990) + scalar(5, 100_000)
        let cases: [(String, (UInt32) -> Data, String, String)] = [
            ("(c) unknown mode 4", { status(oldest: 0, newest: 9, request: $0, mode: 4) }, "unknownMode",
             "(Pendant reported an unknown mode 4.)"),
            ("(b) wrong request", { status(oldest: 0, newest: 9, request: $0 + 7) }, "requestIDMismatch", "(The Pendant answered request"),
            ("(b) no response", { _ in status(oldest: 0, newest: 9, request: nil) }, "noResponseMessage",
             "(The Pendant's reply had no response message.)"),
            ("(e) omitted mode", { status(oldest: 0, newest: 9, request: $0, mode: nil, hasAllFields: false) }, "modeOmitted",
             "(Pendant omitted the sync mode with has_all_fields = 0.)"),
            ("(a) top-level field", { status(oldest: 0, newest: 9, request: $0) + scalar(3, 1) }, "unexpectedTopLevelField",
             "(The Pendant's reply carried unexpected field 3.)"),
            ("(d) unknown status field", { message(5, message(5, storage) + scalar(6, 0) + scalar(10, 4)) + message(6, scalar(1, UInt64($0))) },
             "deviceStatusFieldRejected", "(Pendant status field 5.10: unknown field, wire type 0, value 4.)"),
        ]
        for (name, reply, code, suffix) in cases {
            let h = try Harness()
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            h.engine.syncNow()
            h.radio.send(.found(device, "Test Pendant"))
            h.engine.choose(device)
            h.radio.ready()
            let request = UInt32(h.radio.commands.count)
            let payload = reply(request)
            h.radio.send(.payload(payload))
            h.scheduler.fire()
            XCTAssertEqual(h.engine.phase, .idle, name)
            XCTAssertEqual(h.radio.commands, [.status], name)
            XCTAssertNil(h.engine.journal.active, name)
            XCTAssertTrue(h.engine.message.contains("The Pendant didn’t confirm that downloads are off. A matching reply with "
                                                    + "downloads off is required before a sync can start. " + suffix), "\(name): \(h.engine.message)")
            let event = try XCTUnwrap(h.engine.diagnostics.statusRejections.last, name)
            XCTAssertEqual(h.engine.diagnostics.statusRejections.count, 1, name)
            XCTAssertEqual(event.phase, .preflight, name)
            XCTAssertEqual(event.requestID, request, name)
            XCTAssertEqual(event.code, code, name)
            XCTAssertEqual(event.payload, StatusPayloadDump(payload: payload), name)
            XCTAssertEqual(event.payload.byteCount, payload.count, name)

            // The durable copy holds structure only: no field can carry bytes.
            let saved = try diagnosticsJSON(h)
            let rejections = try XCTUnwrap(saved["statusRejections"] as? [[String: Any]], name)
            XCTAssertEqual(rejections.count, 1, name)
            XCTAssertEqual(Set(rejections[0].keys), ["date", "phase", "requestID", "code", "diagnosis", "payload"], name)
            let dump = try XCTUnwrap(rejections[0]["payload"] as? [String: Any], name)
            XCTAssertEqual(Set(dump.keys), ["byteCount", "complete", "fields", "unparsed", "truncated"], name)
            for field in try XCTUnwrap(dump["fields"] as? [[String: Any]], name) {
                XCTAssertTrue(Set(field.keys).isSubset(of: ["path", "wireType", "value", "length"]), name)
                XCTAssertTrue(field["path"] is String && field["wireType"] is Int, name)
            }
            XCTAssertTrue(event.payload.fields.contains { $0.path == "5.5.2" && $0.value == 9 }, name)
        }
    }

    func testStopConfirmationRejectionIsRecordedAndNamedInTheMessage() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 1, newest: 2)
        deliver(h, [1, 2])
        XCTAssertEqual(h.engine.phase, .stopping)
        h.radio.send(.wrote(.stopBatch))
        let request = UInt32(h.radio.commands.count)
        h.radio.send(.payload(offStatus(request: request, mode: 1)))
        XCTAssertEqual(h.engine.journal.active?.batchMayBeActive, true)
        let event = try XCTUnwrap(h.engine.diagnostics.statusRejections.last)
        XCTAssertEqual(event.phase, .stopConfirmation)
        XCTAssertEqual(event.requestID, request)
        XCTAssertEqual(event.diagnosis, "Pendant reported downloads on, mode 1.")
        XCTAssertEqual(event.payload.compact, "8 bytes: 5:len 2 {5.6=1} 6:len 2 {6.1=\(request)}")
        h.scheduler.fire()
        XCTAssertTrue(h.engine.recoveryNeeded)

        // Automatic cleanup reconnects and stops again. A refused reply there is recorded and named too.
        XCTAssertEqual(h.engine.phase, .finding)
        h.radio.send(.found(device, "Test Pendant"))
        h.radio.ready()
        XCTAssertEqual(h.radio.commands.last, .stopBatch)
        h.radio.send(.wrote(.stopBatch))
        let cleanup = UInt32(h.radio.commands.count)
        h.radio.send(.payload(offStatus(request: cleanup + 1, mode: 0)))
        let mismatch = try XCTUnwrap(h.engine.diagnostics.statusRejections.last)
        XCTAssertEqual(mismatch.phase, .cleanupStop)
        XCTAssertEqual(mismatch.code, "requestIDMismatch")
        h.scheduler.fire()
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertTrue(h.engine.message.hasPrefix("The Pendant didn’t confirm that the interrupted download stopped. "
                                                 + "(The Pendant answered request \(cleanup + 1), not \(cleanup).)"), h.engine.message)
        XCTAssertEqual(h.engine.journal.active?.batchMayBeActive, true)
        XCTAssertEqual(h.engine.diagnostics.statusRejections.map(\.phase), [.stopConfirmation, .cleanupStop])
    }

    func testAcceptedRepliesRecordNothing() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 1, newest: 2)
        h.radio.send(.payload(message(6, scalar(1, UInt64(UInt32.max)))))
        deliver(h, [1, 2])
        confirmStop(h)
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(h.engine.lastOutcome?.result, .complete)
        XCTAssertTrue(h.engine.diagnostics.statusRejections.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.engine.diagnosticsURL.path))
    }

    func testDiagnosticsRetentionIsBoundedAndDurable() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: "PendantKeeper-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let date = Date(timeIntervalSince1970: 1_796_000_000) // Whole seconds survive the ISO 8601 journal encoding.
        let store = KeeperDiagnosticsStore(directory: root, policy: TestFilePolicy(), now: { date }, work: ImmediateWork())
        for request in UInt32(1)...25 {
            store.recordStatusRejection(phase: .preflight, requestID: request, code: "downloadsOn", diagnosis: "d",
                                        payload: offStatus(request: request, mode: 1))
        }
        for _ in 0..<3 { store.recordQuietStorageFreeing("Storage freeing locked. A") }
        for n in 0..<24 { store.recordQuietStorageFreeing("Storage freeing locked. \(n)") }
        XCTAssertNil(store.problem)
        XCTAssertEqual(store.file.lastPathComponent, "status-diagnostics.json")
        let reloaded = KeeperDiagnosticsStore(directory: root, policy: TestFilePolicy())
        reloaded.load()
        XCTAssertEqual(reloaded.diagnostics, store.diagnostics)
        XCTAssertEqual(reloaded.diagnostics.statusRejections.count, KeeperDiagnostics.limit)
        XCTAssertEqual(reloaded.diagnostics.statusRejections.map(\.requestID), Array(UInt32(6)...25).map(Optional.some))
        XCTAssertEqual(reloaded.diagnostics.storageFreeing.count, KeeperDiagnostics.limit)
        XCTAssertEqual(reloaded.diagnostics.storageFreeing.first?.detail, "Storage freeing locked. 4")

        let repeated = KeeperDiagnosticsStore(directory: root.appending(path: "other"), policy: TestFilePolicy(), work: ImmediateWork())
        for _ in 0..<3 { repeated.recordQuietStorageFreeing("Storage freeing locked. A") }
        XCTAssertEqual(repeated.diagnostics.storageFreeing.count, 1)
        XCTAssertEqual(repeated.diagnostics.storageFreeing.first?.repeats, 3)

        // An unreadable file never blocks: it starts empty and is replaced on the next entry.
        try Data("{not json".utf8).write(to: store.file)
        let damaged = KeeperDiagnosticsStore(directory: root, policy: TestFilePolicy())
        damaged.load()
        XCTAssertEqual(damaged.diagnostics, KeeperDiagnostics())

        // A file that cannot be read yet (before first unlock) is never overwritten; entries wait in memory.
        let lockedRoot = root.appending(path: "locked")
        let locked = KeeperDiagnosticsStore(directory: lockedRoot, policy: TestFilePolicy(), now: { date }, work: ImmediateWork())
        try FileManager.default.createDirectory(at: locked.file, withIntermediateDirectories: true)
        locked.load()
        XCTAssertEqual(locked.problem?.hasPrefix("Diagnostics could not be read: "), true, "reported at load with its cause")
        locked.recordQuietStorageFreeing("Storage freeing locked. B")
        XCTAssertNotNil(locked.problem)
        XCTAssertEqual(locked.diagnostics.storageFreeing.count, 1)
        try FileManager.default.removeItem(at: locked.file)
        try JSONEncoder.keeper.encode(reloaded.diagnostics).write(to: locked.file)
        locked.recordQuietStorageFreeing("Storage freeing locked. C")
        XCTAssertNil(locked.problem)
        XCTAssertEqual(locked.diagnostics.statusRejections.count, KeeperDiagnostics.limit)
        XCTAssertEqual(locked.diagnostics.storageFreeing.suffix(2).map(\.detail), ["Storage freeing locked. B", "Storage freeing locked. C"])
        XCTAssertEqual(locked.diagnostics.storageFreeing.count, KeeperDiagnostics.limit)
    }

    private func diagnosticsFile(rejections: Range<Int>, notices: Range<Int>, repeats: Int = 1, date: Date) -> KeeperDiagnostics {
        var file = KeeperDiagnostics()
        for request in rejections {
            let id = UInt32(request)
            file.statusRejections.append(StatusRejectionEvent(date: date, phase: .preflight, requestID: id, code: "downloadsOn",
                                                              diagnosis: "d", payload: StatusPayloadDump(payload: offStatus(request: id, mode: 1))))
        }
        for n in notices {
            file.storageFreeing.append(StorageFreeingQuietNotice(first: date, last: date, repeats: repeats, detail: "Notice \(n)"))
        }
        return file
    }

    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: "PendantKeeper-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    func testLoadTrimsAnOversizedFileToTheNewestEntries() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let date = Date(timeIntervalSince1970: 1_796_000_000)
        let store = KeeperDiagnosticsStore(directory: root, policy: TestFilePolicy(), now: { date }, work: ImmediateWork())
        try FileManager.default.createDirectory(at: store.folder, withIntermediateDirectories: true)
        try JSONEncoder.keeper.encode(diagnosticsFile(rejections: 0..<25, notices: 0..<30, date: date)).write(to: store.file)
        store.load()
        XCTAssertEqual(store.diagnostics.statusRejections.map(\.requestID), (5..<25).map { Optional(UInt32($0)) })
        XCTAssertEqual(store.diagnostics.storageFreeing.map(\.detail), (10..<30).map { "Notice \($0)" })

        // The next entry keeps the bound, and the rewritten file is bounded too.
        store.recordQuietStorageFreeing("Notice new")
        let saved = try JSONDecoder.keeper.decode(KeeperDiagnostics.self, from: Data(contentsOf: store.file))
        XCTAssertEqual(saved.statusRejections.count, KeeperDiagnostics.limit)
        XCTAssertEqual(saved.storageFreeing.count, KeeperDiagnostics.limit)
        XCTAssertEqual(saved.storageFreeing.first?.detail, "Notice 11")
        XCTAssertEqual(saved.storageFreeing.last?.detail, "Notice new")
    }

    func testLoadMergingSavedAndPendingEntriesStaysBounded() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let date = Date(timeIntervalSince1970: 1_796_000_000)
        let store = KeeperDiagnosticsStore(directory: root, policy: TestFilePolicy(), now: { date }, work: ImmediateWork())
        // Unreadable (as before first unlock): entries wait in memory.
        try FileManager.default.createDirectory(at: store.file, withIntermediateDirectories: true)
        store.load()
        for request in UInt32(100)..<115 {
            store.recordStatusRejection(phase: .preflight, requestID: request, code: "downloadsOn", diagnosis: "d",
                                        payload: offStatus(request: request, mode: 1))
        }
        for n in 0..<15 { store.recordQuietStorageFreeing("Pending \(n)") }
        XCTAssertNotNil(store.problem)
        XCTAssertEqual(store.diagnostics.statusRejections.count, 15)

        // Readable again with a full file: the merge keeps the newest 20 of each kind, pending entries last.
        try FileManager.default.removeItem(at: store.file)
        try JSONEncoder.keeper.encode(diagnosticsFile(rejections: 0..<20, notices: 0..<20, date: date)).write(to: store.file)
        store.load()
        XCTAssertEqual(store.diagnostics.statusRejections.count, KeeperDiagnostics.limit)
        XCTAssertEqual(store.diagnostics.statusRejections.map(\.requestID),
                       ((15..<20).map { UInt32($0) } + (100..<115).map { UInt32($0) }).map(Optional.some))
        XCTAssertEqual(store.diagnostics.storageFreeing.count, KeeperDiagnostics.limit)
        XCTAssertEqual(store.diagnostics.storageFreeing.map(\.detail),
                       (15..<20).map { "Notice \($0)" } + (0..<15).map { "Pending \($0)" })
    }

    func testQuietNoticeRepeatCountSaturates() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let saved = Date(timeIntervalSince1970: 1_796_000_000)
        let later = saved.addingTimeInterval(60)
        let store = KeeperDiagnosticsStore(directory: root, policy: TestFilePolicy(), now: { later }, work: ImmediateWork())
        try FileManager.default.createDirectory(at: store.folder, withIntermediateDirectories: true)
        try JSONEncoder.keeper.encode(diagnosticsFile(rejections: 0..<0, notices: 0..<1, repeats: Int.max, date: saved)).write(to: store.file)
        store.load()
        store.recordQuietStorageFreeing("Notice 0")
        store.recordQuietStorageFreeing("Notice 0")
        XCTAssertEqual(store.diagnostics.storageFreeing.count, 1)
        XCTAssertEqual(store.diagnostics.storageFreeing.last?.repeats, Int.max)
        XCTAssertEqual(store.diagnostics.storageFreeing.last?.last, later)
        XCTAssertNil(store.problem)
    }

    func testDiagnosticsWritesAreDeferredAndCoalesced() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let date = Date(timeIntervalSince1970: 1_796_000_000)
        let work = BufferedWork()
        work.hold = true
        let store = KeeperDiagnosticsStore(directory: root, policy: TestFilePolicy(), now: { date }, work: work)
        for request in UInt32(1)...6 {
            store.recordStatusRejection(phase: .preflight, requestID: request, code: "downloadsOn", diagnosis: "d",
                                        payload: offStatus(request: request, mode: 1))
        }
        // Visible at once; nothing written inline; one queued write for the whole burst.
        XCTAssertEqual(store.diagnostics.statusRejections.count, 6)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.file.path))
        XCTAssertEqual(work.pendingCount, 1)
        work.drain()
        let saved = try JSONDecoder.keeper.decode(KeeperDiagnostics.self, from: Data(contentsOf: store.file))
        XCTAssertEqual(saved.statusRejections.map(\.requestID), (UInt32(1)...6).map(Optional.some))
        XCTAssertNil(store.problem)
    }

    func testDiagnosticsWriteRunsOffTheMainThreadAndReportsFailureOnTheMainActor() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let policy = ThreadRecordingPolicy()
        let store = KeeperDiagnosticsStore(directory: root, policy: policy, work: SerialArchiveWork(label: "test.diagnostics"))
        var reported: [String?] = []
        store.onProblemChange = { reported.append($0) }
        store.recordQuietStorageFreeing("Notice")
        XCTAssertNil(store.problem)
        for _ in 0..<500 where !FileManager.default.fileExists(atPath: store.file.path) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.file.path))
        XCTAssertFalse(policy.calls.isEmpty)
        XCTAssertFalse(policy.calls.contains(true), "the durable write ran on the main thread")

        policy.failing = true
        store.recordQuietStorageFreeing("Notice 2")
        for _ in 0..<500 where store.problem == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        let problem = try XCTUnwrap(store.problem)
        XCTAssertTrue(problem.hasPrefix("Diagnostics could not be saved"), problem)
        XCTAssertEqual(reported, [problem])
    }

    /// Round 4 finding 3: a valid file in the Diagnostics folder is authoritative and the legacy file is ignored, so
    /// an entry evicted from the new file never comes back, even when timestamps tie. Only a missing or damaged new
    /// file lets the legacy file load; the first write then carries its entries over. The legacy file is never deleted.
    func testNewDiagnosticsFileIsAuthoritativeAndTheLegacyFileIsNeverDeleted() async throws {
        let date = Date(timeIntervalSince1970: 1_796_000_000)
        func entries(_ store: KeeperDiagnosticsStore) throws -> KeeperDiagnostics {
            try JSONDecoder.keeper.decode(KeeperDiagnostics.self, from: Data(contentsOf: store.file))
        }
        let legacy = try JSONEncoder.keeper.encode(diagnosticsFile(rejections: 0..<3, notices: 0..<1, date: date))
        for newFile in ["missing", "damaged"] {
            let root = try temporaryRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let store = KeeperDiagnosticsStore(directory: root, policy: TestFilePolicy(), now: { date }, work: ImmediateWork())
            XCTAssertEqual(store.file.path, root.appending(path: "Diagnostics/status-diagnostics.json").path)
            if newFile == "damaged" {
                try FileManager.default.createDirectory(at: store.folder, withIntermediateDirectories: true)
                try Data("{damaged".utf8).write(to: store.file)
            }
            try legacy.write(to: store.legacyFile)
            store.load()
            XCTAssertEqual(store.diagnostics.statusRejections.map(\.requestID), [0, 1, 2], newFile)
            store.recordQuietStorageFreeing("Notice new")
            XCTAssertEqual(try entries(store).statusRejections.map(\.requestID), [0, 1, 2], newFile)
            XCTAssertEqual(try entries(store).storageFreeing.map(\.detail), ["Notice 0", "Notice new"], newFile)
            XCTAssertEqual(try Data(contentsOf: store.legacyFile), legacy, "\(newFile): never deleted or changed")
            // The new file is now valid, so a relaunch reads it alone: nothing is counted twice.
            let reloaded = KeeperDiagnosticsStore(directory: root, policy: TestFilePolicy(), work: ImmediateWork())
            reloaded.load()
            XCTAssertEqual(reloaded.diagnostics, try entries(store), newFile)
        }

        // A full, valid new file whose oldest entries were evicted: the legacy copies of them, with the same
        // timestamp, stay out.
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = KeeperDiagnosticsStore(directory: root, policy: TestFilePolicy(), now: { date }, work: ImmediateWork())
        try FileManager.default.createDirectory(at: store.folder, withIntermediateDirectories: true)
        try JSONEncoder.keeper.encode(diagnosticsFile(rejections: 5..<25, notices: 0..<1, date: date)).write(to: store.file)
        try JSONEncoder.keeper.encode(diagnosticsFile(rejections: 0..<5, notices: 5..<6, date: date)).write(to: store.legacyFile)
        store.load()
        XCTAssertEqual(store.diagnostics.statusRejections.map(\.requestID), Array(UInt32(5)..<25).map(Optional.some))
        XCTAssertEqual(store.diagnostics.storageFreeing.map(\.detail), ["Notice 0"])
        store.recordQuietStorageFreeing("Notice new")
        XCTAssertEqual(try entries(store).statusRejections.map(\.requestID), Array(UInt32(5)..<25).map(Optional.some))
        XCTAssertEqual(try entries(store).storageFreeing.map(\.detail), ["Notice 0", "Notice new"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.legacyFile.path))
    }

    func testSymlinkedDiagnosticsFolderIsRefusedBeforeAnyReadOrWrite() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let elsewhere = root.appending(path: "elsewhere")
        let support = root.appending(path: "Support")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let planted = try JSONEncoder.keeper.encode(diagnosticsFile(rejections: 0..<2, notices: 0..<0, date: Date()))
        try planted.write(to: elsewhere.appending(path: "status-diagnostics.json"))

        // A link present at load: nothing is read through it, nothing is written, and the problem is reported.
        let store = KeeperDiagnosticsStore(directory: support, policy: TestFilePolicy(), work: ImmediateWork())
        try FileManager.default.createSymbolicLink(at: store.folder, withDestinationURL: elsewhere)
        var reported: [String?] = []
        store.onProblemChange = { reported.append($0) }
        store.load()
        XCTAssertTrue(store.diagnostics.statusRejections.isEmpty)
        store.recordQuietStorageFreeing("Notice")
        XCTAssertEqual(store.problem, KeeperDiagnosticsStore.folderProblem)
        XCTAssertEqual(reported, [KeeperDiagnosticsStore.folderProblem])
        XCTAssertEqual(try Data(contentsOf: elsewhere.appending(path: "status-diagnostics.json")), planted)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path), ["status-diagnostics.json"])

        // A link that replaces the folder after load is refused by the writer before any flag change or write.
        let late = KeeperDiagnosticsStore(directory: root.appending(path: "Late"), policy: TestFilePolicy(), work: ImmediateWork())
        late.recordQuietStorageFreeing("First")
        XCTAssertNil(late.problem)
        try FileManager.default.removeItem(at: late.folder)
        try FileManager.default.createSymbolicLink(at: late.folder, withDestinationURL: elsewhere)
        late.recordQuietStorageFreeing("Second")
        XCTAssertEqual(late.problem, KeeperDiagnosticsStore.folderProblem)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path), ["status-diagnostics.json"])
        XCTAssertEqual(try Data(contentsOf: elsewhere.appending(path: "status-diagnostics.json")), planted)
    }

    /// Round 4 finding 5: a Diagnostics folder refused at load, here a symbolic link, is reported as soon as the
    /// engine starts, before any entry is recorded.
    func testRefusedDiagnosticsFolderIsReportedAtLaunch() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let support = root.appending(path: "Support")
        let elsewhere = root.appending(path: "elsewhere")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: support.appending(path: "Diagnostics"), withDestinationURL: elsewhere)
        let h = try Harness(root: root)
        defer { h.close() }
        XCTAssertEqual(h.engine.diagnosticsURL.deletingLastPathComponent().path, support.appending(path: "Diagnostics").path)
        XCTAssertEqual(h.engine.diagnosticsProblem, KeeperDiagnosticsStore.folderProblem)
        XCTAssertTrue(h.engine.diagnostics.statusRejections.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path), [])
    }

    func testRejectionSuffixText() async {
        XCTAssertEqual(SyncEngine.rejectionSuffix(.downloadsOn(mode: 1)), " (Pendant reported downloads on, mode 1.)")
        XCTAssertEqual(SyncEngine.rejectionSuffix(nil), " (Keeper had no status request outstanding.)")
    }

    func testStorageFreeingLockIsQuietWhileFreeingIsUnused() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: "PendantKeeper-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let notice: String
        do {
            let h = try Harness(root: root)
            defer { h.close() }
            installFreeing(h)
            XCTAssertFalse(h.engine.storageFreeingInUse)
            XCTAssertTrue(h.engine.ownerWantsStorageFreeing) // The default preference alone is not use.
            startSync(h, oldest: 1, newest: 2)
            deliver(h, [1], override: [1: scalar(2, 4) + scalar(5, 1) + message(6, scalar(1, 1_767_225_600_000))])
            XCTAssertNil(h.engine.storageFreeingAlert)
            notice = try XCTUnwrap(h.engine.storageFreeingNotice)
            XCTAssertTrue(notice.contains("locked"), notice)
            XCTAssertEqual(h.engine.diagnostics.storageFreeing.map(\.detail), [notice])
        }

        // Relaunch: the saved locked notice is restored to Archive and Diagnostics without an alert.
        let next = try Harness(root: root)
        defer { next.close() }
        installFreeing(next)
        XCTAssertFalse(next.engine.storageFreeingInUse)
        XCTAssertNil(next.engine.storageFreeingAlert)
        XCTAssertEqual(next.engine.storageFreeingNotice, notice)
        XCTAssertEqual(next.engine.diagnostics.storageFreeing.count, 1)
        XCTAssertEqual(next.engine.diagnostics.storageFreeing.last?.repeats, 2)
    }

    func testStorageFreeingLockStillAlertsDuringASupervisedTrial() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 1, newest: 1)
        deliver(h, [1])
        confirmStop(h)
        installFreeing(h)
        XCTAssertTrue(h.engine.canStartStorageTrial)
        h.engine.startStorageTrial()
        XCTAssertTrue(h.engine.storageFreeingInUse)
        h.radio.send(.found(device, "Test Pendant"))
        h.radio.ready()
        h.radio.send(.payload(status(oldest: 1, newest: 2, request: UInt32(h.radio.commands.count))))
        XCTAssertEqual(h.engine.phase, .receiving)
        deliver(h, [2], override: [2: scalar(2, 4) + scalar(5, 2) + message(6, scalar(1, 1_767_225_600_000))])
        let alert = try XCTUnwrap(h.engine.storageFreeingAlert)
        XCTAssertTrue(alert.contains("locked"), alert)
        XCTAssertTrue(h.engine.diagnostics.storageFreeing.isEmpty)
    }
}

// MARK: - Downloads left on outside a Keeper batch

/// The refused preflight reply recorded on the owner's phone on Dec 3 (Diagnostics structural dump), rebuilt from
/// its field numbers and values. Field 5.9 (battery status, 21 bytes) was not expanded in the report: its members
/// here are synthetic values of the same length and types. No payload bytes or audio from the recorder are used.
/// Built with incremental appends: long `Data` `+` chains exceed the Swift 6.0 type checker.
private func ownerDownloadsOnReply(request: UInt32 = 571_422_364, mode: UInt64 = 1, extra: Data = Data(),
                                   storage override: Data? = nil) -> Data {
    var storage = Data()
    for (field, value) in [(1, 2_801_689), (2, 2_824_690), (3, 272_740), (4, 72_231), (5, 95_232)] as [(UInt64, UInt64)] {
        storage.append(scalar(field, value))
    }
    if let override { storage = override }
    var battery = Data()
    for (field, value) in [(1, 1), (2, 4_012), (3, 87), (4, 250), (5, 310), (6, 25), (7, 1), (8, 0), (9, 1)] as [(UInt64, UInt64)] {
        battery.append(scalar(field, value))
    }
    var content = Data()
    content.append(message(2, Data()))
    content.append(message(3, scalar(1, 5_000)))
    content.append(scalar(4, 20))
    content.append(message(5, storage))
    content.append(scalar(6, mode))
    content.append(message(7, scalar(1, 2)))
    content.append(scalar(8, 1))
    content.append(message(9, battery))
    content.append(extra)
    var reply = message(5, content)
    reply.append(message(6, scalar(1, UInt64(request))))
    return reply
}

@MainActor
final class DownloadsOnRecoveryTests: XCTestCase, @unchecked Sendable {
    private let ownerRequest: UInt32 = 571_422_364

    /// Opens a manual sync to the status request. The first request ID is the one the owner's recorder echoed.
    private func preflight(_ h: Harness, file: StaticString = #filePath, line: UInt = #line) {
        h.radio.requestBase = ownerRequest - 1
        h.engine.syncNow()
        h.radio.send(.found(device, "Test Pendant"))
        h.engine.choose(device)
        h.radio.ready()
        XCTAssertEqual(h.radio.commands, [.status], file: file, line: line)
        XCTAssertEqual(h.radio.lastRequest, ownerRequest, file: file, line: line)
    }

    private func recoveryEvents(_ h: Harness) -> [JournalEvent.Action] {
        h.engine.journal.events.map(\.action).filter { JournalEvent.Action.downloadsOnRecovery.contains($0) || $0 == .batchRequested }
    }

    private func forbidStorageWrites(_ h: Harness, file: StaticString = #filePath, line: UInt = #line) {
        h.radio.storageWriter = { _ in XCTFail("No storage-free or ACK write may be submitted", file: file, line: line) }
    }

    func testOwnerReplyFixtureMatchesTheReportedDump() async {
        let reply = ownerDownloadsOnReply()
        let dump = StatusPayloadDump(payload: reply).compact
        XCTAssertTrue(dump.hasPrefix("74 bytes: 5:len 64 {5.2:len 0 5.3:len 3 {5.3.1=5000} 5.4=20 5.5:len 22 {5.5.1=2801689 "
            + "5.5.2=2824690 5.5.3=272740 5.5.4=72231 5.5.5=95232} 5.6=1 5.7:len 2 {5.7.1=2} 5.8=1 5.9:len 21 {"), dump)
        XCTAssertTrue(dump.hasSuffix("}} 6:len 6 {6.1=571422364}"), dump)
        XCTAssertEqual(TrialStorageSnapshot.batchStoppedDiagnosis(reply, requestID: ownerRequest), .downloadsOn(mode: 1))
        XCTAssertEqual(try TrialStorageSnapshot.confirmsBatchStopped(reply, requestID: ownerRequest), false)
        XCTAssertEqual(TrialStorageSnapshot.correlatedDownloadsOnMode(reply, requestID: ownerRequest), 1)
        for mode: UInt64 in [2, 3] {
            XCTAssertEqual(TrialStorageSnapshot.correlatedDownloadsOnMode(ownerDownloadsOnReply(mode: mode), requestID: ownerRequest), mode)
        }
        // Not correlated, unknown mode, OFF, or otherwise invalid: never treated as downloads left on.
        XCTAssertNil(TrialStorageSnapshot.correlatedDownloadsOnMode(reply, requestID: ownerRequest + 1))
        XCTAssertNil(TrialStorageSnapshot.correlatedDownloadsOnMode(ownerDownloadsOnReply(mode: 4), requestID: ownerRequest))
        XCTAssertNil(TrialStorageSnapshot.correlatedDownloadsOnMode(ownerDownloadsOnReply(mode: 0), requestID: ownerRequest))
        XCTAssertNil(TrialStorageSnapshot.correlatedDownloadsOnMode(ownerDownloadsOnReply(extra: scalar(10, 4)), requestID: ownerRequest))
        XCTAssertNil(TrialStorageSnapshot.correlatedDownloadsOnMode(message(5, scalar(6, 1)) + message(6, scalar(1, UInt64(ownerRequest))),
                                                                     requestID: ownerRequest), "storage status is required")
        XCTAssertNil(TrialStorageSnapshot.correlatedDownloadsOnMode(ownerDownloadsOnReply() + scalar(7, 1), requestID: ownerRequest))
        // The same reply with OFF passes the unchanged check.
        XCTAssertEqual(try TrialStorageSnapshot.confirmsBatchStopped(ownerDownloadsOnReply(mode: 0), requestID: ownerRequest), true)
        let snapshot = try? TrialStorageSnapshot(payload: reply)
        XCTAssertEqual(snapshot?.freePages, 72_231)
        XCTAssertEqual(snapshot?.totalPages, 95_232)
    }

    func testDownloadsLeftOnGetsOneRecoveryStopThenConfirmedOffThenTheBatchEndsWithItsOwnStop() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        forbidStorageWrites(h)
        preflight(h)
        h.radio.send(.payload(ownerDownloadsOnReply(request: ownerRequest)))
        XCTAssertEqual(h.radio.commands, [.status, .stopBatch])
        XCTAssertEqual(h.engine.phase, .checkingStatus)
        XCTAssertNil(h.engine.journal.active)
        XCTAssertFalse(h.engine.recoveryNeeded)
        let found = try XCTUnwrap(h.engine.journal.events.last)
        XCTAssertEqual(found.action, .foundDownloadsOn)
        XCTAssertEqual(found.requestID, ownerRequest)
        XCTAssertEqual(found.peripheral, device)
        XCTAssertTrue(h.engine.message.hasPrefix(SyncEngine.downloadsLeftOn), h.engine.message)
        // The refused but correlated reply still updates the displayed storage use, with its time.
        XCTAssertEqual(try XCTUnwrap(services.state.storageFraction), 23_001.0 / 95_232, accuracy: 1e-9)
        XCTAssertEqual(services.state.storageObserved, h.clock.date)
        XCTAssertEqual(h.engine.diagnostics.statusRejections.last?.code, "downloadsOn")

        // Repeats of the refused reply, an unsolicited battery message and status without a response send nothing.
        h.radio.send(.payload(ownerDownloadsOnReply(request: ownerRequest)))
        h.radio.send(.payload(scalar(7, 1)))
        h.radio.send(.payload(message(5, scalar(6, 1))))
        XCTAssertEqual(h.radio.commands, [.status, .stopBatch])

        h.radio.send(.wrote(.stopBatch))
        XCTAssertEqual(h.radio.commands, [.status, .stopBatch, .status])
        let confirming = h.radio.lastRequest
        // OFF for the earlier request can no longer satisfy the preflight.
        h.radio.send(.payload(status(oldest: 10, newest: 13, request: ownerRequest)))
        XCTAssertEqual(h.engine.phase, .checkingStatus)
        XCTAssertEqual(h.radio.commands.count, 3)
        h.radio.send(.payload(status(oldest: 10, newest: 13, request: confirming)))
        XCTAssertEqual(h.engine.phase, .receiving)
        XCTAssertEqual(h.radio.commands, [.status, .stopBatch, .status, .startBatch])
        XCTAssertEqual(recoveryEvents(h), [.foundDownloadsOn, .downloadsOnStopConfirmed, .batchRequested])
        XCTAssertEqual(h.engine.journal.events.first { $0.action == .downloadsOnStopConfirmed }?.requestID, confirming)
        XCTAssertEqual(h.engine.journal.active?.batchMayBeActive, true)

        deliver(h, Array(10...13))
        XCTAssertEqual(h.radio.commands.last, .stopBatch)
        h.radio.send(.wrote(.stopBatch))
        h.radio.send(.payload(offStatus(request: h.radio.lastRequest)))
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(h.engine.lastOutcome?.result, .complete)
        XCTAssertEqual(h.engine.lastOutcome?.newPages, 4)
        XCTAssertNil(h.engine.journal.active)
        // Two STOPs in one attempt, by rule: at most one recovery STOP (before any batch is journaled), then the
        // normal STOP that ends the journaled batch, which the recovery limit never counts.
        XCTAssertEqual(h.radio.commands, [.status, .stopBatch, .status, .startBatch, .stopBatch, .status])
    }

    func testUnconfirmedRecoveryStopFailsCleanlyWithBackoffAndOnlyOneRecoveryStopPerAttempt() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        forbidStorageWrites(h)
        h.engine.launch()
        startSync(h, oldest: 1, newest: 1)
        deliver(h, [1])
        confirmStop(h)
        XCTAssertEqual(services.state.failures, 0)
        let before = h.radio.commands.count

        // An automatic attempt: the STOP is written but no matching OFF reply arrives.
        h.clock.date += 3600
        h.engine.wakeAutomatic(.refresh)
        h.radio.send(.found(device, "Test Pendant"))
        h.radio.ready()
        h.radio.send(.payload(ownerDownloadsOnReply(request: h.radio.lastRequest)))
        XCTAssertEqual(Array(h.radio.commands.dropFirst(before)), [.status, .stopBatch])
        h.radio.send(.wrote(.stopBatch))
        h.radio.send(.payload(ownerDownloadsOnReply(request: h.radio.lastRequest - 1)))
        XCTAssertEqual(Array(h.radio.commands.dropFirst(before)), [.status, .stopBatch, .status])
        XCTAssertEqual(h.scheduler.live?.seconds, h.engine.timing.stop)
        h.scheduler.fire()
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(Array(h.radio.commands.dropFirst(before)), [.status, .stopBatch, .status])
        XCTAssertTrue(h.engine.message.hasPrefix(SyncEngine.downloadsLeftOn + " Keeper sent one stop, but the Pendant didn’t confirm "
                                                 + "that downloads are off."), h.engine.message)
        XCTAssertNil(h.engine.journal.active)
        XCTAssertFalse(h.engine.recoveryNeeded)
        XCTAssertEqual(recoveryEvents(h).suffix(2), [.foundDownloadsOn, .downloadsOnStopUnconfirmed])
        XCTAssertEqual(services.state.failures, 1)
        XCTAssertEqual(services.state.retryAt, h.clock.date + 300)

        // The next attempt waits for the backoff, then gets its own single STOP. A matching reply still reporting
        // downloads on ends that attempt at once.
        h.engine.wakeAutomatic(.interval)
        XCTAssertEqual(h.engine.phase, .idle)
        h.clock.date += 301
        let second = h.radio.commands.count
        h.engine.wakeAutomatic(.refresh)
        h.radio.send(.found(device, "Test Pendant"))
        h.radio.ready()
        h.radio.send(.payload(ownerDownloadsOnReply(request: h.radio.lastRequest)))
        h.radio.send(.wrote(.stopBatch))
        h.radio.send(.payload(ownerDownloadsOnReply(request: h.radio.lastRequest)))
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(Array(h.radio.commands.dropFirst(second)), [.status, .stopBatch, .status])
        XCTAssertTrue(h.engine.message.contains("(Pendant reported downloads on, mode 1.)"), h.engine.message)
        XCTAssertEqual(services.state.failures, 2)
        XCTAssertEqual(services.state.retryAt, h.clock.date + 600)
        XCTAssertEqual(h.engine.journal.events.filter { $0.action == .foundDownloadsOn }.count, 2)
        XCTAssertEqual(h.engine.journal.events.filter { $0.action == .downloadsOnStopUnconfirmed }.count, 2)
    }

    func testUnknownOrInvalidDownloadsOnReplyIsRefusedWithoutStop() async throws {
        let replies: [(String, (UInt32) -> Data)] = [
            ("unknown mode", { ownerDownloadsOnReply(request: $0, mode: 4) }),
            ("unknown status field", { ownerDownloadsOnReply(request: $0, extra: scalar(10, 4)) }),
            ("other request", { ownerDownloadsOnReply(request: $0 + 1) }),
            ("no response", { _ in message(5, scalar(6, 1)) }),
        ]
        for (name, reply) in replies {
            let h = try Harness()
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            preflight(h)
            h.radio.send(.payload(reply(ownerRequest)))
            XCTAssertEqual(h.engine.phase, .checkingStatus, name)
            h.scheduler.fire()
            XCTAssertEqual(h.engine.phase, .idle, name)
            XCTAssertEqual(h.radio.commands, [.status], name)
            XCTAssertTrue(h.engine.message.hasPrefix("The Pendant didn’t confirm that downloads are off."), name)
            XCTAssertTrue(recoveryEvents(h).isEmpty, name)
        }
    }

    func testPagesArrivingDuringTheStopAreIgnoredAndNeverAcknowledged() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        forbidStorageWrites(h)
        preflight(h)
        h.radio.send(.payload(ownerDownloadsOnReply(request: ownerRequest)))
        // A batch someone else started keeps streaming until the STOP lands.
        deliver(h, [2_801_689, 2_801_690, 2_801_691])
        h.radio.send(.wrote(.stopBatch))
        deliver(h, [2_801_692])
        XCTAssertEqual(h.engine.phase, .checkingStatus)
        XCTAssertEqual(h.radio.commands, [.status, .stopBatch, .status])
        XCTAssertNil(h.engine.journal.active)
        XCTAssertNil(h.engine.progress)
        XCTAssertEqual(h.engine.library?.storageEntries.count, 0)
        // The unexamined replies are logged, bounded, for diagnostics only.
        XCTAssertFalse(h.engine.diagnostics.statusRejections.filter { $0.code.hasPrefix("unexamined") }.isEmpty)

        // After OFF, the ordinary batch delivers and archives them under the journal.
        h.radio.send(.payload(status(oldest: 2_801_689, newest: 2_801_692, request: h.radio.lastRequest)))
        XCTAssertEqual(h.radio.commands.last, .startBatch)
        deliver(h, Array(2_801_689...2_801_692))
        h.radio.send(.wrote(.stopBatch))
        h.radio.send(.payload(offStatus(request: h.radio.lastRequest)))
        XCTAssertEqual(h.engine.lastOutcome?.result, .complete)
        XCTAssertEqual(h.engine.lastOutcome?.newPages, 4)
        XCTAssertEqual(h.radio.commands, [.status, .stopBatch, .status, .startBatch, .stopBatch, .status])
    }

    func testDisconnectDuringTheStopIsRecordedUnconfirmedAndLeavesNoGate() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        preflight(h)
        h.radio.send(.payload(ownerDownloadsOnReply(request: ownerRequest)))
        h.radio.drop()
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(h.radio.commands, [.status, .stopBatch])
        XCTAssertNil(h.engine.journal.active)
        XCTAssertFalse(h.engine.recoveryNeeded)
        XCTAssertEqual(recoveryEvents(h), [.foundDownloadsOn, .downloadsOnStopUnconfirmed])

        // A new attempt checks again from the start and has its own single STOP.
        preflightAgain(h)
        h.radio.send(.payload(ownerDownloadsOnReply(request: h.radio.lastRequest)))
        XCTAssertEqual(h.radio.commands, [.status, .stopBatch, .status, .stopBatch])
    }

    private func preflightAgain(_ h: Harness) {
        h.engine.syncNow()
        h.radio.send(.found(device, "Test Pendant"))
        h.radio.ready()
        XCTAssertEqual(h.radio.commands.last, .status)
    }

    // MARK: Review findings: partial pages, malformed fragments, every recovery exit

    private enum RecoveryStage: String { case stopSent, awaitingOff }

    /// Preflight refused with downloads on: Keeper journals `foundDownloadsOn` and sends its recovery STOP. For
    /// `.awaitingOff` the STOP write completes and the confirming status request is sent.
    private func enterRecovery(_ h: Harness, _ stage: RecoveryStage, file: StaticString = #filePath, line: UInt = #line) {
        preflight(h, file: file, line: line)
        h.radio.send(.payload(ownerDownloadsOnReply(request: ownerRequest)))
        XCTAssertEqual(h.radio.commands, [.status, .stopBatch], file: file, line: line)
        guard stage == .awaitingOff else { return }
        h.radio.send(.wrote(.stopBatch))
        XCTAssertEqual(h.radio.commands, [.status, .stopBatch, .status], file: file, line: line)
    }

    private func archiveFiles(_ h: Harness) -> Set<String> {
        let root = h.archiveRoot.standardizedFileURL.path
        guard let walk = FileManager.default.enumerator(at: h.archiveRoot, includingPropertiesForKeys: [.isRegularFileKey]) else { return [] }
        var files = Set<String>()
        for case let url as URL in walk where (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
            files.insert(String(url.standardizedFileURL.path.dropFirst(root.count)))
        }
        return files
    }

    /// The attempt ended without confirmation: the journal says so, no batch was journaled or started, nothing was
    /// archived, partial messages were dropped, and the next attempt gets its own single recovery STOP.
    private func assertRecoveryEndedUnconfirmed(_ h: Harness, _ name: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(h.engine.phase, .idle, name, file: file, line: line)
        XCTAssertNil(h.engine.journal.active, name, file: file, line: line)
        XCTAssertFalse(h.engine.recoveryNeeded, name, file: file, line: line)
        XCTAssertEqual(recoveryEvents(h), [.foundDownloadsOn, .downloadsOnStopUnconfirmed], name, file: file, line: line)
        XCTAssertFalse(h.radio.commands.contains(.startBatch), name, file: file, line: line)
        XCTAssertEqual(h.engine.library?.storageEntries.count, 0, name, file: file, line: line)
        XCTAssertGreaterThanOrEqual(h.radio.partialDiscards, 1, name, file: file, line: line)
        let before = h.radio.commands.count
        preflightAgain(h)
        h.radio.send(.payload(ownerDownloadsOnReply(request: h.radio.lastRequest)))
        XCTAssertEqual(Array(h.radio.commands.dropFirst(before)), [.status, .stopBatch], "\(name): recovery STOP flag reset",
                       file: file, line: line)
        XCTAssertEqual(h.engine.journal.events.filter { $0.action == .foundDownloadsOn }.count, 2, name, file: file, line: line)
    }

    /// One synthetic page notification split into two fragments of one multipart message: every byte but the last,
    /// then the last byte.
    private func splitPage(_ index: UInt32, group: UInt64) -> (first: Data, last: Data) {
        let body = notification([page(index)])
        func fragment(_ sequence: UInt64, _ payload: Data) -> Data {
            var packet = scalar(1, group)
            packet.append(scalar(2, sequence))
            packet.append(scalar(3, 2))
            packet.append(message(4, payload))
            return packet
        }
        return (fragment(0, Data(body.prefix(body.count - 1))), fragment(1, Data(body.suffix(1))))
    }

    /// Review finding 1: a page that began arriving during recovery must never complete the next batch.
    func testPartialPageBegunDuringRecoveryNeverCompletesTheNextBatch() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        forbidStorageWrites(h)
        enterRecovery(h, .stopSent)
        let (first, last) = splitPage(10, group: 9)
        // All but the last byte arrives before the STOP is confirmed.
        h.radio.notify(first)
        h.radio.send(.wrote(.stopBatch))
        h.radio.send(.payload(status(oldest: 10, newest: 10, request: h.radio.lastRequest)))
        XCTAssertEqual(h.radio.commands, [.status, .stopBatch, .status, .startBatch])
        XCTAssertEqual(h.engine.phase, .receiving)
        XCTAssertEqual(h.radio.partialDiscards, 1)
        // The last byte arrives after START. It must not complete the earlier fragment.
        h.radio.notify(last)
        XCTAssertEqual(h.engine.phase, .receiving)
        XCTAssertEqual(h.radio.commands.last, .startBatch)
        XCTAssertEqual(h.engine.library?.storageEntries.count, 0)
        XCTAssertNil(h.engine.lastOutcome)
        XCTAssertEqual(h.engine.journal.active?.batchMayBeActive, true)

        // A complete delivery after START is archived as usual, under the journal.
        var whole = scalar(1, 10)
        whole.append(scalar(3, 1))
        whole.append(message(4, notification([page(10)])))
        h.radio.notify(whole)
        XCTAssertEqual(h.radio.commands.last, .stopBatch)
        h.radio.send(.wrote(.stopBatch))
        h.radio.send(.payload(offStatus(request: h.radio.lastRequest)))
        XCTAssertEqual(h.engine.lastOutcome?.result, .complete)
        XCTAssertEqual(h.engine.lastOutcome?.newPages, 1)
        XCTAssertEqual(h.radio.commands, [.status, .stopBatch, .status, .startBatch, .stopBatch, .status])
    }

    /// Review finding 2: a malformed fragment during recovery is never written to the archive, in either stage,
    /// with or without storage freeing installed. Only a structural diagnostic is kept.
    func testMalformedFragmentDuringRecoveryWritesNothingToTheArchive() async throws {
        for stage in [RecoveryStage.stopSent, .awaitingOff] {
            for withFreeing in [false, true] {
                let name = "\(stage.rawValue), freeing \(withFreeing)"
                let h = try Harness()
                defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
                forbidStorageWrites(h)
                if withFreeing {
                    h.engine.makeFreeing = { library, notify in
                        try KeeperFreeing(archive: library.archive, verifyAudio: { _ in false }, prepareBackup: {}, notify: notify)
                    }
                    h.engine.setStorageForeground(true)
                    h.engine.setProtectedDataAvailable(true)
                }
                enterRecovery(h, stage)
                let before = archiveFiles(h)
                // A fragment header with an out-of-range sequence and a payload the archive must never see.
                var malformed = scalar(1, 9)
                malformed.append(scalar(2, 5))
                malformed.append(scalar(3, 2))
                malformed.append(message(4, Data([0xDE, 0xAD, 0xBE, 0xEF])))
                h.radio.notify(malformed)
                let after = archiveFiles(h)
                if withFreeing {
                    XCTAssertEqual(after.filter { $0.contains("unverified") }, before.filter { $0.contains("unverified") }, name)
                } else {
                    XCTAssertEqual(after, before, name)
                }
                XCTAssertFalse(after.contains { $0.contains("unverified/") }, "\(name): \(after)")
                let entry = try XCTUnwrap(h.engine.diagnostics.statusRejections.last, name)
                XCTAssertEqual(entry.code, "recoveryInvalidFragment", name)
                XCTAssertEqual(entry.payload.byteCount, malformed.count, name)
                // The saved diagnostics hold structure only: no field can carry the fragment's bytes.
                let saved = try String(decoding: Data(contentsOf: h.engine.diagnosticsURL), as: UTF8.self)
                XCTAssertFalse(saved.contains(Data([0xDE, 0xAD, 0xBE, 0xEF]).base64EncodedString()), name)
                assertRecoveryEndedUnconfirmed(h, name)
            }
        }
    }

    /// Every way a recovery attempt can end before confirmation journals `downloadsOnStopUnconfirmed`, persists
    /// nothing, starts no batch and resets the one-recovery-STOP limit for the next attempt.
    func testEveryRecoveryExitIsUnconfirmedPersistsNothingAndResetsTheStopLimit() async throws {
        let exits: [(String, RecoveryStage, (Harness) -> Void)] = [
            ("owner stop", .stopSent, { $0.engine.cancel() }),
            ("owner stop", .awaitingOff, { $0.engine.cancel() }),
            ("background expiry", .stopSent, { $0.engine.backgroundTimeExpiring() }),
            ("background expiry", .awaitingOff, { $0.engine.backgroundTimeExpiring() }),
            ("disconnect", .awaitingOff, { $0.radio.drop() }),
            ("stop timeout", .stopSent, { $0.scheduler.fire() }),
            ("confirmation timeout", .awaitingOff, { $0.scheduler.fire() }),
            ("failing status write", .stopSent, { h in
                h.radio.failingWrite = .status
                h.radio.send(.wrote(.stopBatch))
            }),
        ]
        for (name, stage, exit) in exits {
            let label = "\(name) during \(stage.rawValue)"
            let h = try Harness()
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            forbidStorageWrites(h)
            enterRecovery(h, stage)
            deliver(h, [2_801_689, 2_801_690])
            exit(h)
            assertRecoveryEndedUnconfirmed(h, label)
        }
    }

    func testFailingRecoveryStopWriteIsUnconfirmedAndResetsTheStopLimit() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        forbidStorageWrites(h)
        preflight(h)
        h.radio.failingWrite = .stopBatch
        h.radio.send(.payload(ownerDownloadsOnReply(request: ownerRequest)))
        XCTAssertEqual(h.radio.commands, [.status])
        XCTAssertTrue(h.engine.message.contains("The stop command could not be sent"), h.engine.message)
        assertRecoveryEndedUnconfirmed(h, "failing stop write")
    }

    func testStaleOffReplyDuringTheStopIsNotConfirmation() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        forbidStorageWrites(h)
        enterRecovery(h, .stopSent)
        // OFF, but for the first request: the STOP has not even been written yet.
        h.radio.send(.payload(status(oldest: 10, newest: 13, request: ownerRequest)))
        XCTAssertEqual(h.engine.phase, .checkingStatus)
        XCTAssertEqual(h.radio.commands, [.status, .stopBatch])
        XCTAssertFalse(h.engine.journal.events.contains { $0.action == .downloadsOnStopConfirmed })
        XCTAssertNil(h.engine.journal.active)
        h.scheduler.fire()
        assertRecoveryEndedUnconfirmed(h, "stale OFF")
    }

    /// Review item 4: recording the refused reply and the unexamined pages never writes on the main actor before the
    /// recovery STOP. The writes are queued once, coalesced, and their failure is mirrored on the main actor.
    func testRecoveryDiagnosticsNeverDelayTheStopAndAreCoalesced() async throws {
        let work = BufferedWork()
        work.hold = true
        let policy = SwitchablePolicy()
        let h = try Harness(policy: policy, diagnosticsWork: work)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        forbidStorageWrites(h)
        enterRecovery(h, .stopSent)
        deliver(h, [2_801_689, 2_801_690, 2_801_691], perNotification: 1)
        XCTAssertEqual(h.radio.commands, [.status, .stopBatch])
        XCTAssertEqual(h.engine.diagnostics.statusRejections.count, 4)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.engine.diagnosticsURL.path))
        XCTAssertEqual(work.pendingCount, 1)
        XCTAssertNil(h.engine.diagnosticsProblem)

        policy.failing = true
        work.drain()
        XCTAssertNotNil(h.engine.diagnosticsProblem)
        policy.failing = false
        h.radio.send(.payload(scalar(7, 1)))
        XCTAssertNil(h.engine.diagnosticsProblem)
        let saved = try JSONDecoder.keeper.decode(KeeperDiagnostics.self, from: Data(contentsOf: h.engine.diagnosticsURL))
        XCTAssertEqual(saved.statusRejections.count, 5)
    }

    // MARK: Re-review: the interval between a confirmed OFF and the journaled START

    /// Recovery up to a confirmed OFF, with the archive-readiness check held so the interval before START stays open.
    private func confirmOffWithReadinessHeld(_ h: Harness, _ work: BufferedWork, oldest: UInt32, newest: UInt32,
                                             file: StaticString = #filePath, line: UInt = #line) {
        enterRecovery(h, .awaitingOff, file: file, line: line)
        work.hold = true
        h.radio.send(.payload(status(oldest: oldest, newest: newest, request: h.radio.lastRequest)))
        XCTAssertEqual(h.engine.phase, .checkingStatus, file: file, line: line)
        XCTAssertEqual(work.pendingCount, 1, "archive readiness is held", file: file, line: line)
        XCTAssertEqual(h.radio.commands, [.status, .stopBatch, .status], "no START yet", file: file, line: line)
        XCTAssertEqual(recoveryEvents(h), [.foundDownloadsOn, .downloadsOnStopConfirmed], file: file, line: line)
    }

    func testSlowArchiveReadinessRefreshesTheWindowAfterConfirmedOff() async throws {
        for afterStop in [false, true] {
            let work = BufferedWork()
            let h = try Harness(work: work)
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            forbidStorageWrites(h)
            if afterStop { enterRecovery(h, .awaitingOff) } else { preflight(h) }
            let request = h.radio.lastRequest
            XCTAssertTrue(h.radio.clocks.isEmpty)
            let commandsBeforeWait = h.radio.commands
            let statusTimer = try XCTUnwrap(h.scheduler.live)
            work.hold = true
            h.radio.send(.payload(status(oldest: 10, newest: 13, request: request)))
            XCTAssertEqual(work.pendingCount, 1)

            // The Pendant also reports storage changes without a request ID or download mode.
            let rejections = h.engine.diagnostics.statusRejections.count
            h.radio.send(.payload(status(oldest: 10, newest: 14, request: nil, mode: nil, hasAllFields: nil)))
            h.clock.date += h.engine.timing.status + 1
            XCTAssertEqual(h.scheduler.live?.seconds, h.engine.timing.archiveReadiness)
            XCTAssertEqual(h.engine.phase, .checkingStatus, h.engine.message)
            guard h.engine.phase == .checkingStatus else { continue }
            XCTAssertTrue(statusTimer.cancelled)
            XCTAssertEqual(h.engine.diagnostics.statusRejections.count, rejections)
            XCTAssertEqual(h.radio.commands, commandsBeforeWait)
            XCTAssertNil(h.engine.journal.active)

            work.drain()
            XCTAssertEqual(h.radio.commands, commandsBeforeWait + [.status])
            let refreshed = h.radio.lastRequest
            XCTAssertNotEqual(refreshed, request)
            h.radio.send(.payload(status(oldest: 10, newest: 13, request: request)))
            XCTAssertEqual(h.radio.commands, commandsBeforeWait + [.status], "an old reply cannot start the batch")
            XCTAssertTrue(h.radio.clocks.isEmpty, "the first OFF status expired before archive readiness")
            XCTAssertNil(h.engine.journal.active)
            h.radio.send(.payload(status(oldest: 11, newest: 14, request: refreshed)))
            XCTAssertEqual(h.radio.commands, commandsBeforeWait + [.status, .startBatch])
            XCTAssertEqual(h.radio.clocks.map(\.position), [commandsBeforeWait.count + 1])
            XCTAssertEqual(h.engine.journal.active?.window?.oldest, 11)
        }
    }

    func testArchiveReadinessTimeoutAllowsRetryAndIgnoresLateCompletion() async throws {
        let work = BufferedWork()
        let h = try Harness(work: work)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        preflight(h)
        work.hold = true
        h.radio.send(.payload(status(oldest: 10, newest: 13, request: h.radio.lastRequest)))
        XCTAssertEqual(h.scheduler.live?.seconds, h.engine.timing.archiveReadiness)
        h.scheduler.fire()
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertTrue(h.engine.message.contains("iPhone archive is taking too long"))
        XCTAssertNil(h.engine.journal.active)
        XCTAssertEqual(h.radio.commands, [.status])

        h.engine.syncNow()
        h.radio.send(.found(device, "Original"))
        h.radio.ready()
        work.drain()
        XCTAssertEqual(h.radio.commands, [.status, .status])
        XCTAssertNil(h.engine.journal.active)
        h.radio.send(.payload(status(oldest: 11, newest: 14, request: h.radio.lastRequest)))
        XCTAssertEqual(h.radio.commands, [.status, .status, .startBatch])
        XCTAssertEqual(h.engine.journal.active?.window?.oldest, 11)
    }

    /// Re-review finding 1: a page whose first fragment arrives while archive readiness is pending, and whose last
    /// fragment arrives after START, is never archived and never completes the batch.
    func testPartialPageDuringTheReadinessWaitNeverCompletesTheBatch() async throws {
        let work = BufferedWork()
        let h = try Harness(work: work)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        forbidStorageWrites(h)
        confirmOffWithReadinessHeld(h, work, oldest: 10, newest: 10)
        let (first, last) = splitPage(10, group: 9)
        h.radio.notify(first)
        XCTAssertEqual(h.radio.partialDiscards, 0, "not reset until START")
        work.drain()
        XCTAssertEqual(h.radio.commands, [.status, .stopBatch, .status, .startBatch])
        XCTAssertEqual(h.radio.partialDiscards, 1)
        XCTAssertEqual(recoveryEvents(h), [.foundDownloadsOn, .downloadsOnStopConfirmed, .batchRequested])
        h.radio.notify(last)
        XCTAssertEqual(h.engine.phase, .receiving)
        XCTAssertEqual(h.radio.commands.last, .startBatch)
        XCTAssertEqual(h.engine.library?.storageEntries.count, 0)
        XCTAssertNil(h.engine.lastOutcome)

        var whole = scalar(1, 10)
        whole.append(scalar(3, 1))
        whole.append(message(4, notification([page(10)])))
        h.radio.notify(whole)
        h.radio.send(.wrote(.stopBatch))
        h.radio.send(.payload(offStatus(request: h.radio.lastRequest)))
        XCTAssertEqual(h.engine.lastOutcome?.result, .complete)
        XCTAssertEqual(h.engine.lastOutcome?.newPages, 1)
    }

    /// Re-review finding 1: a malformed fragment while archive readiness is pending is never written to the archive,
    /// no START is sent, and the confirmed STOP is not recorded again as unconfirmed.
    func testMalformedFragmentDuringTheReadinessWaitWritesNothingAndSendsNoStart() async throws {
        let work = BufferedWork()
        let h = try Harness(work: work)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        forbidStorageWrites(h)
        confirmOffWithReadinessHeld(h, work, oldest: 10, newest: 13)
        let before = archiveFiles(h)
        var malformed = scalar(1, 9)
        malformed.append(scalar(2, 5))
        malformed.append(scalar(3, 2))
        malformed.append(message(4, Data([0xDE, 0xAD, 0xBE, 0xEF])))
        h.radio.notify(malformed)
        work.drain()
        XCTAssertEqual(archiveFiles(h), before)
        XCTAssertFalse(archiveFiles(h).contains { $0.contains("unverified") })
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertFalse(h.radio.commands.contains(.startBatch))
        XCTAssertNil(h.engine.journal.active)
        XCTAssertEqual(recoveryEvents(h), [.foundDownloadsOn, .downloadsOnStopConfirmed])
        XCTAssertEqual(h.engine.diagnostics.statusRejections.last?.code, "recoveryInvalidFragment")
        XCTAssertGreaterThanOrEqual(h.radio.partialDiscards, 1)
    }

    /// Re-review finding 3: a correlated downloads-on reply whose storage values contradict each other gets no
    /// recovery and no STOP, exactly as the ordinary preflight refuses the same storage with downloads off.
    func testContradictoryStorageNeverAuthorizesARecoveryStop() async throws {
        func storage(oldest: UInt64, newest: UInt64, free: UInt64, total: UInt64) -> Data {
            var bytes = scalar(1, oldest)
            bytes.append(scalar(2, newest))
            bytes.append(scalar(3, 7))
            bytes.append(scalar(4, free))
            bytes.append(scalar(5, total))
            return bytes
        }
        let minusOne = UInt64(bitPattern: -1)
        // Each fails `agreesWithOccupiedSlots`. `refusedOff` marks the ones the ordinary preflight also refuses at once.
        let cases: [(String, Data, refusedOff: Bool)] = [
            ("forward bounds 10–13, 100 occupied", storage(oldest: 10, newest: 13, free: 99_900, total: 100_000), false),
            ("forward bounds 10–13, 1 occupied", storage(oldest: 10, newest: 13, free: 99_999, total: 100_000), false),
            ("reversed bounds, 3 occupied", storage(oldest: 20, newest: 19, free: 99_997, total: 100_000), true),
            ("no first page, 1 occupied", storage(oldest: 0, newest: minusOne, free: 99_999, total: 100_000), true),
            ("wrapped bounds, full", storage(oldest: 5, newest: 2, free: 0, total: 100), true),
        ]
        for (name, bad, refusedOff) in cases {
            let reply = ownerDownloadsOnReply(request: ownerRequest, storage: bad)
            XCTAssertEqual(try TrialStorageSnapshot(payload: reply).agreesWithOccupiedSlots, false, name)
            let h = try Harness()
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            forbidStorageWrites(h)
            preflight(h)
            h.radio.send(.payload(reply))
            XCTAssertEqual(h.radio.commands, [.status], name)
            XCTAssertTrue(recoveryEvents(h).isEmpty, name)
            h.scheduler.fire()
            XCTAssertEqual(h.engine.phase, .idle, name)
            XCTAssertEqual(h.radio.commands, [.status], name)
            guard refusedOff else { continue }
            let off = try Harness()
            defer { off.close(); try? FileManager.default.removeItem(at: off.root) }
            preflight(off)
            off.radio.send(.payload(ownerDownloadsOnReply(request: ownerRequest, mode: 0, storage: bad)))
            XCTAssertEqual(off.engine.phase, .idle, name)
            XCTAssertEqual(off.radio.commands, [.status], name)
            XCTAssertTrue(off.engine.message.contains("agree, so this sync can"), "\(name): \(off.engine.message)")
        }
        // Agreeing storage under the open, inclusive and empty readings still gets the recovery STOP.
        let agreeing: [(String, Data)] = [
            ("open newest", storage(oldest: 10, newest: 13, free: 99_997, total: 100_000)),
            ("inclusive", storage(oldest: 10, newest: 13, free: 99_996, total: 100_000)),
            ("empty", storage(oldest: 20, newest: 19, free: 100_000, total: 100_000)),
        ]
        for (name, good) in agreeing {
            let h = try Harness()
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            preflight(h)
            h.radio.send(.payload(ownerDownloadsOnReply(request: ownerRequest, storage: good)))
            XCTAssertEqual(h.radio.commands, [.status, .stopBatch], name)
        }
    }

    /// Re-review finding 4: the malformed-fragment diagnostic keeps only the fragment header values. A scalar in any
    /// other field, such as field 4 sent as a varint, never reaches the diagnostics file.
    func testMalformedFragmentDiagnosticKeepsNoPayloadScalars() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        enterRecovery(h, .stopSent)
        let secret: UInt64 = 987_654_321
        var malformed = scalar(1, 9)
        malformed.append(scalar(2, 0))
        malformed.append(scalar(3, 2))
        malformed.append(scalar(4, secret))
        h.radio.notify(malformed)
        let entry = try XCTUnwrap(h.engine.diagnostics.statusRejections.last)
        XCTAssertEqual(entry.code, "recoveryInvalidFragment")
        XCTAssertEqual(entry.payload.fields.map(\.path), ["1", "2", "3", "4"])
        XCTAssertEqual(entry.payload.fields.map(\.value), [9, 0, 2, nil])
        XCTAssertEqual(entry.payload.fields.last?.wireType, 0)
        XCTAssertEqual(entry.payload.compact, "\(malformed.count) bytes: 1=9 2=0 3=2 4:varint")
        let saved = try String(decoding: Data(contentsOf: h.engine.diagnosticsURL), as: UTF8.self)
        XCTAssertFalse(saved.contains(String(secret)), saved)
        XCTAssertFalse(entry.diagnosis.contains(String(secret)), entry.diagnosis)
        XCTAssertEqual(h.engine.phase, .idle)
    }

    /// Round 4 finding 2: only sync attempts hold background time, each with its real expiration handler. A retry
    /// that reaches START right after an attempt ended with a diagnostics write still queued (the window the removed
    /// diagnostics grace used to cover) holds its own assertion, and its expiry sends STOP. That includes a manual
    /// recovery that failed before START.
    func testRetryRightAfterAQueuedDiagnosticsWriteStillStopsOnExpiry() async throws {
        for recoveryFirst in [false, true] {
            let work = BufferedWork()
            let h = try Harness(diagnosticsWork: work)
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            forbidStorageWrites(h)
            if recoveryFirst {
                enterRecovery(h, .awaitingOff)
                work.hold = true
                h.radio.send(.payload(ownerDownloadsOnReply(request: h.radio.lastRequest)))
                XCTAssertEqual(recoveryEvents(h), [.foundDownloadsOn, .downloadsOnStopUnconfirmed])
            } else {
                startSync(h, oldest: 1, newest: 2)
                deliver(h, [1, 2])
                h.radio.send(.wrote(.stopBatch))
                work.hold = true
                h.radio.send(.payload(scalar(7, 1))) // An unexamined reply: recorded, write queued.
                h.radio.send(.payload(offStatus(request: h.radio.lastRequest)))
                XCTAssertEqual(h.engine.lastOutcome?.result, .complete)
            }
            let name = "recovery first: \(recoveryFirst)"
            XCTAssertEqual(h.engine.phase, .idle, name)
            XCTAssertGreaterThanOrEqual(work.pendingCount, 1, "\(name): a diagnostics write is queued")
            XCTAssertNil(h.background.expiration, "\(name): no assertion is kept for diagnostics")
            preflightAgain(h)
            h.radio.send(.payload(status(oldest: 3, newest: 6, request: h.radio.lastRequest)))
            XCTAssertEqual(h.radio.commands.last, .startBatch, name)
            XCTAssertEqual(h.engine.phase, .receiving, name)
            let expire = try XCTUnwrap(h.background.expiration, "\(name): the retry holds its own assertion")
            expire()
            XCTAssertEqual(h.radio.commands.last, .stopBatch, name)
            XCTAssertEqual(h.engine.phase, .stopping, name)
            work.drain()
        }
    }

    // MARK: Re-review round 3: nothing is captured until START is written

    private func wholePage(_ index: UInt32, group: UInt64) -> Data {
        var packet = scalar(1, group)
        packet.append(scalar(3, 1))
        packet.append(message(4, notification([page(index)])))
        return packet
    }

    /// Round 3 finding 1 (Codex and Gemini): background time that runs out after the batch is journaled but before
    /// START moves the batch to `.stopping` with START never written. A page whose first fragment arrived during the
    /// readiness wait, a whole page and a malformed fragment arriving then are never captured, archived or kept as
    /// evidence; the reassembler was reset, and the malformed fragment is the batch's, not recovery's.
    func testBackgroundExpiryBeforeStartAfterRecoveryCapturesNothing() async throws {
        for malformedEnding in [false, true] {
            let work = BufferedWork()
            let h = try Harness(work: work)
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            forbidStorageWrites(h)
            confirmOffWithReadinessHeld(h, work, oldest: 10, newest: 10)
            let (first, last) = splitPage(10, group: 9)
            h.radio.notify(first)
            h.background.remainingBackgroundTime = 1
            work.drain()
            XCTAssertEqual(h.radio.commands, [.status, .stopBatch, .status, .stopBatch], "STOP, never START")
            XCTAssertEqual(h.engine.phase, .stopping)
            XCTAssertEqual(h.engine.journal.active?.batchMayBeActive, true, "the batch was journaled before START")
            XCTAssertEqual(h.radio.partialDiscards, 1, "the reassembler is reset on this exit too")
            let before = archiveFiles(h)
            let rejections = h.engine.diagnostics.statusRejections.count
            h.radio.notify(last)
            h.radio.notify(wholePage(10, group: 10))
            XCTAssertEqual(work.pendingCount, 0, "nothing is submitted for capture")
            if malformedEnding {
                var malformed = scalar(1, 11)
                malformed.append(scalar(2, 5))
                malformed.append(scalar(3, 2))
                malformed.append(message(4, Data([0xDE, 0xAD])))
                h.radio.notify(malformed)
                work.drain()
                XCTAssertEqual(h.engine.diagnostics.statusRejections.count, rejections, "not a recovery fragment")
                XCTAssertFalse(h.engine.diagnostics.statusRejections.contains { $0.code == "recoveryInvalidFragment" })
            } else {
                h.radio.send(.wrote(.stopBatch))
                h.radio.send(.payload(offStatus(request: h.radio.lastRequest)))
                work.drain()
                XCTAssertNil(h.engine.journal.active)
                XCTAssertEqual(h.engine.lastOutcome?.newPages, 0)
            }
            XCTAssertEqual(archiveFiles(h), before, "malformed: \(malformedEnding)")
            XCTAssertEqual(h.engine.library?.storageEntries.count, 0, "malformed: \(malformedEnding)")
            XCTAssertEqual(recoveryEvents(h), [.foundDownloadsOn, .downloadsOnStopConfirmed, .batchRequested])
        }
    }

    /// Round 3 finding 1: a START write that throws after the journal entry is followed by STOP. Whole pages that
    /// arrive during that STOP are never captured or archived, and the outcome counts none of them.
    func testPagesDuringAStopAfterAFailedStartWriteAreNeverArchived() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        forbidStorageWrites(h)
        h.radio.failingWrite = .startBatch
        h.engine.syncNow()
        h.radio.send(.found(device, "Test Pendant"))
        h.engine.choose(device)
        h.radio.ready()
        h.radio.send(.payload(status(oldest: 0, newest: 9, request: h.radio.lastRequest)))
        XCTAssertEqual(h.radio.commands, [.status, .stopBatch])
        XCTAssertEqual(h.engine.phase, .stopping)
        let before = archiveFiles(h)
        deliver(h, Array(0...9))
        XCTAssertEqual(h.engine.library?.storageEntries.count, 0)
        XCTAssertEqual(archiveFiles(h), before)
        confirmStop(h)
        XCTAssertNil(h.engine.journal.active)
        XCTAssertEqual(h.engine.lastOutcome?.newPages, 0)
        XCTAssertEqual(h.engine.library?.storageEntries.count, 0)
        XCTAssertEqual(archiveFiles(h), before)
    }

    /// Follow-up: no over-blocking. Once the Pendant acknowledged START, pages are archived and a malformed fragment
    /// is kept as unverified evidence, as on main.
    func testConfirmedBatchKeepsMalformedFragmentEvidence() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 1, newest: 4)
        deliver(h, [1, 2])
        XCTAssertEqual(h.engine.journal.active?.startConfirmed, true)
        XCTAssertEqual(h.engine.library?.storageEntries.count, 2)
        var fragment = scalar(1, 9)
        fragment.append(scalar(2, 5))
        fragment.append(scalar(3, 2))
        fragment.append(message(4, Data([0xDE, 0xAD, 0xBE, 0xEF])))
        h.radio.notify(fragment)
        let unverified = try FileManager.default.contentsOfDirectory(atPath: h.archiveRoot.appending(path: "unverified").path)
        XCTAssertEqual(unverified.count, 1)
        XCTAssertEqual(h.engine.phase, .stopping)
    }

    /// PR #30 finding 2: a page that arrives before START's write response is held and archived once the response
    /// confirms START, so it is not recorded missing.
    func testPageBeforeTheStartResponseIsHeldAndArchived() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.radio.startResponse = .held
        startSync(h, oldest: 1, newest: 2)
        h.radio.send(.payload(notification([page(1)])))
        XCTAssertEqual(h.engine.library?.storageEntries.count, 0, "nothing is persisted before the response")
        h.radio.respondToStart(.success)
        XCTAssertEqual(h.engine.library?.storageEntries.count, 1, "replayed after the confirmation")
        h.radio.send(.payload(notification([page(2)])))
        confirmStop(h)
        XCTAssertEqual(h.engine.lastOutcome?.result, .complete)
        XCTAssertEqual(h.engine.lastOutcome?.missing, 0)
        XCTAssertEqual(h.engine.lastOutcome?.newPages, 2)
    }

    /// PR #30 finding 1: a write error after held traffic discards it unread.
    func testHeldTrafficIsDiscardedOnAStartWriteError() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.radio.startResponse = .held
        startSync(h, oldest: 1, newest: 2)
        h.radio.send(.payload(notification([page(1), page(2)])))
        var fragment = scalar(1, 9)
        fragment.append(scalar(2, 5))
        fragment.append(scalar(3, 2))
        fragment.append(message(4, Data([0xDE, 0xAD, 0xBE, 0xEF])))
        h.radio.notify(fragment) // A malformed fragment, held as well.
        XCTAssertEqual(h.engine.phase, .receiving)
        h.radio.respondToStart(.failure)
        XCTAssertEqual(h.engine.phase, .stopping)
        h.radio.send(.payload(notification([page(1)])))
        confirmStop(h)
        XCTAssertEqual(h.engine.library?.storageEntries.count, 0)
        XCTAssertEqual(h.engine.lastOutcome?.newPages, 0)
        let unverified = h.archiveRoot.appending(path: "unverified").path
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: unverified)) ?? [], [])
        XCTAssertNil(h.engine.journal.active)
    }

    /// PR #30 re-review finding 3: the early-traffic limits count raw notifications and bytes before reassembly, so
    /// fragments of messages that never complete count as well as completed ones. The batch stays receiving while
    /// both counts are within the limits and stops on the first notification over either. The overflow clears the
    /// reassembler's partial messages and the held ones, keeps nothing, and a later write response confirms nothing.
    func testEarlyTrafficLimitsCountRawFragmentsAndCompletedMessages() async throws {
        let limit = SyncEngine.earlyTrafficLimit
        func fragment(_ group: UInt64, _ sequence: UInt64, _ count: UInt64, _ payload: Data) -> Data {
            var packet = scalar(1, group)
            packet.append(scalar(2, sequence))
            packet.append(scalar(3, count))
            packet.append(message(4, payload))
            return packet
        }
        for mode in ["unfinished ATT-sized fragments", "unfinished large fragments", "completed notifications", "completed bytes"] {
            let h = try Harness()
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            h.radio.startResponse = .held
            startSync(h, oldest: 1, newest: 10)
            var count = 0, bytes = 0, stopped = false
            for n in 0..<(limit.notifications + 1) {
                let group = UInt64(n % 32) + 1, piece = UInt64(n / 32)
                var raw: Data?
                var completed: Data?
                switch mode {
                case "unfinished ATT-sized fragments": raw = fragment(group, piece, 201, Data(repeating: 0x10, count: 170))
                case "unfinished large fragments": raw = fragment(group, piece, 201, Data(repeating: 0x10, count: 1000))
                case "completed notifications": raw = fragment(UInt64(n) + 1, 0, 1, Data(repeating: 0, count: 40))
                default: completed = Data(repeating: 0, count: 16 << 10) // Completed messages delivered whole.
                }
                let size = raw?.count ?? completed?.count ?? 0
                let over = count + 1 > limit.notifications || bytes + size > limit.bytes
                if let raw { h.radio.notify(raw) } else if let completed { h.radio.send(.payload(completed)) }
                count += 1
                bytes += size
                if over {
                    XCTAssertEqual(h.engine.phase, .stopping, "\(mode): stops on the first notification over a limit")
                    stopped = true
                    break
                }
                XCTAssertEqual(h.engine.phase, .receiving, "\(mode): within both limits after \(count)")
                if h.engine.phase != .receiving { break }
            }
            XCTAssertTrue(stopped, mode)
            XCTAssertEqual(h.radio.commands.last, .stopBatch, mode)
            if mode.hasPrefix("unfinished") {
                XCTAssertEqual(h.radio.droppedPartials.count, 32, "\(mode): the overflow cleared every partial message")
            }
            h.radio.respondToStart(.success)
            XCTAssertNotEqual(h.engine.journal.active?.startConfirmed, true, mode)
            confirmStop(h)
            XCTAssertEqual(h.engine.library?.storageEntries.count, 0, mode)
            XCTAssertNil(h.engine.journal.active, mode)
            XCTAssertTrue(h.engine.lastOutcome?.note.contains("more than Keeper holds") == true, mode)
        }
    }

    /// PR #30 Gemini 3: `startConfirmed` is durable. A store reloaded from disk sees it after a confirmed START and
    /// not after a failed one, and a journal written by an earlier build, with no `startConfirmed` key, decodes as
    /// unconfirmed. An unconfirmed record writes no key at all.
    func testStartConfirmationIsDurableAndLegacyJournalsDecodeUnconfirmed() async throws {
        for success in [true, false] {
            let h = try Harness()
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            let name = "success: \(success)"
            let support = h.root.appending(path: "Support")
            h.radio.startResponse = .held
            startSync(h, oldest: 1, newest: 2)
            let unconfirmed = try SyncJournalStore(directory: support, policy: TestFilePolicy()).load()
            XCTAssertNil(unconfirmed.active?.startConfirmed, name)
            let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: h.engine.journalURL)) as? [String: Any]
            let active = raw?["active"] as? [String: Any]
            XCTAssertNotNil(active, name)
            XCTAssertNil(active?["startConfirmed"], "\(name): no key for an unconfirmed record")
            h.radio.respondToStart(success ? .success : .failure)
            let saved = try SyncJournalStore(directory: support, policy: TestFilePolicy()).load()
            XCTAssertEqual(saved.active?.id, h.engine.journal.active?.id, name)
            XCTAssertEqual(saved.active?.batchMayBeActive, true, name)
            XCTAssertEqual(saved.active?.startConfirmed, success ? true : nil, name)
            guard success else { continue }

            // The same journal as an earlier build wrote it: no `startConfirmed` key.
            var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: h.engine.journalURL)) as? [String: Any])
            var record = try XCTUnwrap(legacy["active"] as? [String: Any])
            XCTAssertEqual(record["startConfirmed"] as? Bool, true)
            record.removeValue(forKey: "startConfirmed")
            record.removeValue(forKey: "origin")
            legacy["active"] = record
            let old = h.root.appending(path: "Legacy")
            try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: legacy).write(to: old.appending(path: "sync-journal.json"))
            let decoded = try SyncJournalStore(directory: old, policy: TestFilePolicy()).load()
            XCTAssertEqual(decoded.active?.id, saved.active?.id)
            XCTAssertEqual(decoded.active?.batchMayBeActive, true)
            XCTAssertNil(decoded.active?.startConfirmed, "a legacy record is unconfirmed")
            XCTAssertNil(decoded.active?.origin)
        }
    }

    /// PR #30 finding 3: a page begun before START is discarded when START is submitted, so its last fragment after
    /// the confirmation completes nothing; a fragment split across the write response is reassembled and archived.
    func testPartialPageBeforeStartIsDiscardedAndOneAcrossTheResponseIsKept() async throws {
        for acrossResponse in [false, true] {
            let h = try Harness()
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            let name = "across the response: \(acrossResponse)"
            var body = notification([page(10)])
            func fragment(_ sequence: UInt64, _ payload: Data) -> Data {
                var packet = scalar(1, 9)
                packet.append(scalar(2, sequence))
                packet.append(scalar(3, 2))
                packet.append(message(4, payload))
                return packet
            }
            let first = fragment(0, Data(body.prefix(body.count - 1)))
            let last = fragment(1, Data(body.suffix(1)))
            body = Data()
            h.engine.syncNow()
            h.radio.send(.found(device, "Test Pendant"))
            h.engine.choose(device)
            h.radio.ready()
            if acrossResponse { h.radio.startResponse = .held } else { h.radio.notify(first) } // Before START.
            h.radio.send(.payload(status(oldest: 10, newest: 10, request: h.radio.lastRequest)))
            XCTAssertEqual(h.radio.commands.last, .startBatch, name)
            XCTAssertGreaterThanOrEqual(h.radio.partialDiscards, 1, name)
            if acrossResponse {
                h.radio.notify(first)
                h.radio.respondToStart(.success)
            }
            h.radio.notify(last)
            if acrossResponse {
                XCTAssertEqual(h.engine.library?.storageEntries.count, 1, name)
                XCTAssertEqual(h.engine.phase, .stopping, "\(name): the only page arrived")
            } else {
                XCTAssertEqual(h.engine.library?.storageEntries.count, 0, name)
                XCTAssertEqual(h.engine.phase, .receiving, "\(name): page 10 is still missing")
                h.radio.send(.payload(notification([page(10)])))
                XCTAssertEqual(h.engine.library?.storageEntries.count, 1, name)
            }
            confirmStop(h)
            XCTAssertEqual(h.engine.lastOutcome?.result, .complete, name)
        }
    }

    func testJournalRefusesRecoveryEventsWhileABatchIsJournaled() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 1, newest: 2)
        let store = SyncJournalStore(directory: h.engine.journalURL.deletingLastPathComponent(), policy: TestFilePolicy())
        _ = try store.load()
        XCTAssertThrowsError(try store.recordDownloadsOnRecovery(.foundDownloadsOn, peripheral: device, requestID: 1, detail: "x")) {
            XCTAssertEqual($0 as? JournalError, .batchAlreadyActive)
        }
        XCTAssertThrowsError(try store.recordDownloadsOnRecovery(.completed, peripheral: device, requestID: 1, detail: "x"))
    }

    /// Root-cause audit: a Keeper batch whose first page belongs to an older recording session, as in the saved
    /// "Unexpected page 2800364, session 270135" notice, locks storage freeing but is still stopped with STOP and a
    /// correlated OFF. Nothing is freed.
    func testStorageFreeingLockDuringABatchStillStopsWithCorrelatedOff() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        forbidStorageWrites(h)
        h.engine.makeFreeing = { library, notify in
            try KeeperFreeing(archive: library.archive, verifyAudio: { _ in false }, prepareBackup: {}, notify: notify)
        }
        h.engine.setStorageForeground(true)
        h.engine.setProtectedDataAvailable(true)
        startSync(h, oldest: 2_800_364, newest: 2_800_372, session: 270_140)
        let older = scalar(2, 270_135) + scalar(5, 2_800_364) + message(6, scalar(1, 1_767_225_600_000))
        deliver(h, Array(2_800_364...2_800_372), override: [2_800_364: older])
        let notice = try XCTUnwrap(h.engine.storageFreeingNotice)
        XCTAssertTrue(notice.contains("Unexpected page 2800364, session 270135"), notice)
        confirmStop(h)
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertNil(h.engine.journal.active)
        XCTAssertFalse(h.engine.recoveryNeeded)
        XCTAssertEqual(h.radio.commands, [.status, .startBatch, .stopBatch, .status])
        XCTAssertEqual(h.engine.journal.events.map(\.action).suffix(3), [.batchRequested, .correlatedStopStatus, .completed])
    }

    /// Root-cause audit: every exit from a running Keeper batch writes STOP, including a failed start write.
    func testEveryBatchExitSendsStop() async throws {
        let exits: [(String, (Harness) -> Void)] = [
            ("radio failure", { $0.radio.send(.failed("Synthetic failure")) }),
            ("owner stop", { $0.engine.cancel() }),
            ("background expiry", { $0.engine.backgroundTimeExpiring() }),
            ("malformed notification", { $0.radio.send(.invalidPayload(Data([1]), "Synthetic malformed notification")) }),
            ("no first page", { $0.scheduler.fire() }),
        ]
        for (name, exit) in exits {
            let h = try Harness()
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            startSync(h, oldest: 0, newest: 9)
            exit(h)
            XCTAssertEqual(h.radio.commands, [.status, .startBatch, .stopBatch], name)
            XCTAssertEqual(h.engine.journal.active?.batchMayBeActive, true, name)
        }
        // A start write that throws after the journal entry is still followed by STOP.
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.radio.failingWrite = .startBatch
        h.engine.syncNow()
        h.radio.send(.found(device, "Test Pendant"))
        h.engine.choose(device)
        h.radio.ready()
        h.radio.send(.payload(status(oldest: 0, newest: 9, request: h.radio.lastRequest)))
        XCTAssertEqual(h.radio.commands, [.status, .stopBatch])
        XCTAssertEqual(h.engine.phase, .stopping)
        XCTAssertEqual(h.engine.journal.active?.batchMayBeActive, true)
        confirmStop(h)
        XCTAssertNil(h.engine.journal.active)
    }

    /// The Dec 3 10:19:55 pm quiet notice: a relaunch that installs storage freeing re-reports the lock saved by an
    /// earlier batch, stamped with the relaunch time, without any radio command or batch.
    func testSavedLockIsReReportedAtLaunchWithoutAnyBatch() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: "PendantKeeper-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func installFreeing(_ engine: SyncEngine) {
            engine.makeFreeing = { library, notify in
                try KeeperFreeing(archive: library.archive, verifyAudio: { _ in false }, prepareBackup: {}, notify: notify)
            }
            engine.setProtectedDataAvailable(true)
        }
        do {
            let h = try Harness(root: root)
            defer { h.close() }
            installFreeing(h.engine)
            startSync(h, oldest: 2_800_364, newest: 2_800_365, session: 270_140)
            deliver(h, [2_800_364, 2_800_365],
                    override: [2_800_364: scalar(2, 270_135) + scalar(5, 2_800_364) + message(6, scalar(1, 1_767_225_600_000))])
            confirmStop(h)
        }
        // A build without the diagnostics file: the first diagnostics build starts with none.
        try FileManager.default.removeItem(at: root.appending(path: "Support/Diagnostics/status-diagnostics.json"))
        let next = try Harness(root: root)
        defer { next.close() }
        next.clock.date += 26 * 3600
        installFreeing(next.engine)
        let entry = try XCTUnwrap(next.engine.diagnostics.storageFreeing.last)
        XCTAssertTrue(entry.detail.contains("Unexpected page 2800364, session 270135"), entry.detail)
        XCTAssertEqual(entry.first, next.clock.date)
        XCTAssertTrue(next.radio.commands.isEmpty)
        XCTAssertFalse(next.engine.journal.events.contains { $0.date == next.clock.date })
    }

    func testStorageUsedLabelAlwaysNamesItsTime() async {
        XCTAssertEqual(AutoSyncScheduler.storageUsedLabel(fraction: nil, observed: nil), "Awaiting status")
        XCTAssertTrue(AutoSyncScheduler.storageUsedLabel(fraction: 1, observed: nil).hasPrefix("100% "))
        XCTAssertTrue(AutoSyncScheduler.storageUsedLabel(fraction: 95_200.0 / 95_232, observed: nil).hasPrefix(">99% "))
        XCTAssertEqual(AutoSyncScheduler.storageUsedLabel(fraction: 23_001.0 / 95_232, observed: nil), "24% as of the last completed sync")
        let label = AutoSyncScheduler.storageUsedLabel(fraction: 23_001.0 / 95_232, observed: Date(timeIntervalSince1970: 1_796_366_400))
        XCTAssertTrue(label.hasPrefix("24% as of "), label)
        XCTAssertGreaterThan(label.count, "24% as of ".count)
    }

    func testStopConfirmationRepliesAlsoUpdateStorageUse() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 0, newest: 9)
        deliver(h, Array(0...9))
        h.radio.send(.wrote(.stopBatch))
        h.clock.date += 60
        // Refused (downloads still on) but correlated: storage is still read.
        h.radio.send(.payload(status(oldest: 0, newest: 49_999, request: h.radio.lastRequest, mode: 1)))
        XCTAssertEqual(try XCTUnwrap(services.state.storageFraction), 0.5, accuracy: 1e-9)
        XCTAssertEqual(services.state.storageObserved, h.clock.date)
        XCTAssertEqual(h.engine.journal.active?.batchMayBeActive, true)
    }

    @MainActor
    func testDisconnectDetailIsRecordedInDiagnosticsAndOutcomeNote() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 0, newest: 9)
        deliver(h, [0, 1])
        h.radio.drop(detail: "CBError 6: The connection has timed out unexpectedly.")
        let event = try XCTUnwrap(h.engine.diagnostics.bluetoothEvents?.last)
        XCTAssertEqual(event.phase, "receiving")
        XCTAssertEqual(event.received, 2)
        XCTAssertEqual(event.total, 10)
        XCTAssertEqual(event.detail, "CBError 6: The connection has timed out unexpectedly.")
        XCTAssertEqual(h.engine.phase, .finding)
        h.radio.send(.found(device, "Test Pendant"))
        h.radio.ready()
        confirmStop(h)
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(h.engine.lastOutcome?.result, .interrupted)
        XCTAssertTrue(h.engine.lastOutcome?.note.contains("CBError 6: The connection has timed out unexpectedly.") == true,
                      h.engine.lastOutcome?.note ?? "")
        XCTAssertTrue(h.engine.lastOutcome?.note.contains("2 of 10 pages") == true, h.engine.lastOutcome?.note ?? "")
        XCTAssertTrue(h.engine.message.contains("CBError 6: The connection has timed out unexpectedly."), h.engine.message)
    }

    @MainActor
    func testForegroundManualSyncRetriesCleanDropUpToLimitAndStopsCleanly() async throws {
        // Case 1: One drop mid-batch automatically stops and retries cleanly to completion.
        do {
            let h = try Harness()
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            h.engine.setStorageForeground(true)
            startSync(h, oldest: 10, newest: 19)
            deliver(h, [10, 11, 12])
            h.radio.drop(detail: "CBError 6: Timeout")
            XCTAssertEqual(h.engine.phase, .finding)
            XCTAssertTrue(h.engine.message.contains("retry 1 of 3"), h.engine.message)
            h.radio.send(.found(device, "Test Pendant"))
            h.radio.ready()
            confirmStop(h)
            // Cleanup finished and automatically transitioned into a fresh sync connection.
            XCTAssertEqual(h.engine.phase, .connecting)
            h.radio.ready()
            h.radio.send(.payload(status(oldest: 10, newest: 19, request: h.radio.lastRequest)))
            XCTAssertEqual(h.engine.phase, .receiving)
            deliver(h, Array(10...19))
            confirmStop(h)
            XCTAssertEqual(h.engine.phase, .idle)
            XCTAssertEqual(h.engine.lastOutcome?.result, .complete)
            XCTAssertEqual(h.engine.lastOutcome?.replayed, 3)
            XCTAssertEqual(h.engine.lastOutcome?.newPages, 7)
        }

        // Case 2: Dropping 4 times exhausts the 3 retries and settles idle with the disconnect reason visible.
        do {
            let h = try Harness()
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            h.engine.setStorageForeground(true)
            startSync(h, oldest: 10, newest: 19)
            deliver(h, [10])
            for expectedRetry in 1...3 {
                h.radio.drop(detail: "CBError 7: Peripheral disconnected")
                XCTAssertEqual(h.engine.phase, .finding)
                XCTAssertTrue(h.engine.message.contains("retry \(expectedRetry) of 3"), h.engine.message)
                h.radio.send(.found(device, "Test Pendant"))
                h.radio.ready()
                confirmStop(h)
                XCTAssertEqual(h.engine.phase, .connecting)
                h.radio.ready()
                h.radio.send(.payload(status(oldest: 10, newest: 19, request: h.radio.lastRequest)))
                XCTAssertEqual(h.engine.phase, .receiving)
                h.radio.respondToStart(.success)
            }
            // Fourth drop exceeds the retry budget: cleanup stops without restarting again.
            h.radio.drop(detail: "CBError 7: Peripheral disconnected")
            XCTAssertEqual(h.engine.phase, .finding)
            XCTAssertFalse(h.engine.message.contains("retry"), h.engine.message)
            h.radio.send(.found(device, "Test Pendant"))
            h.radio.ready()
            confirmStop(h)
            XCTAssertEqual(h.engine.phase, .idle)
            XCTAssertEqual(h.engine.lastOutcome?.result, .interrupted)
            XCTAssertTrue(h.engine.message.contains("CBError 7: Peripheral disconnected"), h.engine.message)
        }

        // Case 3: Pre-batch disconnect waits briefly and retries; Stop cancels the retry wait cleanly.
        do {
            let h = try Harness()
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            h.engine.setStorageForeground(true)
            startSync(h, oldest: 1, newest: 1)
            deliver(h, [1])
            confirmStop(h)
            h.engine.syncNow()
            h.radio.send(.found(device, "Test Pendant"))
            XCTAssertEqual(h.engine.phase, .connecting)
            h.radio.drop(detail: "CBError 10: Connection failed")
            XCTAssertEqual(h.engine.phase, .finding)
            XCTAssertTrue(h.engine.message.contains("retry 1 of 3"), h.engine.message)
            XCTAssertEqual(h.scheduler.live?.seconds, h.engine.timing.reconnectDelay)
            h.scheduler.fire()
            XCTAssertEqual(h.engine.phase, .finding)
            h.radio.send(.found(device, "Test Pendant"))
            XCTAssertEqual(h.engine.phase, .connecting)
            h.radio.drop(detail: "CBError 10: Connection failed")
            XCTAssertEqual(h.engine.phase, .finding)
            XCTAssertTrue(h.engine.message.contains("retry 2 of 3"), h.engine.message)
            h.engine.cancel()
            XCTAssertEqual(h.engine.phase, .idle)
        }

        // Case 4: Bluetooth turned off never retries automatically.
        do {
            let h = try Harness()
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            h.engine.setStorageForeground(true)
            startSync(h, oldest: 10, newest: 19)
            h.radio.send(.disconnected(KeeperRadioPower.off))
            XCTAssertEqual(h.engine.phase, .idle)
            XCTAssertTrue(h.engine.recoveryNeeded)
        }
    }

    /// The large variant exercises a full older-session replay, without Bluetooth or any storage command.
    @MainActor
    func testCaptureDayChangesAtLocalMidnightAndHandlesOutOfOrderPages() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let archive = try XCTUnwrap(h.engine.library)
        let window = SyncWindow(oldest: 1, newest: 5, session: 3, freePages: 0, totalPages: 5)
        let record = SyncRecord(id: UUID(), peripheral: device, window: window, started: h.clock.date, batchMayBeActive: true)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let midnight = calendar.startOfDay(for: h.clock.date)
        let dates = [midnight - 2, midnight - 1, midnight, midnight + 1, midnight - 30]
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.calendar = calendar
        format.timeZone = .current
        format.dateFormat = "yyyy-MM-dd"
        for (offset, date) in dates.enumerated() {
            let index = UInt32(offset + 1)
            _ = try archive.ingest(page(index, stamp: UInt64(date.timeIntervalSince1970 * 1_000)),
                                   during: record, receivedAt: h.clock.date)
            let entry = try XCTUnwrap(archive.archive.entries.first { $0.index == index })
            XCTAssertTrue(entry.rawPath.hasPrefix("raw/\(format.string(from: date))/"))
        }
    }

    @MainActor
    func testOlderSessionReplayWritesOneWitnessPerPageAcrossReopen() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let archive = try XCTUnwrap(h.engine.library)
        let large = ProcessInfo.processInfo.environment["PENDANT_REPLAY_BENCHMARK"] == "1"
        let count: UInt32 = large ? 95_232 : 12
        let window = SyncWindow(oldest: 1, newest: count, session: 5, freePages: 0, totalPages: UInt64(count))
        let record = SyncRecord(id: UUID(), peripheral: device, window: window, started: Date(), batchMayBeActive: true)
        for index in 1...count { _ = try archive.ingest(page(index), device: device) }
        let start = ContinuousClock.now
        var replays = 0
        for index in 1...count {
            if try archive.ingest(page(index), during: record) == .replay(index) { replays += 1 }
            if large && index.isMultiple(of: count / 4) {
                print("Older-session replay: \(index) pages in \(start.duration(to: .now))")
            }
        }
        XCTAssertEqual(replays, Int(count))
        _ = try archive.ingest(page(1), during: record)
        archive.finishSyncWitnesses(for: record.id)
        _ = try archive.ingest(page(count), during: record)
        archive.finishSyncWitnesses(for: record.id)
        let url = h.archiveRoot.appending(path: "windows/\(record.id.uuidString)/witnesses.jsonl")
        let entries = try Data(contentsOf: url).split(separator: 0x0a)
        XCTAssertEqual(entries.count, Int(count))
        struct Witness: Decodable { let device: String; let session: UInt32; let index: UInt32 }
        let decoder = JSONDecoder()
        for (position, entry) in entries.enumerated() {
            let witness = try decoder.decode(Witness.self, from: entry)
            guard witness.device == device.uuidString, witness.session == 3, witness.index == position + 1 else {
                return XCTFail("Unexpected witness at \(position)")
            }
        }
    }

    @MainActor
    func testWitnessLogExportsReconcilesToleratesTornTailAndKeepsLegacyCompatibility() async throws {
        var h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 100, newest: 103, session: 5)
        let old100 = scalar(2, 2) + scalar(5, 100) + message(6, scalar(1, 10))
        let old101 = scalar(2, 3) + scalar(5, 101) + message(6, scalar(1, 20))
        h.radio.send(.payload(notification([old100, old101])))
        let syncID = try XCTUnwrap(h.engine.journal.active?.id)
        let witnessFolder = h.archiveRoot.appending(path: "windows/\(syncID.uuidString)")
        let logFile = witnessFolder.appending(path: "witnesses.jsonl")
        XCTAssertTrue(FileManager.default.fileExists(atPath: logFile.path))
        // Simulate a torn trailing line without newline after an abrupt power loss.
        let handle = try FileHandle(forUpdating: logFile)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"device\":\"truncated".utf8))
        try handle.close()
        // Also add a legacy per-page witness file for page 102 in a second window to verify backwards compatibility.
        let old102 = scalar(2, 4) + scalar(5, 102) + message(6, scalar(1, 30))
        _ = try XCTUnwrap(h.engine.library).ingest(old102, device: device)
        let legacyJSON = Data("{\"device\":\"\(device.uuidString)\",\"index\":102,\"session\":4}".utf8)
        try legacyJSON.write(to: witnessFolder.appending(path: "102-4.json"))

        h.close()
        h = try Harness(root: h.root)
        h.engine.launch()
        h.radio.send(.found(device, "Original"))
        h.radio.ready()
        confirmStop(h)
        XCTAssertEqual(h.engine.lastOutcome?.missingRanges, [.init(first: 103, last: 103)])
        h.engine.exportArchive(documents: h.documents)
        XCTAssertTrue(h.engine.exportMessage?.hasPrefix("Exported") == true, h.engine.exportMessage ?? "")
    }

    @MainActor
    func testDownloadEstimateAndBreakdownUseOnlyUniqueRequiredPages() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 1, newest: 1)
        deliver(h, [1])
        confirmStop(h)
        XCTAssertEqual(h.engine.spaceStep, .off)
        startSync(h, oldest: 1, newest: 100)
        deliver(h, [1, 1, 2, 2])
        XCTAssertEqual(h.engine.progress?.received, 2)
        XCTAssertEqual(h.engine.progress?.savedInWindow, 1)
        XCTAssertEqual(h.engine.progress?.newInWindow, 1)
        XCTAssertEqual(h.engine.progress?.replayed, 3, "The diagnostic count includes all replays")
        XCTAssertNil(h.engine.progress?.transferEstimate)
        deliver(h, Array(3...31))
        h.clock.date += 3.1
        deliver(h, [32])
        let estimate = try XCTUnwrap(h.engine.displayedProgress?.transferEstimate)
        XCTAssertEqual(estimate, 6.8, accuracy: 0.01)
        XCTAssertEqual(h.engine.displayedProgress?.transferBreakdown, "31 new · 1 already saved")
        deliver(h, Array(33...100))
        XCTAssertNil(h.engine.displayedProgress?.transferEstimate)
        confirmStop(h)
    }

    @MainActor
    func testProtectedTailDoesNotReadAsEmptyOnALargePendant() async {
        XCTAssertTrue(AutoSyncScheduler.storageUsedLabel(fraction: 64.0 / 95_232, observed: nil).hasPrefix("<1%"))
        XCTAssertTrue(AutoSyncScheduler.storageUsedLabel(fraction: 0, observed: nil).hasPrefix("0%"))
        XCTAssertEqual(SyncEngine.BacklogFreeingProgress.percent(free: 32, total: 95_232), "<1%")
        XCTAssertEqual(SyncEngine.BacklogFreeingProgress.percent(free: 95_168, total: 95_232), ">99%")
        XCTAssertEqual(SyncEngine.BacklogFreeingProgress.percent(free: 95_232, total: 95_232), "100%")
    }

    @MainActor
    func testDisplayedProgressThrottlesRapidUpdatesAndPublishesImmediatelyAtBoundaries() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 0, newest: 9)
        XCTAssertEqual(h.engine.displayedProgress?.received, 0)
        deliver(h, [0])
        XCTAssertEqual(h.engine.progress?.received, 1)
        XCTAssertEqual(h.engine.displayedProgress?.received, 1)
        deliver(h, [1, 2, 3, 4])
        XCTAssertEqual(h.engine.progress?.received, 5)
        XCTAssertEqual(h.engine.displayedProgress?.received, 1, "rapid same-tick updates stay throttled")
        h.clock.date += 0.3
        deliver(h, [5])
        XCTAssertEqual(h.engine.progress?.received, 6)
        XCTAssertEqual(h.engine.displayedProgress?.received, 6)
        deliver(h, [6, 7, 8, 9])
        XCTAssertEqual(h.engine.progress?.received, 10)
        XCTAssertEqual(h.engine.displayedProgress?.received, 10, "completion publishes immediately")
    }

    @MainActor
    func testManualSyncContinuesAcrossScreenLockWithReplaysAndNewPagesAndUnlocksCleanly() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.setStorageForeground(true)
        // Archive page 1 first so the next sync has both a replay and new pages across screen lock.
        startSync(h, oldest: 1, newest: 1)
        deliver(h, [1])
        confirmStop(h)

        startSync(h, oldest: 1, newest: 3)
        deliver(h, [1])
        h.engine.setStorageForeground(false)
        h.engine.setProtectedDataAvailable(false)
        XCTAssertEqual(h.engine.phase, .receiving)
        XCTAssertEqual(h.engine.diagnostics.bluetoothEvents?.last?.detail,
                       "Screen locked; continuing sync with open archive")

        deliver(h, [2, 3])
        XCTAssertEqual(h.radio.commands.last, .stopBatch)
        confirmStop(h)
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(h.engine.lastOutcome?.result, .complete)
        XCTAssertEqual(h.engine.lastOutcome?.replayed, 1)
        XCTAssertEqual(h.engine.lastOutcome?.newPages, 2)

        h.engine.returnToForeground(protectedDataAvailable: true)
        XCTAssertTrue(h.engine.canSync)
    }

    @MainActor
    func testActiveStreamingSyncContinuesPastBackgroundTaskExpirationWhilePreStreamAndRefreshStillStop() async throws {
        // Case 1: Active confirmed BLE stream keeps running past UIKit background task expiration.
        do {
            let h = try Harness()
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            h.engine.setStorageForeground(true)
            startSync(h, oldest: 1, newest: 3)
            deliver(h, [1])
            h.engine.setStorageForeground(false)
            h.engine.sceneBackgroundTimeChanged(remaining: 25)
            h.scheduler.fire()
            XCTAssertEqual(h.engine.phase, .receiving)
            XCTAssertEqual(h.radio.commands.last, .startBatch)
            h.background.expiration?()
            XCTAssertEqual(h.engine.phase, .receiving)
            XCTAssertNil(h.background.expiration, "expired background task assertion is released")
            deliver(h, [2, 3])
            XCTAssertEqual(h.radio.commands.last, .stopBatch)
            XCTAssertNotNil(h.background.expiration, "stop acquires a fresh assertion if needed")
            confirmStop(h)
            XCTAssertEqual(h.engine.phase, .idle)
            XCTAssertEqual(h.engine.lastOutcome?.result, .complete)
            XCTAssertNil(h.background.expiration)
        }

        // Case 2: No pages delivered yet still stops when background budget runs out.
        do {
            let h = try Harness()
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            startSync(h, oldest: 1, newest: 3)
            h.engine.sceneBackgroundTimeChanged(remaining: 25)
            h.scheduler.fire()
            XCTAssertEqual(h.engine.phase, .stopping)
            XCTAssertEqual(h.radio.commands.last, .stopBatch)
            confirmStop(h)
            XCTAssertEqual(h.engine.lastOutcome?.result, .incomplete)
        }

        // Case 3: BGAppRefreshTask expiration still stops even when pages are flowing.
        do {
            let services = AutomationSpy()
            let h = try Harness(services: services)
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            h.engine.launch()
            startSync(h, oldest: 1, newest: 1)
            deliver(h, [1])
            confirmStop(h)
            var refreshed: [Bool] = []
            h.engine.backgroundRefresh { refreshed.append($0) }
            h.radio.send(.found(device, "Original"))
            h.radio.ready()
            h.radio.send(.payload(status(oldest: 1, newest: 3, request: UInt32(h.radio.commands.count))))
            deliver(h, [1])
            h.engine.expireRefresh()
            XCTAssertEqual(h.engine.phase, .stopping)
            XCTAssertEqual(h.radio.commands.last, .stopBatch)
            XCTAssertEqual(refreshed, [false])
            confirmStop(h)
        }
    }

    @MainActor
    func testManualSyncReconnectsAndCompletesAfterCleanDropWhileLockedInBackground() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.setStorageForeground(true)
        startSync(h, oldest: 10, newest: 12)
        deliver(h, [10])
        h.engine.setStorageForeground(false)
        h.engine.setProtectedDataAvailable(false)
        XCTAssertEqual(h.engine.phase, .receiving)

        h.radio.drop(detail: "CBError 6: The connection has timed out unexpectedly.")
        XCTAssertEqual(h.engine.phase, .finding)
        XCTAssertTrue(h.engine.message.contains("retry 1 of 3"), h.engine.message)
        h.radio.send(.found(device, "Test Pendant"))
        h.radio.ready()
        confirmStop(h)
        h.radio.ready()
        h.radio.send(.payload(status(oldest: 10, newest: 12, request: h.radio.lastRequest)))
        XCTAssertEqual(h.engine.phase, .receiving)
        deliver(h, [10, 11, 12])
        confirmStop(h)
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(h.engine.lastOutcome?.result, .complete)
        XCTAssertEqual(h.engine.lastOutcome?.replayed, 1)
        XCTAssertEqual(h.engine.lastOutcome?.newPages, 2)
    }

    @MainActor
    func testKeepScreenAwakeCallbackTracksSyncAndExportLifecycle() async throws {
        let work = BufferedWork()
        let h = try Harness(work: work)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        var transitions: [Bool] = []
        h.engine.onKeepScreenAwakeChanged = { transitions.append($0) }
        XCTAssertFalse(h.engine.shouldKeepScreenAwake)

        startSync(h, oldest: 1, newest: 1)
        XCTAssertTrue(h.engine.shouldKeepScreenAwake)
        XCTAssertEqual(transitions, [true])
        deliver(h, [1])
        confirmStop(h)
        XCTAssertFalse(h.engine.shouldKeepScreenAwake)
        XCTAssertEqual(transitions.last, false)
        // Completed sync schedules post-sync storage maintenance, which also toggles keep-awake cleanly.
        XCTAssertEqual(transitions, [true, false, true, false])

        work.hold = true
        h.engine.exportArchive(documents: h.documents)
        XCTAssertTrue(h.engine.shouldKeepScreenAwake)
        XCTAssertEqual(transitions, [true, false, true, false, true])
        work.drain()
        XCTAssertFalse(h.engine.shouldKeepScreenAwake)
        XCTAssertEqual(transitions, [true, false, true, false, true, false])
    }

    @MainActor
    func testLockedSyncUsesLongerStallTimeoutAndRetriesCleanStallToCompletion() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.setStorageForeground(true)
        h.engine.noteLockState(idleTimerDisabled: false, lowPowerMode: false, appState: "active")
        XCTAssertNil(h.engine.diagnostics.bluetoothEvents, "lock state while idle does not add diagnostic noise")

        startSync(h, oldest: 10, newest: 12)
        deliver(h, [10])
        XCTAssertEqual(h.scheduler.live?.seconds, h.engine.timing.stall)
        XCTAssertEqual(h.engine.timing.stall, 45)
        XCTAssertEqual(h.engine.timing.backgroundStall, 120)

        h.engine.setStorageForeground(false)
        h.engine.setProtectedDataAvailable(false)
        h.engine.noteLockState(idleTimerDisabled: true, lowPowerMode: false, appState: "inactive")
        XCTAssertEqual(h.scheduler.live?.seconds, h.engine.timing.backgroundStall)
        XCTAssertEqual(h.engine.diagnostics.bluetoothEvents?.last?.detail,
                       "Lock state: idleTimerDisabled=true, lowPowerMode=false, appState=inactive")

        // Firing the 120s stall timer issues STOP; a clean STOP automatically schedules a reconnect retry.
        h.scheduler.fire()
        XCTAssertEqual(h.engine.phase, .stopping)
        XCTAssertEqual(h.engine.diagnostics.bluetoothEvents?.last?.detail,
                       "No pages received for 120s (stall timeout)")
        confirmStop(h)
        XCTAssertEqual(h.engine.phase, .finding)
        XCTAssertTrue(h.engine.message.contains("retry 1 of 3"), h.engine.message)
        XCTAssertEqual(h.scheduler.live?.seconds, h.engine.timing.reconnectDelay)

        h.scheduler.fire()
        h.radio.send(.found(device, "Test Pendant"))
        h.radio.ready()
        h.radio.send(.payload(status(oldest: 10, newest: 12, request: h.radio.lastRequest)))
        XCTAssertEqual(h.engine.phase, .receiving)
        deliver(h, [10, 11, 12])
        confirmStop(h)
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(h.engine.lastOutcome?.result, .complete)
        XCTAssertEqual(h.engine.lastOutcome?.replayed, 1)
        XCTAssertEqual(h.engine.lastOutcome?.newPages, 2)
    }

    @MainActor
    func testStallWithTimedOutStopCleansUpAndAutomaticallyContinuesSync() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.setStorageForeground(true)
        startSync(h, oldest: 20, newest: 22)
        deliver(h, [20])
        h.engine.setStorageForeground(false)
        h.engine.setProtectedDataAvailable(false)

        // Stall fires, then STOP times out (matching a Pendant that only answers cleanupStop on a fresh link).
        h.scheduler.fire()
        XCTAssertEqual(h.engine.phase, .stopping)
        h.scheduler.fire()
        XCTAssertEqual(h.engine.phase, .finding)
        XCTAssertTrue(h.engine.message.contains("retry 1 of 3"), h.engine.message)
        XCTAssertTrue(h.engine.message.contains("stop the interrupted download and continue"), h.engine.message)

        h.radio.send(.found(device, "Test Pendant"))
        h.radio.ready()
        confirmStop(h)
        XCTAssertEqual(h.engine.phase, .connecting)
        h.radio.ready()
        h.radio.send(.payload(status(oldest: 20, newest: 22, request: h.radio.lastRequest)))
        XCTAssertEqual(h.engine.phase, .receiving)
        deliver(h, [20, 21, 22])
        confirmStop(h)
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(h.engine.lastOutcome?.result, .complete)
        XCTAssertEqual(h.engine.lastOutcome?.replayed, 1)
        XCTAssertEqual(h.engine.lastOutcome?.newPages, 2)
    }

    @MainActor
    func testLockedColdLaunchDoesNotScheduleTranscriptionUntilUnlockedReady() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        // Seed an archive on disk first, then reopen cold while locked.
        let seeded = try Harness(root: root)
        seeded.close()

        let h = try Harness(root: root, cold: true)
        defer { h.close() }
        var scheduled = 0
        h.engine.onArchiveNeedsScheduling = { _ in scheduled += 1 }
        h.engine.setProtectedDataAvailable(false)
        h.engine.launch()
        XCTAssertEqual(h.engine.summary.state, "paused")
        XCTAssertEqual(scheduled, 0, "cold locked open must not trigger transcription scheduling while paused")

        h.engine.returnToForeground(protectedDataAvailable: true)
        XCTAssertEqual(h.engine.summary.state, "ready")
        XCTAssertEqual(scheduled, 1, "returning to foreground unlocked opens the archive and schedules once")
    }

    #if SWIFT_PACKAGE
    @MainActor
    func testFreeArchivedBacklogProgressiveChunksWithOpenNewestAndMultiSession() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.setStorageForeground(true)

        // Seed 400 archived pages across two historical sessions (1000...1199 in session 1, 1200...1399 in session 2),
        // then record the chosen Pendant via a tiny sync of page 1399.
        let library = try XCTUnwrap(h.engine.library)
        func realPage(_ index: UInt32, session: UInt32) -> Data {
            let frame = Data([0xb8]) + Data(repeating: UInt8(index % 200), count: 39)
            let audioChunk = scalar(1, 0) + message(2, message(4, frame) + scalar(11, 1))
            let telemetryChunk = scalar(1, 20) + message(5, scalar(1, 90))
            let body = scalar(1, 1_700_000_000_000 + UInt64(index) * 1_000)
                + message(3, audioChunk) + message(3, telemetryChunk)
            return scalar(2, UInt64(session)) + scalar(4, UInt64(index)) + scalar(5, UInt64(index)) + message(6, body)
        }
        for i in UInt32(1000)...1199 { _ = try library.ingest(realPage(i, session: 1), device: device) }
        for i in UInt32(1200)...1399 { _ = try library.ingest(realPage(i, session: 2), device: device) }
        try h.store.remember(.init(id: device, name: "Real Pendant"))
        h.engine.reloadJournal()
        h.engine.refreshSummary()
        XCTAssertEqual(h.engine.summary.pages, 400)
        XCTAssertTrue(h.engine.canFreeArchivedBacklog)
        h.engine.setAutoFreeAfterSync(true)

        // Simulated Pendant: session 3, open-newest 1400, oldest 1000, total 500, free 100 (400 stored: 1000...1399).
        var simOldest: UInt32 = 1000
        let simNewest: UInt32 = 1400
        let simTotal: UInt64 = 500
        var acks: [UInt32] = []
        var delayOnceOnProbe = true
        var pendingOldestAfterDelay: UInt32?

        h.radio.storageWriter = { token in
            try CommandPolicy.ack(token, scope: token.scope, connection: try XCTUnwrap(h.radio.generation), index: UInt32(acks.count + 1)) { _ in
                acks.append(token.upTo)
                if delayOnceOnProbe {
                    delayOnceOnProbe = false
                    pendingOldestAfterDelay = token.upTo + 1
                } else {
                    simOldest = token.upTo + 1
                }
            }
        }

        func sendOpenNewestStatus(for requestID: UInt32) {
            let free = simTotal - UInt64(simNewest - simOldest)
            h.radio.send(.statusWritten(requestID))
            h.radio.send(.payload(status(oldest: simOldest, newest: simNewest, request: requestID,
                                         free: free, total: simTotal, session: 3)))
        }

        func waitGET(after priorCount: Int) async throws -> UInt32 {
            for _ in 0..<200 {
                if h.radio.commands.count > priorCount && h.radio.commands.last == .status {
                    return h.radio.lastRequest
                }
                await Task.yield()
            }
            XCTFail("Expected GET status")
            return 0
        }

        h.engine.freeArchivedPendantStorage()
        XCTAssertEqual(h.engine.phase, .finding)
        XCTAssertFalse(h.engine.canToggleAutoFreeAfterSync)
        h.engine.setAutoFreeAfterSync(false)
        XCTAssertTrue(h.engine.autoFreeAfterSync)
        h.radio.send(.found(device, "Real Pendant"))
        h.radio.ready()
        XCTAssertEqual(h.engine.phase, .freeing)

        // Initial GET status (oldest 1000, open-newest 1400).
        let req0 = try await waitGET(after: 0)
        // Benign non-storage telemetry notification during freeing must be ignored cleanly.
        h.radio.send(.payload(message(7, scalar(1, 99))))
        sendOpenNewestStatus(for: req0)

        // Chunk 1: 32-page probe (1000...1031).
        for _ in 0..<200 where acks.count < 1 { await Task.yield() }
        XCTAssertEqual(acks, [1031])
        h.radio.send(.storageFreeWritten)
        // First poll returns unchanged oldest (simulating flash erase delay), second poll advances to 1032.
        let req1a = try await waitGET(after: Int(req0))
        sendOpenNewestStatus(for: req1a)
        for _ in 0..<200 where h.scheduler.live?.seconds != 0.5 { await Task.yield() }
        XCTAssertEqual(h.scheduler.live?.seconds, 0.5)
        simOldest = try XCTUnwrap(pendingOldestAfterDelay)
        h.scheduler.fire()
        let req1b = try await waitGET(after: Int(req1a))
        sendOpenNewestStatus(for: req1b)

        // Chunk 2: 256-page chunk (1032...1287).
        for _ in 0..<200 where acks.count < 2 { await Task.yield() }
        XCTAssertEqual(acks, [1031, 1287])
        h.radio.send(.storageFreeWritten)
        let req2 = try await waitGET(after: Int(req1b))
        sendOpenNewestStatus(for: req2)

        // Chunk 3: remaining 48 pages (1288...1335), stopping cleanly at 64-page margin (1336...1399 retained).
        for _ in 0..<200 where acks.count < 3 { await Task.yield() }
        XCTAssertEqual(acks, [1031, 1287, 1335])
        h.radio.send(.storageFreeWritten)
        let req3 = try await waitGET(after: Int(req2))
        sendOpenNewestStatus(for: req3)

        for _ in 0..<200 where h.engine.phase != .idle { await Task.yield() }
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertNil(h.engine.backlogFreeingProgress)
        XCTAssertEqual(acks, [1031, 1287, 1335])
        XCTAssertTrue(h.radio.clocks.isEmpty)
        XCTAssertTrue(h.engine.storageFreeingNotice?.contains("Freed 336 archived pages") == true,
                      h.engine.storageFreeingNotice ?? "")
        XCTAssertTrue(h.engine.diagnostics.bluetoothEvents?.contains { $0.detail.contains("Backlog probe confirmed") } == true)
    }

    @MainActor
    func testFreeArchivedBacklogHaltsImmediatelyWhenPendantDoesNotAdvance() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.setStorageForeground(true)

        let library = try XCTUnwrap(h.engine.library)
        func testPage(_ index: UInt32) -> Data {
            let frame = Data([0xb8]) + Data(repeating: UInt8(index % 200), count: 39)
            let audioChunk = scalar(1, 0) + message(2, message(4, frame) + scalar(11, 1))
            let body = scalar(1, 1_700_000_000_000 + UInt64(index) * 1_000) + message(3, audioChunk)
            return scalar(2, 1) + scalar(4, UInt64(index)) + scalar(5, UInt64(index)) + message(6, body)
        }
        for i in UInt32(1000)...1099 {
            _ = try library.ingest(testPage(i), device: device)
        }
        try h.store.remember(.init(id: device, name: "Real Pendant"))
        h.engine.reloadJournal()
        h.engine.refreshSummary()

        var acks: [UInt32] = []
        h.radio.storageWriter = { token in
            try CommandPolicy.ack(token, scope: token.scope, connection: try XCTUnwrap(h.radio.generation), index: UInt32(acks.count + 1)) { _ in
                acks.append(token.upTo)
            }
        }
        func sendStuckStatus(for requestID: UInt32) {
            h.radio.send(.statusWritten(requestID))
            h.radio.send(.payload(status(oldest: 1000, newest: 1100, request: requestID, free: 400, total: 500, session: 3)))
        }
        func waitGET(after priorCount: Int) async throws -> UInt32 {
            for _ in 0..<200 {
                if h.radio.commands.count > priorCount && h.radio.commands.last == .status { return h.radio.lastRequest }
                await Task.yield()
            }
            XCTFail("Expected GET status")
            return 0
        }

        h.engine.freeArchivedPendantStorage()
        h.radio.send(.found(device, "Real Pendant"))
        h.radio.ready()
        var lastReq = try await waitGET(after: 0)
        sendStuckStatus(for: lastReq)

        for _ in 0..<200 where acks.count < 1 { await Task.yield() }
        XCTAssertEqual(acks, [1031])
        h.radio.send(.storageFreeWritten)

        // 4 polls all return stuck oldest 1000 -> halts immediately with zero additional ACKs.
        lastReq = try await waitGET(after: Int(lastReq))
        sendStuckStatus(for: lastReq)
        for _ in 0..<3 {
            for _ in 0..<200 where h.scheduler.live?.seconds != 0.5 { await Task.yield() }
            XCTAssertEqual(h.scheduler.live?.seconds, 0.5)
            h.scheduler.fire()
            lastReq = try await waitGET(after: Int(lastReq))
            sendStuckStatus(for: lastReq)
        }
        for _ in 0..<200 where h.engine.phase != .idle { await Task.yield() }
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(acks, [1031], "must not send any follow-up ACK when probe did not advance")
        XCTAssertTrue(h.engine.storageFreeingNotice?.contains("kept oldest at 1000") == true,
                      h.engine.storageFreeingNotice ?? "")
    }
    #endif

    @MainActor
    func testRetryAfterIOFaultRecoversEngineAndDiagnosticReportExportsCleanly() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let seeded = try Harness(root: root)
        let seededLib = try XCTUnwrap(seeded.engine.library)
        for i in UInt32(10)...11 {
            let frame = Data([0xb8]) + Data(repeating: UInt8(i), count: 39)
            let chunk = scalar(1, 0) + message(2, message(4, frame) + scalar(11, 1))
            let body = scalar(1, 1_700_000_000_000 + UInt64(i) * 1_000) + message(3, chunk)
            let buf = scalar(2, 1) + scalar(4, UInt64(i)) + scalar(5, UInt64(i)) + message(6, body)
            _ = try seededLib.ingest(buf, device: device)
        }
        seeded.close()

        let faultFile = root.appending(path: "Support/Archive/.fault")
        try Data("io".utf8).write(to: faultFile)

        let h = try Harness(root: root, cold: true)
        defer { h.close() }
        var scheduled = 0
        h.engine.onArchiveNeedsScheduling = { _ in scheduled += 1 }
        h.engine.launch()
        XCTAssertTrue(h.engine.ioFaulted)
        XCTAssertEqual(h.engine.summary.state, "faulted(PendantCore.ArchiveFault.io)")
        XCTAssertFalse(h.engine.canSync)
        XCTAssertEqual(scheduled, 0)

        let report = KeeperDiagnosticReport.build(
            engine: h.engine,
            buildInfo: KeeperBuildInfo(info: ["CFBundleShortVersionString": "0.2.0", "CFBundleVersion": "82", "KeeperGitCommit": "testsha"], appName: "Pendant Keeper"),
            device: .init(iosVersion: "iOS 26.0", deviceModel: "iPhone", lowPowerMode: false, protectedDataAvailable: true, idleTimerDisabled: false, freeSpaceBytes: 50_000_000_000),
            automationProblem: "CoreError error 7"
        )
        XCTAssertTrue(report.contains("Pendant Keeper 0.2.0 (82) · testsha"))
        XCTAssertTrue(report.contains("ioFaulted: true"))
        XCTAssertTrue(report.contains("Archive .fault marker: io"))
        XCTAssertTrue(report.contains("automationProblem: CoreError error 7"))
        let savedURL = try KeeperDiagnosticReport.writeFile(report, in: h.documents)
        XCTAssertTrue(savedURL.lastPathComponent.hasPrefix("Pendant-Keeper-Diagnostics-"))
        XCTAssertEqual(try String(contentsOf: savedURL, encoding: .utf8), report)

        h.engine.retryAfterIOFault()
        XCTAssertFalse(h.engine.ioFaulted)
        XCTAssertEqual(h.engine.summary.state, "ready")
        XCTAssertEqual(h.engine.summary.pages, 2)
        XCTAssertTrue(h.engine.canSync)
        XCTAssertEqual(scheduled, 1)
    }

    func testBackupMigrationMarkerSkipsFullArchiveWalkOnSubsequentOpensAndSummaryCacheTracksIngest() async throws {
        final class CountingFlags: BackupResourceFlags, @unchecked Sendable {
            private let lock = NSLock()
            private var touched: [String] = []
            var count: Int { lock.withLock { touched.count } }
            func reset() { lock.withLock { touched.removeAll() } }
            func setExcluded(_ excluded: Bool, at url: URL) throws {
                lock.withLock { touched.append(url.path) }
            }
        }
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let support = root.appending(path: "Support")
        let documents = root.appending(path: "Documents")
        let archiveRoot = support.appending(path: "Archive")
        let flags = CountingFlags()
        let policy = KeeperArchiveBackupPolicy(support: support, documents: documents, flags: flags)

        let first = try KeeperArchive(root: archiveRoot, protectedDataAvailable: true, policy: policy)
        for i in UInt32(0)..<10 {
            let frame = Data([0xb8]) + Data(repeating: UInt8(i), count: 39)
            let chunk = scalar(1, 0) + message(2, message(4, frame) + scalar(11, 1))
            let body = scalar(1, 1_700_000_000_000 + UInt64(i) * 1_000) + message(3, chunk)
            let buf = scalar(2, 1) + scalar(4, UInt64(i)) + scalar(5, UInt64(i)) + message(6, body)
            _ = try first.ingest(buf, device: device)
        }
        XCTAssertEqual(first.summary().pages, 10)
        // Cached summary call returns identical count and invalidates on new ingest.
        XCTAssertEqual(first.summary().pages, 10)
        let extraFrame = Data([0xb8]) + Data(repeating: 99, count: 39)
        let extraChunk = scalar(1, 0) + message(2, message(4, extraFrame) + scalar(11, 1))
        let extraBody = scalar(1, 1_700_000_011_000) + message(3, extraChunk)
        let extraBuf = scalar(2, 1) + scalar(4, 10) + scalar(5, 10) + message(6, extraBody)
        _ = try first.ingest(extraBuf, device: device)
        XCTAssertEqual(first.summary().pages, 11)

        flags.reset()
        try first.setProtectedDataAvailable(true)
        let firstMigrationCalls = flags.count
        XCTAssertGreaterThan(firstMigrationCalls, 20, "first open migrates all archive children")
        XCTAssertTrue(FileManager.default.fileExists(atPath: support.appending(path: ".archive-backup-migrated-v1").path))
        first.archive.close()

        flags.reset()
        let second = try KeeperArchive(root: archiveRoot, protectedDataAvailable: true, policy: policy)
        defer { second.archive.close() }
        try second.setProtectedDataAvailable(true)
        let secondOpenCalls = flags.count
        XCTAssertLessThan(secondOpenCalls, firstMigrationCalls, "subsequent open runs apply() without re-walking raw/ledger children")
        XCTAssertEqual(second.summary().pages, 11)
    }

    #if SWIFT_PACKAGE
    @MainActor
    func testFreeArchivedBacklogAutoReconnectsOnCBError6AndTimeoutAndShrinksChunkCap() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.setStorageForeground(true)

        let library = try XCTUnwrap(h.engine.library)
        func testPage(_ index: UInt32) -> Data {
            let frame = Data([0xb8]) + Data(repeating: UInt8(index % 200), count: 39)
            let audioChunk = scalar(1, 0) + message(2, message(4, frame) + scalar(11, 1))
            let body = scalar(1, 1_700_000_000_000 + UInt64(index) * 1_000) + message(3, audioChunk)
            return scalar(2, 1) + scalar(4, UInt64(index)) + scalar(5, UInt64(index)) + message(6, body)
        }
        // 600 archived pages: 1000...1599 (open-newest 1600 -> 536 eligible keeping 64 margin -> 1000...1535).
        for i in UInt32(1000)...1599 {
            _ = try library.ingest(testPage(i), device: device)
        }
        try h.store.remember(.init(id: device, name: "Real Pendant"))
        h.engine.reloadJournal()
        h.engine.refreshSummary()

        var simOldest: UInt32 = 1000
        let simNewest: UInt32 = 1600
        let simTotal: UInt64 = 600
        var acks: [UInt32] = []
        h.radio.storageWriter = { token in
            try CommandPolicy.ack(token, scope: token.scope, connection: try XCTUnwrap(h.radio.generation), index: UInt32(acks.count + 1)) { _ in
                acks.append(token.upTo)
                simOldest = token.upTo + 1
            }
        }
        func sendOpenNewestStatus(for requestID: UInt32) {
            let free = simTotal - UInt64(simNewest - simOldest)
            h.radio.send(.statusWritten(requestID))
            h.radio.send(.payload(status(oldest: simOldest, newest: simNewest, request: requestID,
                                         free: free, total: simTotal, session: 3)))
        }
        func waitGET(after priorCount: Int) async throws -> UInt32 {
            for _ in 0..<200 {
                if h.radio.commands.count > priorCount && h.radio.commands.last == .status { return h.radio.lastRequest }
                await Task.yield()
            }
            XCTFail("Expected GET status")
            return 0
        }

        h.engine.freeArchivedPendantStorage()
        h.radio.send(.found(device, "Real Pendant"))
        h.radio.ready()
        var lastReq = try await waitGET(after: 0)
        sendOpenNewestStatus(for: lastReq)

        // Chunk 1: 32-page probe (1000...1031).
        for _ in 0..<200 where acks.count < 1 { await Task.yield() }
        XCTAssertEqual(acks, [1031])
        h.radio.send(.storageFreeWritten)
        lastReq = try await waitGET(after: Int(lastReq))
        sendOpenNewestStatus(for: lastReq)

        // Chunk 2: 256-page chunk (1032...1287) -> simulate CBError 6 drop while waiting for status!
        for _ in 0..<200 where acks.count < 2 { await Task.yield() }
        XCTAssertEqual(acks, [1031, 1287])
        h.radio.send(.storageFreeWritten)
        _ = try await waitGET(after: Int(lastReq))
        h.radio.send(.disconnected(nil, detail: "CBError 6: The connection has timed out unexpectedly."))

        // Engine must stay in .finding (auto-reconnecting, not idle) and keep cumulative progress!
        XCTAssertEqual(h.engine.phase, .finding)
        XCTAssertNotNil(h.engine.backlogFreeingProgress)
        XCTAssertTrue(h.engine.isFreeingBacklog)

        // Fire reconnect delay timer -> reconnects with stepped-down maxChunk = 128!
        for _ in 0..<200 where h.scheduler.live == nil { await Task.yield() }
        h.scheduler.fire()
        h.radio.send(.found(device, "Real Pendant"))
        h.radio.ready()
        let cmdCountAfterReconnect = h.radio.commands.count
        lastReq = try await waitGET(after: cmdCountAfterReconnect)
        sendOpenNewestStatus(for: lastReq)

        // Probe on new connection: 32 pages (1288...1319)
        for _ in 0..<200 where acks.count < 3 { await Task.yield() }
        XCTAssertEqual(acks[2], 1319)
        h.radio.send(.storageFreeWritten)
        lastReq = try await waitGET(after: Int(lastReq))
        sendOpenNewestStatus(for: lastReq)

        // Next chunk MUST be stepped down to 128 pages (1320...1447), NOT 256!
        for _ in 0..<200 where acks.count < 4 { await Task.yield() }
        XCTAssertEqual(acks[3], 1447)
        h.radio.send(.storageFreeWritten)
        lastReq = try await waitGET(after: Int(lastReq))
        sendOpenNewestStatus(for: lastReq)

        // Final chunk: remaining 88 pages (1448...1535)
        for _ in 0..<200 where acks.count < 5 { await Task.yield() }
        XCTAssertEqual(acks[4], 1535)
        h.radio.send(.storageFreeWritten)
        lastReq = try await waitGET(after: Int(lastReq))
        sendOpenNewestStatus(for: lastReq)

        for _ in 0..<200 where h.engine.phase != .idle { await Task.yield() }
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertNil(h.engine.backlogFreeingProgress)
        XCTAssertEqual(simOldest, 1536)
        XCTAssertTrue(h.engine.storageFreeingNotice?.contains("64 pages remain") == true,
                      h.engine.storageFreeingNotice ?? "")
    }

    @MainActor
    func testAutoFreeAfterSyncPersistsAndAutomaticallyFreesMultiSessionOpenNewestPages() async throws {
        try await runAutoFree(.unlocked)
    }

    @MainActor
    func testBackgroundDownloadTracksCommitBeforeChangingAppsDuringAutoFree() async throws {
        for background in [true, false] {
            try await runAutoFree(.unlocked, backgroundAtCommit: background)
        }
    }

    @MainActor
    func testAutoFreeAfterLockedDownloadRechecksWithoutDownloadingAgain() async throws {
        try await runAutoFree(.locked)
        try await runAutoFree(.earlyUnlock)
        try await runAutoFree(.relaunch)
        try await runAutoFree(.automatic)
    }

    @MainActor
    func testAutoFreeAfterLockHonorsOptOutAndRejectsChangedRecorderOrSession() async throws {
        try await runAutoFree(.disabled)
        try await runAutoFree(.changedRecorder)
        try await runAutoFree(.changedSession)
    }

    @MainActor
    func testOnlyMatchingStatusCanConfirmProgressAndInterruptedProgressSurvivesRelaunch() async throws {
        try await runAutoFree(.interruptAfterProbe)
        try await runAutoFree(.resetAfterWrite)
    }

    @MainActor
    func testReLockDoesNotRepeatAnUnconfirmedWrite() async throws {
        try await runAutoFree(.writeInterrupted)
        try await runAutoFree(.lockedAgain)
        try await runAutoFree(.changedCapacity)
    }

    @MainActor
    func testOptOutDuringAutomaticDownloadCompletesSyncWithoutFreeing() async throws {
        try await runAutoFree(.optOutDuringDownload)
    }

    @MainActor
    func testAutoFreeVerifiesInterruptedFilesAndStatusCopiesAfterUnlock() async throws {
        try await runAutoFree(.automatic, interrupted: .duplicates)
        try await runAutoFree(.unlocked, interrupted: .duplicates)
        try await runAutoFree(.locked, interrupted: .different)
        try await runAutoFree(.relaunch, interrupted: .duplicates)
    }

    @MainActor
    func testPendingMismatchDoesNotReplayTheSameFullRangeAfterRelaunch() async throws {
        // Optional large, fully pre-saved window. This exercises the real
        // archive, journal, queue and radio event handlers with synthetic bytes.
        let requested = Int(ProcessInfo.processInfo.environment["KEEPER_REPLAY_TEST_PAGES"] ?? "") ?? 100
        try await runAutoFree(.automatic, interrupted: .different, replayCount: min(100_000, max(100, requested)))
    }

    @MainActor
    func testSizeLimitedCopyAvoidsRepeatedDownloadsBeforeAndAfterRelaunch() async throws {
        let requested = Int(ProcessInfo.processInfo.environment["KEEPER_REPLAY_TEST_PAGES"] ?? "") ?? 100
        try await runAutoFree(.automatic, interrupted: .oversized, replayCount: min(100_000, max(100, requested)))
    }

    @MainActor
    func testFullReplayWithTwoVerifiedCopiesRetainsTheTailAfterUnlock() async throws {
        // The normal fixture spans the probe, a full chunk and a partial
        // chunk. The large fixture runs the same in-process radio and disk.
        let requested = Int(ProcessInfo.processInfo.environment["KEEPER_MATCHED_REPLAY_PAGES"] ?? "") ?? 385
        try await runAutoFree(.automatic, interrupted: .duplicates, replayCount: min(100_000, max(385, requested)))
    }

    @MainActor
    func testFullReplayStartingWithHighEntropyTelemetryRetainsTheTailAfterUnlock() async throws {
        let requested = Int(ProcessInfo.processInfo.environment["KEEPER_TELEMETRY_REPLAY_PAGES"] ?? "") ?? 385
        try await runAutoFree(.automatic, interrupted: .duplicates, replayCount: min(100_000, max(385, requested)),
                              deviceLogs: true)
    }

    @MainActor
    func testLockedWakesPreserveFullBatchWithTwoInterruptedCopiesAndOlderGaps() async throws {
        // Only the unchanged session can release anything after unlock.
        for session: UInt32 in [52, 53] {
            try await runAutoFree(.automatic, interrupted: .duplicates, replayCount: 385,
                                  deviceLogs: true, lockedWakeSession: session)
        }
    }

    #endif

    @MainActor
    func testFullStatusShortcutCannotFreeAnOlderCaptureWithoutAVerifiedStop() async throws {
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        h.engine.setStorageForeground(true)
        h.radio.storageWriter = { _ in XCTFail("A legacy capture cannot authorize a storage request") }
        startSync(h, oldest: 1, newest: 66, free: 0, total: 65)
        let frames = Dictionary(uniqueKeysWithValues: (UInt32(1)...65).map { ($0, realPage($0, session: 3)) })
        deliver(h, Array(1...65), override: frames)
        h.radio.send(.wrote(.stopBatch))
        h.radio.send(.payload(status(oldest: 1, newest: 66, request: h.radio.lastRequest, free: 0, total: 65)))
        XCTAssertEqual(h.engine.lastOutcome?.isClean, true)
        XCTAssertNil(h.engine.lastOutcome?.fullWindowStopSession)
        h.engine.setAutoFreeAfterSync(true)
        let before = h.radio.commands.count
        h.clock.date += 11
        h.engine.wakeAutomatic(.foreground)
        h.radio.send(.found(device, "Synthetic"))
        h.radio.ready()
        h.radio.send(.payload(status(oldest: 1, newest: 66, request: h.radio.lastRequest, free: 0, total: 65)))
        XCTAssertEqual(Array(h.radio.commands.dropFirst(before)), [.status, .startBatch])
        XCTAssertFalse(h.engine.isFreeingBacklog)
        XCTAssertEqual(h.engine.phase, .receiving)
    }

    @MainActor
    func testUnresolvedNonFullVerificationGivesClockATurnAfterRelaunch() async throws {
        let services = AutomationSpy()
        var h = try Harness(services: services)
        let root = h.root
        defer { h.close(); try? FileManager.default.removeItem(at: root) }
        h.engine.setStorageForeground(true)
        try h.store.remember(.init(id: device, name: "Synthetic"))
        h.engine.reloadJournal()
        h.engine.setAutoFreeAfterSync(true)
        let pending = h.archiveRoot.appending(path: "recovery/pending")
        try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: true)
        let file = pending.appending(path: "\(UUID().uuidString)-.pending-\(UUID().uuidString)")
        let saved = realPage(1, session: 3)
        try saved.write(to: file)
        h.engine.refreshSummary()
        for (i, count) in [0, 1, 0, 1].enumerated() {
            if i > 0 {
                h.close()
                services.state = try JSONDecoder().decode(AutoSyncScheduler.State.self, from: JSONEncoder().encode(services.state))
                h = try Harness(root: root, services: services)
                h.engine.setStorageForeground(true)
                h.engine.refreshSummary()
            }
            h.radio.storageWriter = { _ in XCTFail("A deferred clock never authorizes a write") }
            if i == 1 {
                h.radio.replyToClock = false
                h.engine.syncNow()
                h.radio.send(.found(device, "Synthetic"))
                h.radio.ready()
                h.radio.send(.payload(status(oldest: 1, newest: 66, request: h.radio.lastRequest, free: 35, total: 100)))
                h.radio.send(.payload(status(oldest: 1, newest: 66, request: nil, free: 35, total: 100)))
                h.scheduler.fire()
                XCTAssertTrue(h.engine.journal.active?.held == true)
            } else {
                startSync(h, oldest: 1, newest: 66, free: 35, total: 100)
            }
            XCTAssertEqual(h.radio.clocks.count, count)
            h.engine.cancel()
            confirmStop(h)
            XCTAssertEqual(h.engine.phase, .idle)
            XCTAssertEqual(try Data(contentsOf: file), saved)
        }
    }

    @MainActor
    func testRecentFullStatusWithSkippedFilesOrWaitingForUnlockIsReadOnly() async throws {
        for waiting in [false, true] {
            let services = AutomationSpy()
            let h = try Harness(services: services)
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            h.engine.launch()
            h.engine.setStorageForeground(true)
            try h.store.remember(.init(id: device, name: "Synthetic"))
            h.engine.reloadJournal()
            if waiting { h.engine.setAutoFreeAfterSync(true) }
            h.radio.storageWriter = { _ in XCTFail("Status only") }
            startSync(h, oldest: 1, newest: 66, free: 0, total: 65)
            if waiting {
                h.engine.setStorageForeground(false)
                h.engine.setProtectedDataAvailable(false)
            }
            let frames = Dictionary(uniqueKeysWithValues: (UInt32(1)...65).map { ($0, realPage($0, session: 3)) })
            deliver(h, Array(1...65), override: frames)
            h.radio.send(.wrote(.stopBatch))
            func answer() {
                h.radio.send(.payload(status(oldest: 1, newest: 66, request: h.radio.lastRequest, free: 0, total: 65)))
            }
            answer()
            XCTAssertEqual(h.engine.phase, .idle)
            if waiting {
                XCTAssertTrue(h.engine.autoFreeWaitingForUnlock)
            } else {
                let conflicting = realPage(1, session: 3, packets: 25)
                _ = try XCTUnwrap(h.engine.library).ingest(conflicting, device: device)
                h.engine.refreshSummary()
                XCTAssertTrue(h.engine.summary.hasNonPendingEvidence)
                h.engine.setAutoFreeAfterSync(true)
            }
            let count = h.radio.commands.count
            let last = h.engine.lastOutcome
            h.clock.date += 301
            h.engine.wakeAutomatic(.foreground)
            h.radio.send(.found(device, "Synthetic"))
            h.radio.ready()
            answer()
            XCTAssertEqual(Array(h.radio.commands.dropFirst(count)), [.status], h.engine.message)
            XCTAssertEqual(h.engine.phase, .idle)
            XCTAssertEqual(h.engine.lastOutcome?.id, last?.id)
            XCTAssertEqual(h.engine.autoFreeWaitingForUnlock, waiting)
            if waiting {
                // A full recorder can start new sessions without adding any stored page.
                // Don't lose the completed batch while waiting for an unlocked phone.
                for elapsed in [1_200, 8 * 3600, 26 * 3600] {
                    h.clock.date += TimeInterval(elapsed)
                    let before = h.radio.commands.count
                    h.engine.wakeAutomatic(.interval)
                    h.radio.send(.found(device, "Synthetic"))
                    h.radio.ready()
                    h.radio.send(.payload(status(oldest: 1, newest: 66, request: h.radio.lastRequest,
                                                 free: 0, total: 65, session: 9)))
                    XCTAssertEqual(Array(h.radio.commands.dropFirst(before)), [.status])
                    XCTAssertEqual(h.engine.phase, .idle)
                    XCTAssertTrue(h.engine.autoFreeWaitingForUnlock)
                    XCTAssertEqual(h.engine.lastOutcome?.id, last?.id)
                    if h.engine.phase != .idle { return }
                }
            }
        }
    }

    @MainActor
    func testFullManualReplayWithMatchedFilesAndOldGapsDoesNotLoopAcrossSessions() async throws {
        let services = AutomationSpy()
        var h = try Harness(services: services)
        let root = h.root
        defer { h.close(); try? FileManager.default.removeItem(at: root) }
        h.engine.launch()
        h.engine.setStorageForeground(true)
        // An older interrupted window has no binding for its gaps. It must
        // survive even when the latest complete range no longer needs copying.
        startSync(h, oldest: 1, newest: 101, free: 0, total: 100, session: 7)
        deliver(h, [1], override: [1: realPage(1, session: 3)])
        h.engine.cancel()
        confirmStop(h)
        XCTAssertFalse(h.engine.outstanding.isEmpty)
        h.engine.setAutoFreeAfterSync(true)
        let library = try XCTUnwrap(h.engine.library)
        let frames = Dictionary(uniqueKeysWithValues: (UInt32(1)...100).map { ($0, realPage($0, session: 3)) })
        for i in UInt32(2)...100 { _ = try library.ingest(try XCTUnwrap(frames[i]), device: device) }
        let pending = h.archiveRoot.appending(path: "recovery/pending")
        try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: true)
        let file = pending.appending(path: "\(UUID().uuidString)-.pending-\(UUID().uuidString)")
        try XCTUnwrap(frames[5]).write(to: file)
        h.engine.refreshSummary()
        XCTAssertTrue(h.engine.interruptedCopies?.matchesAll == true)
        h.radio.storageWriter = { _ in XCTFail("A changed session cannot free pages") }
        func answer(_ session: UInt32, oldest: UInt32 = 1) {
            h.radio.send(.payload(status(oldest: oldest, newest: oldest + 100, request: h.radio.lastRequest,
                                         free: 0, total: 100, session: session)))
        }
        startSync(h, oldest: 1, newest: 101, free: 0, total: 100, session: 8)
        deliver(h, Array(1...100), override: frames)
        h.radio.send(.wrote(.stopBatch))
        answer(9)
        let completed = try XCTUnwrap(h.engine.lastOutcome)
        XCTAssertEqual(completed.origin, .manual)
        XCTAssertEqual(completed.replayed, 100)
        XCTAssertEqual(completed.newPages, 0)
        XCTAssertEqual(completed.fullWindowStopSession, 9)
        let before = h.radio.commands.count
        for _ in 0..<200 where h.radio.commands.count == before { await Task.yield() }
        XCTAssertEqual(h.radio.commands.count, before + 1)
        h.radio.send(.statusWritten(h.radio.lastRequest))
        answer(10) // The fresh status no longer matches STOP. Refuse the write.
        for _ in 0..<200 where h.engine.phase != .idle { await Task.yield() }
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertTrue(h.engine.storageNoticeForDisplay?.contains("didn’t match the completed sync") == true)
        XCTAssertFalse(h.engine.outstanding.isEmpty)
        let gaps = h.engine.outstanding
        for (i, elapsed) in [11, 301, 3599].enumerated() {
            if i == 2 {
                h.close()
                h = try Harness(root: root, services: services)
                h.radio.storageWriter = { _ in XCTFail("No write after relaunch") }
            }
            h.clock.date = completed.finished + Double(elapsed)
            if i == 2 { h.engine.launch() }
            let prior = h.radio.commands.count
            if h.engine.phase == .idle { h.engine.wakeAutomatic(.foreground) }
            h.radio.send(.found(device, "Synthetic"))
            h.radio.ready()
            answer(11 + UInt32(i))
            XCTAssertEqual(Array(h.radio.commands.dropFirst(prior)), [.status])
            XCTAssertEqual(h.engine.phase, .idle)
            guard h.engine.phase == .idle else { return }
            XCTAssertEqual(h.engine.lastOutcome?.id, completed.id)
            XCTAssertEqual(h.engine.outstanding, gaps)
            XCTAssertEqual(RecentSpeechObserver.access(engine: h.engine, available: true), .ready)
            XCTAssertEqual(try Data(contentsOf: file), frames[5])
        }
        // The fresh status refused the first write. Don't turn that into a
        // day-long hold, and don't move the retry deadline on each poll.
        h.clock.date = completed.finished + 3600
        h.engine.wakeAutomatic(.foreground)
        h.radio.send(.found(device, "Synthetic"))
        h.radio.ready()
        answer(14)
        XCTAssertEqual(h.engine.phase, .receiving)
        guard h.engine.phase == .receiving else { return }
        deliver(h, Array(1...100), override: frames)
        h.radio.send(.wrote(.stopBatch))
        answer(14)
        let count = h.radio.commands.count
        for _ in 0..<200 where h.radio.commands.count == count { await Task.yield() }
        XCTAssertEqual(h.radio.commands.count, count + 1)
        h.radio.send(.statusWritten(h.radio.lastRequest))
        answer(15)
        for _ in 0..<200 where h.engine.phase != .idle { await Task.yield() }
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertTrue(h.engine.storageNoticeForDisplay?.contains("didn’t match the completed sync") == true)
        let retried = try XCTUnwrap(h.engine.lastOutcome)
        XCTAssertNotEqual(retried.id, completed.id)
        XCTAssertEqual(retried.fullWindowStopSession, 14)
        h.clock.date = retried.finished + 3601
        for oldest in [UInt32(1), 2] {
            h.engine.wakeAutomatic(.foreground)
            h.radio.send(.found(device, "Synthetic"))
            h.radio.ready()
            answer(16, oldest: oldest)
            if oldest == 1 { XCTAssertEqual(h.engine.phase, .idle, "Repeated refusal backs off") }
        }
        XCTAssertEqual(h.engine.phase, .receiving)
        XCTAssertEqual(try Data(contentsOf: file), frames[5])
    }

    @MainActor
    func testFullRecorderDistinguishesDeviceLogsFromEncryptedAudioAndAcceptsTheNextDay() async throws {
        let stops: [OldestPageIssue?] = [nil, .encryptedAudio, .unsupportedFormat]
        for stop in stops {
            let blocked = stop == .encryptedAudio
            let services = AutomationSpy()
            let h = try Harness(services: services)
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .current
            let december = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 22, hour: 12)))
            let january = try XCTUnwrap(calendar.date(from: DateComponents(year: 2027, month: 1, day: 2, hour: 12)))
            h.clock.date = january + 3600
            h.engine.launch()
            h.engine.setStorageForeground(true)
            try h.store.remember(.init(id: device, name: "Synthetic"))
            h.engine.reloadJournal()
            h.engine.setAutoFreeAfterSync(true)
            let library = try XCTUnwrap(h.engine.library)
            // 20 ms of mono silence, encoded with libopus at a fixed 16 kb/s
            // in restricted-low-delay mode. The native test decodes the WAV.
            let frame = Data([0xb8, 0xff, 0xfe]) + Data(repeating: 0, count: 37)
            let audio = message(3, message(2, message(4, frame) + scalar(11, 1)))
            let second = Data((0..<50).flatMap { _ in audio })
            let marker = message(3, message(2, message(13, message(2, Data(repeating: 0x33, count: 128)))))
            func pageForTest(_ index: UInt32) -> Data {
                let date = index < 196 ? december : january
                let offset = index < 196 ? UInt64(index) * 20 : UInt64(index - 196) * 1000
                var body = scalar(1, UInt64(date.timeIntervalSince1970 * 1000) + offset)
                if index == 100 {
                    body += message(3, syntheticDeviceLog())
                    if blocked { body += audio + marker }
                } else if stop == .unsupportedFormat, index == 108 {
                    // A short, unsupported packetless record later in the first probe.
                    body += message(3, message(10, message(1, Data([0xff]))))
                } else { body += index < 196 ? audio : second }
                return scalar(2, index < 196 ? 3 : 4) + scalar(5, UInt64(index)) + message(6, body)
            }
            let files = h.archiveRoot.appending(path: "recovery/pending")
            try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
            let pages = Dictionary(uniqueKeysWithValues: (UInt32(100)...199).map { ($0, pageForTest($0)) })
            for i in UInt32(100)...195 {
                let bytes = try XCTUnwrap(pages[i])
                _ = try library.ingest(bytes, device: device)
                if i == 101 || i == 102 {
                    try bytes.write(to: files.appending(path: "\(UUID().uuidString)-.pending-\(UUID().uuidString)"))
                }
            }
            h.engine.refreshSummary()
            XCTAssertEqual(h.engine.summary.days.map(\.day), ["2026-12-22"])
            XCTAssertEqual(h.engine.interruptedCopies?.matched, 2)
            XCTAssertNil(h.engine.fullStorageObserved)
            var oldest: UInt32 = 100
            var writes: [UInt32] = []
            h.radio.storageWriter = { token in
                XCTAssertFalse(blocked, "A real encrypted record must stop the entire prefix")
                if stop == .unsupportedFormat { XCTAssertLessThan(token.upTo, 108) }
                writes.append(token.upTo)
            }
            func complete(_ newest: UInt32, session: UInt32) async throws {
                func answer() {
                    h.radio.send(.payload(status(oldest: oldest, newest: newest, request: h.radio.lastRequest,
                                                 free: 96 - UInt64(newest - oldest), total: 96, session: session)))
                }
                startSync(h, oldest: oldest, newest: newest, free: 96 - UInt64(newest - oldest), total: 96, session: session)
                if oldest == 100 {
                    XCTAssertNotNil(h.engine.fullStorageObserved)
                    XCTAssertEqual(h.engine.automation?.storageUsedLabel(for: device).hasPrefix("100% "), true)
                    deliver(h, [100], override: pages)
                    let report = KeeperDiagnosticReport.build(engine: h.engine)
                    XCTAssertTrue(report.contains("Current oldest page 100: class=suspectedEncrypted"))
                    XCTAssertTrue(report.contains("encryptedAudio=\(blocked)"))
                    XCTAssertTrue(report.contains("deviceReport=\(!blocked)"))
                    XCTAssertFalse(report.contains("ABCDEFGHIJKLMN"))
                    XCTAssertEqual(h.engine.currentFormatWarning != nil, blocked)
                    deliver(h, Array(101..<newest), override: pages)
                } else {
                    deliver(h, Array(oldest..<newest), override: pages)
                }
                h.radio.send(.wrote(.stopBatch))
                var replied = h.radio.lastRequest
                var acknowledged = writes.count
                answer()
                let deadline = ContinuousClock.now.advanced(by: .seconds(10))
                while h.engine.phase != .idle {
                    if writes.count > acknowledged {
                        let through = writes[acknowledged]
                        XCTAssertGreaterThanOrEqual(through, oldest)
                        XCTAssertLessThanOrEqual(through, newest - 65)
                        oldest = through + 1
                        acknowledged += 1
                        h.radio.send(.storageFreeWritten)
                    } else if h.radio.lastRequest != replied, h.radio.commands.last == .status {
                        replied = h.radio.lastRequest
                        h.radio.send(.statusWritten(replied))
                        answer()
                    } else {
                        guard ContinuousClock.now < deadline else { XCTFail(h.engine.message); return }
                        try await Task.sleep(for: .milliseconds(1))
                    }
                }
            }
            try await complete(196, session: 3)
            XCTAssertEqual(h.engine.lastOutcome?.replayed, 96)
            XCTAssertEqual(h.engine.lastOutcome?.oldestPageReport?.encryptedAudio, blocked)
            XCTAssertEqual(h.engine.lastOutcome?.oldestPageReport?.deviceReport, !blocked)
            XCTAssertEqual(h.engine.interruptedCopies?.matched, 2)
            if stop == .unsupportedFormat {
                XCTAssertEqual(writes, [107])
                XCTAssertEqual(h.engine.lastAutoFreeProgress?.freed, 8)
                XCTAssertNil(h.engine.lastConfirmedAutoFree)
                XCTAssertNil(h.engine.fullStorageObserved)
                XCTAssertTrue(h.engine.storageNoticeForDisplay?.contains("108") == true, h.engine.message)
                continue
            }
            if blocked {
                XCTAssertTrue(writes.isEmpty)
                XCTAssertNotNil(h.engine.fullStorageObserved)
                XCTAssertNil(h.engine.lastConfirmedAutoFree)
                XCTAssertEqual(h.engine.lastOldestPageStop?.issue, .encryptedAudio)
                XCTAssertEqual(h.engine.spaceStep, .paused)
                XCTAssertTrue(KeeperDiagnosticReport.build(engine: h.engine).contains("encryptedAudio=true"))
                let prior = h.engine.lastOutcome?.id
                h.clock.date += 3 * 86_400
                let before = h.radio.commands.count
                h.engine.wakeAutomatic(.interval)
                h.radio.send(.found(device, "Synthetic"))
                h.radio.ready()
                h.radio.send(.payload(status(oldest: 100, newest: 196, request: h.radio.lastRequest,
                                             free: 0, total: 96, session: 120)))
                XCTAssertEqual(Array(h.radio.commands.dropFirst(before)), [.status])
                XCTAssertEqual(h.engine.lastOutcome?.id, prior)
                XCTAssertEqual(h.engine.phase, .idle)
                XCTAssertTrue(writes.isEmpty)
                // Keep the fake link idle across unlock so the selected recorder can actually change.
                h.engine.setAutomaticEnabled(false)
                h.engine.setProtectedDataAvailable(false)
                XCTAssertNil(h.engine.fullStorageObserved)
                XCTAssertFalse(KeeperDiagnosticReport.build(engine: h.engine).contains("encryptedAudio=true"))
                h.engine.setProtectedDataAvailable(true)
                let other = UUID()
                try h.store.remember(.init(id: other, name: "Other"))
                h.engine.reloadJournal()
                XCTAssertEqual(h.engine.pendant?.id, other)
                XCTAssertNil(h.engine.fullStorageObserved)
                XCTAssertEqual(h.engine.automation?.storageUsedLabel(for: other), "Awaiting status")
                continue
            }
            XCTAssertEqual(writes, [131])
            XCTAssertEqual(h.engine.lastConfirmedAutoFree?.freed, 32)
            XCTAssertEqual(h.engine.lastConfirmedAutoFree?.remaining, 64)
            XCTAssertNil(h.engine.fullStorageObserved)
            XCTAssertEqual(h.engine.summary.days.map(\.day), ["2026-12-22"])
            h.clock.date += 600
            try await complete(200, session: 4)
            h.engine.refreshSummary()
            XCTAssertEqual(h.engine.lastOutcome?.newPages, 4)
            XCTAssertEqual(h.engine.lastOutcome?.replayed, 64)
            XCTAssertEqual(h.engine.summary.days.map(\.day), ["2026-12-22", "2027-01-02"])
            XCTAssertEqual(h.engine.summary.days.map(\.pages), [96, 4])
            XCTAssertEqual(writes, [131, 135])
            XCTAssertEqual(h.engine.lastConfirmedAutoFree?.remaining, 64)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: files.path).count, 2)
            #if canImport(UIKit) && !SWIFT_PACKAGE
            try await TimelineLayoutTests.checkNewRecordingOnToday(archive: library.archive,
                support: h.root.appending(path: "Support"), january: january)
            #endif
        }
    }

    @MainActor
    func testTwoMatchingInterruptedCopiesDoNotClearAnAmbiguousOldestPage() async throws {
        // Opt in to a full pre-saved range on an isolated test volume.
        let requested = Int(ProcessInfo.processInfo.environment["KEEPER_BLOCKED_REPLAY_PAGES"] ?? "") ?? 65
        let pageCount = min(100_000, max(65, requested))
        let newest = 100 + UInt32(pageCount)
        let services = AutomationSpy()
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        h.engine.setStorageForeground(true)
        try h.store.remember(.init(id: device, name: "Synthetic"))
        h.engine.reloadJournal()
        h.engine.setAutoFreeAfterSync(true)
        let library = try XCTUnwrap(h.engine.library)
        let indices = Array(UInt32(100)..<newest)
        let frames = Dictionary(uniqueKeysWithValues: indices.map { ($0, realPage($0, session: 3)) })
        _ = try library.ingest(realPage(100, session: 2), device: device)
        if pageCount > 65 {
            for i in indices where i != 101 && i != 102 {
                _ = try library.ingest(try XCTUnwrap(frames[i]), device: device)
            }
        }
        let pending = h.archiveRoot.appending(path: "recovery/pending")
        try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: true)
        for i: UInt32 in [101, 102] {
            let saved = try XCTUnwrap(frames[i])
            _ = try library.ingest(saved, device: device)
            try saved.write(to: pending.appending(path: "\(UUID().uuidString)-.pending-\(UUID().uuidString)"))
        }
        h.engine.refreshSummary()
        XCTAssertEqual(h.engine.interruptedCopies?.matched, 2)
        h.radio.storageWriter = { _ in XCTFail("Ambiguous oldest page must prevent every storage write") }
        func answer() {
            h.radio.send(.payload(status(oldest: 100, newest: newest, request: h.radio.lastRequest,
                                         free: 0, total: UInt64(pageCount))))
        }
        let replayStart = ContinuousClock.now
        startSync(h, oldest: 100, newest: newest, free: 0, total: UInt64(pageCount))
        deliver(h, indices, override: frames)
        h.radio.send(.wrote(.stopBatch))
        answer()
        let count = h.radio.commands.count
        for _ in 0..<200 where h.radio.commands.count == count { await Task.yield() }
        XCTAssertEqual(h.radio.commands.count, count + 1)
        h.radio.send(.statusWritten(h.radio.lastRequest))
        answer()
        for _ in 0..<200 where h.engine.phase != .idle { await Task.yield() }
        XCTAssertEqual(h.engine.phase, .idle)
        let completed = try XCTUnwrap(h.engine.lastOutcome)
        XCTAssertTrue(completed.isClean)
        let replayTime = replayStart.duration(to: .now)
        XCTAssertEqual(completed.received, pageCount)
        if pageCount > 65 { XCTAssertEqual(completed.replayed, pageCount) }
        XCTAssertTrue(h.engine.autoFreeAfterSync)
        XCTAssertEqual(h.engine.interruptedCopies?.matched, 2)
        XCTAssertNil(h.engine.lastConfirmedAutoFree)
        XCTAssertNil(h.engine.lastAutoFreeProgress)
        let notice = try XCTUnwrap(h.engine.storageNoticeForDisplay)
        XCTAssertTrue(notice.contains("page 100"), notice)
        XCTAssertTrue(notice.contains("recording sessions"), notice)
        XCTAssertTrue(notice.contains("Nothing was cleared"), notice)
        XCTAssertEqual(h.engine.lastOldestPageStop?.issue, .multipleCopies)
        XCTAssertEqual(h.engine.lastOldestPageStop?.page, 100)
        XCTAssertEqual(h.engine.spaceStep, .paused)
        XCTAssertFalse(h.engine.offerVerificationSync)
        XCTAssertNil(h.engine.pageReviewTarget)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: pending.path).count, 2)
        h.clock.date = completed.finished + 3601
        let before = h.radio.commands.count
        let pollStart = ContinuousClock.now
        h.engine.wakeAutomatic(.foreground)
        h.radio.send(.found(device, "Synthetic"))
        h.radio.ready()
        answer()
        let pollTime = pollStart.duration(to: .now)
        XCTAssertEqual(Array(h.radio.commands.dropFirst(before)), [.status])
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(h.engine.lastOutcome?.id, completed.id)
        XCTAssertTrue(h.engine.message.contains("oldest page"), h.engine.message)
        if pageCount > 65 {
            print("BLOCKED REPLAY pages=\(pageCount) replay=\(replayTime) statusOnly=\(pollTime)")
        }
        XCTAssertEqual(h.engine.lastOldestPageStop?.issue, .multipleCopies)
        h.engine.setProtectedDataAvailable(false)
        XCTAssertNil(h.engine.lastOldestPageStop)
        XCTAssertNil(h.engine.storageNoticeForDisplay)
        XCTAssertNil(h.engine.pageReviewTarget)

        // Round-trip the actual saved scheduler state and reopen the same archive.
        // A manual sync must still work during the automatic retry delay.
        h.close()
        services.state = try JSONDecoder().decode(AutoSyncScheduler.State.self,
                                                   from: JSONEncoder().encode(services.state))
        let next = try Harness(root: h.root, services: services)
        defer { next.close() }
        next.clock.date = completed.finished + 3700
        XCTAssertEqual(next.engine.lastOldestPageStop?.issue, .multipleCopies)
        XCTAssertEqual(next.engine.storageNoticeForDisplay, notice)
        next.radio.storageWriter = { _ in XCTFail("Reopening the app cannot authorize a write") }
        startSync(next, oldest: 100, newest: newest, free: 0, total: UInt64(pageCount))
        XCTAssertNil(next.engine.lastOldestPageStop)
        XCTAssertNil(next.engine.storageNoticeForDisplay)
        next.engine.cancel()
        confirmStop(next)
    }

    @MainActor
    func testReviewOfOldDownloadNeverUsesRadioOrSchedulesAStorageWrite() async throws {
        let services = AutomationSpy()
        let work = BufferedWork()
        let h = try Harness(work: work, services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        h.engine.setStorageForeground(true)
        h.radio.storageWriter = { _ in XCTFail("Read-only review sent a storage request") }
        startSync(h, oldest: 100, newest: 165, free: 0, total: 65)
        let indices = Array(UInt32(100)...164)
        let frames = Dictionary(uniqueKeysWithValues: indices.map { ($0, realPage($0, session: 3)) })
        deliver(h, indices, override: frames)
        h.radio.send(.wrote(.stopBatch))
        h.radio.send(.payload(status(oldest: 100, newest: 165, request: h.radio.lastRequest, free: 0, total: 65)))
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertNil(h.engine.pageReviewTarget)
        h.engine.setAutoFreeAfterSync(true)
        let target = try XCTUnwrap(h.engine.pageReviewTarget)
        let library = try XCTUnwrap(h.engine.library)
        let before = h.radio.commands
        let prior = h.engine.lastOutcome
        let clear = await h.engine.reviewSavedPage(target)
        XCTAssertTrue(clear?.contains("one record") == true)
        _ = try library.ingest(realPage(100, session: 2), device: device)
        let ambiguous = await h.engine.reviewSavedPage(target)
        XCTAssertTrue(ambiguous?.contains("recording sessions") == true)
        XCTAssertNil(services.state.oldestPageStop)
        XCTAssertNil(h.engine.lastConfirmedAutoFree)
        XCTAssertNil(h.engine.lastAutoFreeProgress)
        XCTAssertEqual(h.engine.lastOutcome, prior)
        XCTAssertEqual(h.radio.commands, before)
        XCTAssertEqual(library.archive.entries.count, 66)
        let stale = SyncEngine.PageReviewTarget(sync: UUID(), recorder: device, page: 100, session: 3)
        let staleResult = await h.engine.reviewSavedPage(stale)
        XCTAssertNil(staleResult)
        work.hold = true
        let inFlight = Task { await h.engine.reviewSavedPage(target) }
        for _ in 0..<200 where work.pendingCount == 0 { await Task.yield() }
        XCTAssertGreaterThan(work.pendingCount, 0)
        h.engine.setProtectedDataAvailable(false)
        work.drain()
        let interrupted = await inFlight.value
        XCTAssertNil(interrupted)
        let locked = await h.engine.reviewSavedPage(target)
        XCTAssertNil(locked)
        XCTAssertEqual(h.radio.commands, before)
    }

    @MainActor
    func testOldestPageInspectionDistinguishesMissingSessionArchiveAndAudio() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let library = try XCTUnwrap(h.engine.library)
        func issue(_ page: UInt32, session: UInt32 = 3, epoch: String = KeeperArchive.epoch) throws -> OldestPageIssue? {
            try OldestPageIssue.inspect(archive: library.archive, device: device.uuidString, epoch: epoch,
                                        sessionLimit: session, index: page)
        }
        XCTAssertEqual(try issue(100), .missing)
        _ = try library.ingest(realPage(100, session: 3), device: UUID())
        XCTAssertEqual(try issue(100), .missing)
        _ = try library.ingest(realPage(100, session: 3), device: device)
        XCTAssertNil(try issue(100))
        XCTAssertEqual(try issue(100, session: 2), .laterSession)
        XCTAssertEqual(try issue(100, epoch: "different"), .differentArchive)
        _ = try library.ingest(page(101), device: device)
        XCTAssertEqual(try issue(101), .noAudio)
        _ = try library.ingest(realPage(100, session: 2), device: device)
        XCTAssertEqual(try issue(100), .multipleCopies)
        XCTAssertFalse(OldestPageIssue.missing.repeatedDownloadCannotResolve)
        XCTAssertFalse(OldestPageIssue.laterSession.repeatedDownloadCannotResolve)
        XCTAssertFalse(OldestPageIssue.possiblyEncrypted.repeatedDownloadCannotResolve)

        let log = syntheticDeviceLog()
        let encrypted = message(2, message(13, message(2, Data(repeating: 0x42, count: 160))))
        let unknown = message(10, message(1, Data((0...255).map(UInt8.init))))
        let cases: [(UInt32, Data, OldestPageIssue)] = [
            (102, log, .needsDeviceReplay), (103, encrypted, .encryptedAudio), (104, unknown, .unsupportedFormat)
        ]
        for (index, chunk, expected) in cases {
            let body = scalar(1, 1_796_000_000_000) + message(3, chunk)
            let bytes = scalar(2, 3) + scalar(5, UInt64(index)) + message(6, body)
            _ = try library.ingest(bytes, device: device)
            let report = OldestPageReport(bytes)
            XCTAssertEqual(report.classification, .suspectedEncrypted)
            XCTAssertEqual(report.deviceReport, expected == .needsDeviceReplay)
            XCTAssertEqual(report.encryptedAudio, expected == .encryptedAudio)
            XCTAssertEqual(report.persistentIssue, expected == .needsDeviceReplay ? nil : expected)
            XCTAssertEqual(try issue(index), expected)
            XCTAssertEqual(expected.repeatedDownloadCannotResolve, expected != .needsDeviceReplay)
        }
    }

    @MainActor
    func testFullDownloadRetriesAfterHintWriteFailureOrMatchedCopyEvidenceError() async throws {
        for failHint in [false, true] {
            let services = AutomationSpy()
            let work = BufferedWork()
            let h = try Harness(work: work, services: services)
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            h.engine.launch()
            h.engine.setStorageForeground(true)
            try h.store.remember(.init(id: device, name: "Synthetic"))
            h.engine.reloadJournal()
            h.engine.setAutoFreeAfterSync(true)
            let frames = Dictionary(uniqueKeysWithValues: (UInt32(1)...65).map { ($0, realPage($0, session: 3)) })
            let saved = try XCTUnwrap(frames[1])
            _ = try XCTUnwrap(h.engine.library).ingest(saved, device: device)
            let pending = h.archiveRoot.appending(path: "recovery/pending")
            try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: true)
            let file = pending.appending(path: "\(UUID().uuidString)-.pending-\(UUID().uuidString)")
            try saved.write(to: file)
            h.engine.refreshSummary()
            XCTAssertEqual(h.engine.interruptedCopies?.matched, 1)
            h.radio.storageWriter = { _ in XCTFail("Refused checks must not free any pages") }
            func answer() {
                h.radio.send(.payload(status(oldest: 1, newest: 66, request: h.radio.lastRequest, free: 0, total: 65)))
            }
            startSync(h, oldest: 1, newest: 66, free: 0, total: 65)
            let setting = h.store.directory.appending(path: "auto-free-setting.json")
            let backup = h.root.appending(path: "setting-copy")
            if failHint {
                h.engine.setStorageForeground(false)
                h.engine.setProtectedDataAvailable(false)
                // Deterministic failure of just the deferred check's rename,
                // even if the synthetic tests are running as root.
                try FileManager.default.moveItem(at: setting, to: backup)
                try FileManager.default.createDirectory(at: setting, withIntermediateDirectories: false)
            }
            deliver(h, Array(1...65), override: frames)
            h.radio.send(.wrote(.stopBatch))
            answer()
            let completed = try XCTUnwrap(h.engine.lastOutcome)
            XCTAssertEqual(completed.fullWindowStopSession, 3)
            if failHint {
                XCTAssertFalse(h.engine.autoFreeWaitingForUnlock)
                XCTAssertTrue(h.engine.storageFreeingNotice?.contains("Couldn’t save") == true)
                try FileManager.default.removeItem(at: setting)
                try FileManager.default.moveItem(at: backup, to: setting)
                h.engine.setStorageForeground(true)
                h.engine.setProtectedDataAvailable(true)
            } else {
                let count = h.radio.commands.count
                for _ in 0..<200 where h.radio.commands.count == count { await Task.yield() }
                XCTAssertEqual(h.radio.commands.count, count + 1)
                h.radio.send(.statusWritten(h.radio.lastRequest))
                work.nextError = StorageFreeingError.evidence
                answer()
                for _ in 0..<200 where h.engine.phase != .idle { await Task.yield() }
                XCTAssertTrue(h.engine.storageFreeingNotice?.contains("interrupted files match") == true)
            }
            XCTAssertNil(services.state.interruptedMismatch)
            for elapsed in [301, 3600] {
                h.clock.date = completed.finished + Double(elapsed)
                if h.engine.phase == .idle { h.engine.wakeAutomatic(.foreground) }
                h.radio.send(.found(device, "Synthetic"))
                h.radio.ready()
                answer()
                XCTAssertEqual(h.engine.phase, elapsed == 301 ? .idle : .receiving, h.engine.message)
                if elapsed == 301 { XCTAssertTrue(h.engine.message.contains("retry")) }
                XCTAssertEqual(try Data(contentsOf: file), saved)
            }
        }
    }

    @MainActor
    func testTranscriptCountsAreBoundToOneCompleteDownloadAndHiddenWhileLocked() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        startSync(h, oldest: 50, newest: 53, free: 0, total: 3, session: 10)
        deliver(h, [50, 51, 52])
        confirmStop(h)
        let first = try XCTUnwrap(h.engine.speechDownload)
        XCTAssertTrue(first.includesAudio(device: device.uuidString, session: 3, first: 40, last: 50))
        XCTAssertTrue(first.includesAudio(device: device.uuidString, session: 10, first: 52, last: 60))
        XCTAssertFalse(first.includesAudio(device: device.uuidString, session: 11, first: 50, last: 51))
        XCTAssertFalse(first.includesAudio(device: device.uuidString, session: 3, first: 53, last: 54))
        XCTAssertFalse(first.includesAudio(device: UUID().uuidString, session: 3, first: 50, last: 51))
        XCTAssertFalse(first.includesAudio(device: device.uuidString, session: 3, first: 51, last: 50))
        let all = SpeechProgress.Counts(saved: 400, queued: 2, inCloud: 1, tooShort: 3, retryLimit: 1)
        let clips = SpeechProgress.Counts(saved: 1, queued: 2, inCloud: 0, tooShort: 1, retryLimit: 0)
        let speech = SpeechProgress(library: all, downloadID: first.id, download: clips, queued: 2, recent: 0,
                                    lastRun: h.clock.date, lastSave: h.clock.date, engineUnavailable: false, hadFailure: true)
        let ready = KeeperDiagnosticReport.build(engine: h.engine, speech: speech, speechRunning: true)
        XCTAssertTrue(ready.contains("Transcript library: clips=407 saved=400 queued=2 inCloud=1 short=3 retryLimit=1"))
        XCTAssertTrue(ready.contains("Last download transcripts: clips=4 saved=1 queued=2"))
        XCTAssertTrue(ready.contains("recentWorker=true"))
        XCTAssertTrue(ready.contains("lastFailure=true"))
        XCTAssertTrue(clips.detail.contains("below the minimum length"))
        startSync(h, oldest: 50, newest: 53, free: 0, total: 3, session: 11)
        deliver(h, [50, 51, 52])
        confirmStop(h)
        XCTAssertNotNil(h.engine.speechDownload)
        XCTAssertNil(speech.counts(for: h.engine.speechDownload))
        let waiting = KeeperDiagnosticReport.build(engine: h.engine, speech: speech)
        XCTAssertTrue(waiting.contains("Last download transcripts: awaiting count"))
        h.engine.setProtectedDataAvailable(false)
        let locked = KeeperDiagnosticReport.build(engine: h.engine, speech: speech)
        XCTAssertFalse(locked.contains("clips=407"))
        XCTAssertFalse(locked.contains("lastAutoSave="))
        XCTAssertTrue(locked.contains("transcription counts unavailable while locked"))
    }

    @MainActor
    func testFullReplaySpacingRequiresVerifiedStopAndExpiresFromTheActualDownload() async {
        let scheduler = AutoSyncScheduler(services: AutomationSpy())
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        func window(_ session: UInt32 = 7, _ oldest: UInt32 = 1, _ newest: UInt32 = 95_233,
                    free: UInt64 = 0, total: UInt64 = 95_232) -> SyncWindow {
            SyncWindow(oldest: oldest, newest: newest, session: session, freePages: free, totalPages: total)
        }
        var prior = SyncOutcome(id: UUID(), peripheral: device, window: window(), started: date - 3600,
                                finished: date, result: .complete, received: 95_232, replayed: 95_232, missingRanges: [])
        func deferred(_ live: SyncWindow, elapsed: Double = 11, recorder: UUID = device) -> Bool {
            scheduler.fullReplayPause(live, recorder: recorder, history: [prior], now: date + elapsed) != nil
        }
        XCTAssertFalse(deferred(window()), "A legacy complete capture could have an unverified START hold")
        prior.fullWindowStopSession = 9
        XCTAssertTrue(deferred(window(9)))
        XCTAssertTrue(deferred(window(200), elapsed: 3599))
        XCTAssertFalse(deferred(window(200), elapsed: 3600))
        var repeated: [SyncOutcome] = []
        for (i, hours) in [1, 2, 4, 4].enumerated() {
            let end = date + Double(i) * 18_000
            let outcome = SyncOutcome(id: UUID(), peripheral: device, window: window(9), started: end - 3600,
                                      finished: end, result: .complete, received: 95_232, replayed: 95_232,
                                      fullWindowStopSession: 9, missingRanges: [])
            repeated.append(outcome)
            let deadline = end + Double(hours * 3600)
            XCTAssertEqual(scheduler.fullReplayPause(window(10), recorder: device, history: repeated, now: end),
                           .until(deadline))
            XCTAssertNil(scheduler.fullReplayPause(window(10), recorder: device, history: repeated, now: deadline))
        }
        func note(_ issue: String, sync: UUID? = nil, page: UInt32 = 1, checked: Date? = nil) {
            scheduler.noteOldestPageStop(.init(recorder: device, sync: sync ?? prior.id, page: page,
                                                checked: checked ?? date, reason: issue))
        }
        let conflict = OldestPageIssue.multipleCopies.rawValue
        for reason in [OldestPageIssue.missing.rawValue, OldestPageIssue.laterSession.rawValue,
                       OldestPageIssue.possiblyEncrypted.rawValue, OldestPageIssue.needsDeviceReplay.rawValue, "future-format"] {
            note(reason)
            XCTAssertFalse(deferred(window(9), elapsed: 3601))
        }
        note(conflict, sync: UUID())
        XCTAssertFalse(deferred(window(9), elapsed: 3601))
        note(conflict, page: 2)
        XCTAssertFalse(deferred(window(9), elapsed: 3601))
        note(conflict, checked: date - 1)
        XCTAssertFalse(deferred(window(9), elapsed: 3601))
        note(conflict, checked: date + 7200)
        XCTAssertFalse(deferred(window(9), elapsed: 3601))
        note(conflict)
        XCTAssertTrue(deferred(window(9), elapsed: 86_399))
        XCTAssertFalse(deferred(window(9), elapsed: 86_400))
        XCTAssertTrue(deferred(window(10), elapsed: 3601))
        XCTAssertFalse(deferred(window(10), elapsed: 86_400))
        XCTAssertFalse(deferred(window(8), elapsed: 3601))
        XCTAssertFalse(deferred(window(9, 2, 95_234), elapsed: 3601))
        XCTAssertFalse(deferred(window(9), elapsed: 3601, recorder: UUID()))
        let unknown = message(3, message(10, message(1, Data([0xff]))))
        let raw = scalar(2, 3) + scalar(5, 1) + message(6, scalar(1, 1_796_000_000_000) + unknown)
        prior.oldestPageReport = OldestPageReport(raw)
        let unsupported = OldestPageIssue.unsupportedFormat.rawValue
        func formatCheck(_ build: String) {
            scheduler.noteOldestPageStop(.init(recorder: device, sync: prior.id, page: 1, checked: date,
                                                reason: unsupported, formatBuild: build))
        }
        formatCheck(AutoSyncScheduler.OldestPageStop.currentBuild)
        XCTAssertTrue(deferred(window(1000), elapsed: 4 * 86_400))
        XCTAssertFalse(deferred(window(1000, 2, 95_234), elapsed: 4 * 86_400))
        XCTAssertFalse(deferred(window(1000), elapsed: 4 * 86_400, recorder: UUID()))
        // An old explanation cannot substitute for the matching live format.
        prior.oldestPageReport = OldestPageReport(realPage(1, session: 3))
        XCTAssertFalse(deferred(window(1000), elapsed: 4 * 86_400))
        prior.oldestPageReport = OldestPageReport(raw)
        formatCheck("previous build")
        XCTAssertFalse(deferred(window(1000), elapsed: 4 * 86_400))
        prior.oldestPageReport = nil
        formatCheck(AutoSyncScheduler.OldestPageStop.currentBuild)
        XCTAssertFalse(deferred(window(1000), elapsed: 4 * 86_400))
        scheduler.observeStorage(freePages: 1, totalPages: 95_232, at: date + 10,
                                 autoFreeProgress: .init(recorder: device, sync: prior.id, confirmedAt: date + 10,
                                                         freed: 1, remaining: 95_231))
        XCTAssertNil(scheduler.state.oldestPageStop)
        note(conflict)
        scheduler.downloadCommitted(prior)
        XCTAssertNil(scheduler.state.oldestPageStop)
        scheduler.noteInterruptedMismatch(after: prior.id)
        XCTAssertTrue(deferred(window(200), elapsed: 86_399))
        XCTAssertFalse(deferred(window(200), elapsed: 86_400))
        XCTAssertFalse(deferred(window(9), elapsed: -1))
        XCTAssertFalse(deferred(window(8)))
        XCTAssertFalse(deferred(window(9), recorder: UUID()))
        XCTAssertFalse(deferred(window(9, 2, 95_234)))
        XCTAssertFalse(deferred(window(9, 1, 95_233, total: 95_233)))
        XCTAssertFalse(deferred(window(9, 1, 95_232, free: 1)))
        prior.received -= 1
        XCTAssertFalse(deferred(window(9)))
        prior.received += 1
        prior.unverified = 1
        XCTAssertFalse(deferred(window(9)))
        prior.unverified = 0
        prior.missingRanges = [PageGap(first: 7, last: 9)]
        XCTAssertFalse(deferred(window(9)))
        prior.missingRanges = nil
        XCTAssertFalse(deferred(window(9)))
        prior.missingRanges = []
        prior.needsCoverageReconciliation = true
        XCTAssertFalse(deferred(window(9)))
    }

    #if SWIFT_PACKAGE
    @MainActor
    func testMismatchHoldRequiresACompleteExactWindowAndAStillUnmatchedCopy() async throws {
        let services = AutomationSpy()
        let scheduler = AutoSyncScheduler(services: services)
        let day = Date(timeIntervalSince1970: 1_800_000_000)
        let full = SyncWindow(oldest: 10, newest: 95241, session: 12, freePages: 0, totalPages: 95232)
        var prior = SyncOutcome(id: UUID(), peripheral: device, window: full, started: day - 1800,
                                finished: day, result: .complete, received: 95232)
        var review = InterruptedCopyReview(recorder: device, copies: [.page, .unmatched])
        func deferred(_ elapsed: Double = 3600, window: SyncWindow? = nil) -> Bool {
            scheduler.deferUnchangedReplay(window ?? full, recorder: device, prior: prior,
                                            review: review, now: day + elapsed)
        }
        XCTAssertFalse(deferred())
        scheduler.noteInterruptedMismatch(after: prior.id)
        XCTAssertTrue(deferred())
        XCTAssertFalse(deferred(-1))
        XCTAssertFalse(deferred(86400))
        XCTAssertFalse(deferred(window: SyncWindow(oldest: 10, newest: 95241, session: 12,
                                                    freePages: 1, totalPages: 95232)))
        XCTAssertFalse(deferred(window: SyncWindow(oldest: 10, newest: 95241, session: 13,
                                                    freePages: 0, totalPages: 95232)))
        prior.received -= 1
        XCTAssertFalse(deferred())
        prior.received += 1
        prior.conflicts = 1
        XCTAssertFalse(deferred())
        prior.conflicts = 0
        review = InterruptedCopyReview(recorder: device, copies: [.lookup, .empty])
        XCTAssertTrue(deferred())
        XCTAssertFalse(review.matchesAll)
        XCTAssertEqual(review.matched, 1)
        XCTAssertTrue(review.explanation.contains("no bytes"))
        review = InterruptedCopyReview(recorder: device, copies: [.page, .sizeLimit])
        XCTAssertTrue(review.requiresLocalRepair)
        XCTAssertFalse(review.matchesAll)
        XCTAssertEqual(review.matched, 1)
        XCTAssertTrue(review.explanation.contains("8 MiB"))
        for copies: [Archive.PendingCopy] in [[.sizeLimit], [.page, .sizeLimit], [.sizeLimit, .unmatched], [.empty, .sizeLimit]] {
            review = InterruptedCopyReview(recorder: device, copies: copies)
            XCTAssertTrue(deferred())
            XCTAssertFalse(deferred(86400))
        }
        for copies: [Archive.PendingCopy] in [[.page, .route], [.inaccessible, .unmatched], [.notLocal, .empty],
                                              [.sizeLimit, .inaccessible], [.sizeLimit, .notLocal], []] {
            review = InterruptedCopyReview(recorder: device, copies: copies)
            XCTAssertFalse(deferred())
        }
    }

    @MainActor
    func testAutoFreeStatusWithoutPendingStillRequiresCurrentBatch() async throws {
        try await runAutoFree(.relaunch, interrupted: .statusOnly)
        try await runAutoFree(.manualFree, interrupted: .statusOnly)
        try await runAutoFree(.legacyHint, interrupted: .statusOnly)
    }

    private enum InterruptedCopies { case duplicates, different, oversized, statusOnly }

    private enum AutoFreeCase {
        case optOutDuringDownload, manualFree, legacyHint
        case interruptAfterProbe, resetAfterWrite
        case unlocked, locked, earlyUnlock, relaunch, automatic, disabled, changedRecorder, changedSession,
        writeInterrupted, lockedAgain, changedCapacity
    }

    @MainActor
    private func addEarlierGaps(_ h: Harness, newest: UInt32) throws {
        // A full journal can have many overlapping gaps from earlier sessions.
        // None is evidence for, or a reason to discard, the latest completed sync.
        var saved = try h.store.load()
        var windows: [OutstandingWindow] = []
        for n in 0..<59 {
            let id = UUID()
            let window = SyncWindow(oldest: 1000, newest: newest, session: UInt32(12 + n / 2),
                                    freePages: 0, totalPages: UInt64(newest - 1000))
            let gap = PageGap(first: 1000 + UInt32(n), last: newest - 1)
            windows.append(OutstandingWindow(id: id, peripheral: device, window: window, gaps: [gap]))
            var prior = SyncOutcome(id: id, peripheral: device, window: window, started: .distantPast,
                                    finished: .distantPast, result: .incomplete)
            prior.missingRanges = [gap]
            prior.missing = gap.count
            saved.history.insert(prior, at: 0)
        }
        saved.outstanding = windows
        XCTAssertTrue(saved.hasValidWindows)
        try JSONEncoder.keeper.encode(saved).write(to: h.store.directory.appending(path: "sync-journal.json"))
        h.engine.reloadJournal()
        XCTAssertNil(h.engine.journalProblem)
        XCTAssertEqual(h.engine.outstanding, windows)
    }

    @MainActor
    private func runAutoFree(_ scenario: AutoFreeCase, backgroundAtCommit: Bool? = nil,
                             interrupted: InterruptedCopies? = nil, replayCount: Int = 100,
                             deviceLogs: Bool = false, lockedWakeSession: UInt32? = nil) async throws {
        var h = try Harness()
        let root = h.root
        defer { h.close(); try? FileManager.default.removeItem(at: root) }
        h.engine.setStorageForeground(true)
        try h.store.remember(.init(id: device, name: "Real Pendant"))
        h.engine.reloadJournal()
        h.engine.refreshSummary()

        XCTAssertFalse(h.engine.autoFreeAfterSync)
        XCTAssertTrue(h.engine.canToggleAutoFreeAfterSync)
        h.engine.setAutoFreeAfterSync(true)
        XCTAssertTrue(h.engine.autoFreeAfterSync)

        // Verify persistence across relaunch.
        h.close()
        let automatic = scenario == .automatic || scenario == .optOutDuringDownload
        let services = AutomationSpy()
        let observeProgress = scenario == .interruptAfterProbe || scenario == .resetAfterWrite
        h = try Harness(root: root, services: automatic || backgroundAtCommit != nil || observeProgress ? services : nil)
        h.engine.setStorageForeground(true)
        XCTAssertTrue(h.engine.autoFreeAfterSync)

        func makePage(_ index: UInt32, session: UInt32) -> Data {
            let frame = Data([0xb8]) + Data(repeating: UInt8(index % 200), count: 39)
            let audioChunk = scalar(1, 0) + message(2, message(4, frame) + scalar(11, 1))
            let chunk: Data
            if deviceLogs && (index - 1000).isMultiple(of: 47) {
                // A framed device log, without any audio field, which trips the entropy heuristic.
                chunk = syntheticDeviceLog()
            } else {
                chunk = interrupted != nil && index == 1000 ? message(9, scalar(1, 1)) : audioChunk
            }
            let body = scalar(1, 1_700_000_000_000 + UInt64(index) * 1_000) + message(3, chunk)
            return scalar(2, UInt64(session)) + scalar(4, UInt64(index)) + scalar(5, UInt64(index)) + message(6, body)
        }

        let verifiedReplay = scenario == .automatic && interrupted == .duplicates && replayCount > 100
        let unresolved = interrupted == .different || interrupted == .oversized
        let fullReplay = verifiedReplay || (scenario == .automatic && unresolved)
        let simNewest = UInt32(1000 + replayCount)
        let start = ContinuousClock.now
        var originals: [URL: Data] = [:]
        if let interrupted, interrupted != .statusOnly {
            let pending = h.archiveRoot.appending(path: "recovery/pending")
            try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: true)
            // The interrupted saves matched the phone independently of the oldest-page refusal.
            let pendingRange: ClosedRange<UInt32> = deviceLogs ? 1001...1002 : 1000...1001
            for index in pendingRange {
                let file = pending.appending(path: "\(UUID().uuidString)-.pending-\(UUID().uuidString)")
                var bytes = makePage(index, session: 50)
                // Exercise a fresh replay for both pages, not just a first-time capture.
                _ = try XCTUnwrap(h.engine.library).ingest(bytes, device: device)
                if index == 1001 && verifiedReplay {
                    // One interrupted page and one interrupted lookup, exactly as on the Saved copies screen.
                    let indexRoot = h.archiveRoot.appending(path: "ledger/index")
                    let folders = try FileManager.default.contentsOfDirectory(at: indexRoot, includingPropertiesForKeys: nil)
                    let lookup = try XCTUnwrap(folders.map { $0.appending(path: "1001.json") }
                        .first { FileManager.default.fileExists(atPath: $0.path) })
                    bytes = try Data(contentsOf: lookup)
                }
                if index == 1001 && interrupted == .different { bytes.removeLast() }
                if index == 1001 && interrupted == .oversized { bytes = Data(repeating: 0x7b, count: 4_194_305) }
                try bytes.write(to: file)
                originals[file] = bytes
            }
            if fullReplay {
                let library = try XCTUnwrap(h.engine.library)
                for i in UInt32(1000)..<simNewest where !pendingRange.contains(i) {
                    _ = try library.ingest(makePage(i, session: i < 1050 ? 50 : 51), device: device)
                }
                if replayCount > 100 {
                    print("Synthetic full window seeded \(replayCount) pages in \(start.duration(to: .now))")
                }
            }
            h.engine.refreshSummary()
            XCTAssertEqual(h.engine.summary.recoveredPendingFiles, 2)
        }
        defer {
            for (url, bytes) in originals { XCTAssertEqual(try? Data(contentsOf: url), bytes) }
        }

        // Real Pendant open-newest window: 1000...1099 stored, 1100 open, status session=52,
        // pages come from older sessions 50 and 51, plus 1 newly recorded page 1100 during sync.
        var simOldest: UInt32 = 1000
        let simTotal: UInt64 = fullReplay ? UInt64(replayCount) : 1000
        var acks: [UInt32] = []
        let writer: (AckBoundary.Token) throws -> Void = { token in
            try CommandPolicy.ack(token, scope: token.scope, connection: try XCTUnwrap(h.radio.generation), index: UInt32(acks.count + 1)) { _ in
                acks.append(token.upTo)
                simOldest = token.upTo + 1
            }
        }
        h.radio.storageWriter = writer
        func openNewestStatus(requestID: UInt32, newest: UInt32 = simNewest) -> Data {
            let free = simTotal - UInt64(newest - simOldest)
            return status(oldest: simOldest, newest: newest, request: requestID, free: free, total: simTotal, session: 52)
        }

        if automatic {
            h.engine.launch()
            startSync(h, oldest: 1, newest: 1)
            deliver(h, [1])
            confirmStop(h)
            if lockedWakeSession != nil { try addEarlierGaps(h, newest: simNewest) }
            h.clock.date += 1200
            h.engine.wakeAutomatic(.foreground)
        } else {
            h.engine.syncNow()
        }
        let priorClockWrites = h.radio.clocks.count
        if verifiedReplay { h.radio.replyToClock = false }
        h.radio.send(.found(device, "Real Pendant"))
        h.radio.ready()
        h.radio.send(.payload(openNewestStatus(requestID: h.radio.lastRequest)))
        if verifiedReplay {
            XCTAssertEqual(h.engine.interruptedCopies?.matched, 2)
            XCTAssertTrue(h.engine.interruptedCopies?.copies.contains(.lookup) == true)
            // Reproduce the old failure if a clock write is made. This unrelated
            // synthetic status is not a clock response and must never be accepted as one.
            if h.radio.clocks.count != priorClockWrites {
                h.radio.send(.payload(status(oldest: simOldest, newest: simNewest, request: nil,
                                             free: 0, total: simTotal, session: 52)))
                h.scheduler.fire()
            }
            XCTAssertEqual(h.radio.clocks.count, priorClockWrites)
        }
        XCTAssertEqual(h.engine.phase, .receiving)
        h.radio.send(.wrote(.startBatch))
        if observeProgress { XCTAssertEqual(h.engine.spaceStep, .downloading) }
        if verifiedReplay { XCTAssertEqual(h.engine.journal.active?.held, false) }

        for i in UInt32(1000)..<simNewest {
            if i == 1050 && scenario == .optOutDuringDownload {
                XCTAssertTrue(h.engine.canToggleAutoFreeAfterSync)
                h.engine.setAutoFreeAfterSync(false)
                XCTAssertFalse(h.engine.autoFreeAfterSync)
                XCTAssertFalse(h.engine.canToggleAutoFreeAfterSync)
                h.engine.setAutoFreeAfterSync(true)
                XCTAssertFalse(h.engine.autoFreeAfterSync)
                XCTAssertEqual(h.engine.phase, .receiving)
            } else if i == 1050 && scenario != .unlocked && scenario != .changedCapacity {
                h.engine.setStorageForeground(false)
                h.engine.setProtectedDataAvailable(false)
                XCTAssertEqual(h.engine.phase, .receiving)
                XCTAssertFalse(h.engine.canToggleAutoFreeAfterSync)
            }
            if i == 1080 && scenario == .earlyUnlock {
                h.engine.setStorageForeground(true)
                h.engine.setProtectedDataAvailable(true)
                XCTAssertEqual(h.engine.phase, .receiving)
            }
            let s: UInt32 = i < 1050 ? 50 : 51
            h.radio.send(.payload(notification([makePage(i, session: s)])))
            if verifiedReplay && i == 1049 {
                XCTAssertEqual(RecentSpeechObserver.access(engine: h.engine, available: true), .ready)
                XCTAssertFalse(h.engine.linkReadsAllowed)
            }
        }
        // Sync finishes the required range and requests STOP.
        if fullReplay {
            XCTAssertEqual(h.engine.progress?.received, replayCount)
            XCTAssertEqual(h.engine.progress?.replayed, replayCount)
            XCTAssertEqual(h.engine.progress?.newPages, 0)
            if replayCount > 100 {
                print("Synthetic full window replayed \(replayCount) saved pages, 0 new, at \(start.duration(to: .now))")
            }
        }
        XCTAssertEqual(h.engine.phase, .stopping)
        XCTAssertFalse(h.engine.canToggleAutoFreeAfterSync)
        if scenario == .unlocked {
            h.engine.setAutoFreeAfterSync(false)
            XCTAssertTrue(h.engine.autoFreeAfterSync)
        }
        h.radio.send(.wrote(.stopBatch))
        let stopReq = h.radio.lastRequest
        var commandsBeforeAutoFree = h.radio.commands.count
        // Hardware sends a response for STOP before the full status for the next request.
        h.radio.send(.payload(message(6, scalar(1, UInt64(stopReq - 1)))))
        XCTAssertTrue(h.engine.recoveryNeeded)
        XCTAssertTrue(acks.isEmpty)
        if scenario == .changedCapacity {
            h.radio.send(.payload(status(oldest: simOldest, newest: simNewest, request: stopReq,
                                         free: 901, total: 1001, session: 52)))
            for _ in 0..<200 where h.engine.phase != .idle { await Task.yield() }
            XCTAssertEqual(h.engine.phase, .idle)
            XCTAssertTrue(acks.isEmpty)
            XCTAssertFalse(h.engine.autoFreeWaitingForUnlock)
            return
        }
        let finished = h.clock.date
        services.isInBackground = backgroundAtCommit ?? false
        let grew = interrupted == .duplicates && scenario == .automatic && !verifiedReplay
        if grew {
            h.radio.send(.payload(notification([makePage(1100, session: 52), makePage(1101, session: 52)])))
        }
        h.radio.send(.payload(openNewestStatus(requestID: stopReq, newest: grew ? simNewest + 2 : simNewest)))
        if grew { XCTAssertEqual(h.engine.lastOutcome?.confirmedRecordingGrowth, true) }
        if let backgroundAtCommit {
            XCTAssertEqual(h.engine.phase, .freeing)
            XCTAssertEqual(h.engine.automation?.lastBackgroundSync(for: device), backgroundAtCommit ? finished : nil)
            services.isInBackground = !backgroundAtCommit
            h.clock.date += 1
        }

        if scenario == .optOutDuringDownload {
            XCTAssertEqual(h.engine.phase, .idle)
            XCTAssertEqual(h.engine.lastOutcome?.origin, .automatic)
            XCTAssertEqual(h.engine.lastOutcome?.result, .complete)
            XCTAssertEqual(h.engine.lastOutcome?.received, 100)
            XCTAssertTrue(acks.isEmpty)
            XCTAssertFalse(h.engine.autoFreeWaitingForUnlock)
            h.close()
            h = try Harness(root: root)
            XCTAssertFalse(h.engine.autoFreeAfterSync)
            XCTAssertFalse(h.engine.autoFreeWaitingForUnlock)
            return
        }
        let unchanged = scenario == .unlocked || fullReplay
        let freshNewest = grew ? simNewest + 2 : (unchanged ? simNewest : simNewest + 1)
        if scenario != .unlocked {
            XCTAssertTrue(acks.isEmpty)
            XCTAssertEqual(h.engine.lastOutcome?.result, .complete)
            if scenario == .automatic { XCTAssertEqual(h.engine.lastOutcome?.origin, .automatic) }
            if scenario != .earlyUnlock {
                XCTAssertEqual(h.engine.phase, .idle)
                XCTAssertTrue(h.engine.autoFreeWaitingForUnlock)
                if verifiedReplay && !h.engine.autoFreeWaitingForUnlock { return }
                if let session = lockedWakeSession {
                    let completed = try XCTUnwrap(h.engine.lastOutcome)
                    let gaps = h.engine.outstanding
                    XCTAssertEqual(gaps.count, 59)
                    for elapsed in [1200, 8 * 3600, 26 * 3600] {
                        h.clock.date += TimeInterval(elapsed)
                        let before = h.radio.commands.count
                        h.engine.wakeAutomatic(.interval)
                        h.radio.send(.found(device, "Synthetic"))
                        h.radio.ready()
                        h.radio.send(.payload(status(oldest: simOldest, newest: simNewest,
                            request: h.radio.lastRequest, free: 0, total: simTotal, session: session)))
                        XCTAssertEqual(Array(h.radio.commands.dropFirst(before)), [.status])
                        XCTAssertEqual(h.engine.phase, .idle)
                        XCTAssertTrue(h.engine.autoFreeWaitingForUnlock)
                        XCTAssertEqual(h.engine.lastOutcome?.id, completed.id)
                        XCTAssertEqual(h.engine.outstanding, gaps)
                        XCTAssertTrue(acks.isEmpty)
                        guard h.engine.phase == .idle else { return }
                    }
                    commandsBeforeAutoFree = h.radio.commands.count
                }
                if scenario == .disabled || scenario == .manualFree { h.engine.setAutoFreeAfterSync(false) }
                if scenario == .changedRecorder {
                    try h.store.remember(.init(id: UUID(), name: "Other"))
                    h.engine.reloadJournal()
                }
                if scenario == .relaunch || scenario == .legacyHint {
                    if scenario == .legacyHint {
                        // Reload just the engine with a legacy retry. Leave the matching in-memory
                        // bytes in the open archive to isolate the completedBatch check.
                        let library = try XCTUnwrap(h.engine.library)
                        try library.setProtectedDataAvailable(true)
                        let sync = try XCTUnwrap(h.engine.lastOutcome?.id)
                        XCTAssertEqual(library.statusCopies(for: sync)?[1000], makePage(1000, session: 50))
                        let file = h.store.directory.appending(path: "auto-free-setting.json")
                        var setting = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
                        var hint = try XCTUnwrap(setting["retry"] as? [String: Any])
                        XCTAssertEqual(hint.removeValue(forKey: "completedBatch") as? Bool, true)
                        setting["retry"] = hint
                        try JSONSerialization.data(withJSONObject: setting).write(to: file)
                        h = try Harness(root: root, reusing: library)
                    } else {
                        h.close()
                        h = try Harness(root: root)
                    }
                    h.radio.storageWriter = writer
                    XCTAssertTrue(h.engine.autoFreeWaitingForUnlock)
                    commandsBeforeAutoFree = 0
                    h.engine.launch()
                } else {
                    h.engine.setStorageForeground(true)
                    h.engine.setProtectedDataAvailable(true)
                }
                XCTAssertFalse(h.engine.autoFreeWaitingForUnlock)
                if scenario == .manualFree {
                    XCTAssertTrue(h.engine.canFreeArchivedBacklog)
                    h.engine.freeArchivedPendantStorage()
                }
                if scenario == .disabled || scenario == .changedRecorder {
                    XCTAssertEqual(h.engine.phase, .idle)
                    XCTAssertTrue(acks.isEmpty)
                    return
                }
            }
            XCTAssertEqual(h.engine.phase, .finding, h.engine.message)
            if scenario == .lockedAgain {
                h.engine.setProtectedDataAvailable(false)
                XCTAssertTrue(h.engine.autoFreeWaitingForUnlock)
                XCTAssertTrue(acks.isEmpty)
                h.engine.setProtectedDataAvailable(true)
                XCTAssertEqual(h.engine.phase, .finding)
                XCTAssertFalse(h.engine.autoFreeWaitingForUnlock)
            }
            h.radio.send(.found(device, "Synthetic Pendant"))
            h.radio.ready()
        } else {
            XCTAssertEqual(h.engine.phase, .freeing)
        }
        func waitGET(after priorCount: Int) async throws -> UInt32 {
            for _ in 0..<200 {
                if h.radio.commands.count > priorCount && h.radio.commands.last == .status { return h.radio.lastRequest }
                await Task.yield()
            }
            XCTFail("Expected GET status during post-sync auto-free")
            return 0
        }
        let get1 = try await waitGET(after: commandsBeforeAutoFree)
        h.radio.send(.statusWritten(get1))
        XCTAssertTrue(acks.isEmpty)
        if scenario == .changedSession || lockedWakeSession == 53 {
            h.radio.send(.payload(status(oldest: simOldest, newest: simNewest, request: get1,
                                         free: simTotal - UInt64(replayCount), total: simTotal, session: 53)))
            for _ in 0..<200 where h.engine.phase != .idle { await Task.yield() }
            XCTAssertEqual(h.engine.phase, .idle)
            XCTAssertTrue(acks.isEmpty)
            XCTAssertNil(h.engine.lastConfirmedAutoFree)
            XCTAssertTrue(h.engine.storageNoticeForDisplay?.contains("didn’t match") == true, h.engine.message)
            return
        }
        h.radio.send(.payload(openNewestStatus(requestID: get1, newest: freshNewest)))

        if interrupted == .statusOnly {
            XCTAssertEqual(h.engine.summary.recoveredPendingFiles, 0)
            for _ in 0..<200 where h.engine.phase != .idle { await Task.yield() }
            XCTAssertEqual(h.engine.phase, .idle)
            XCTAssertTrue(acks.isEmpty)
            XCTAssertNotNil(h.engine.storageFreeingNotice)
            return
        }
        if unresolved || (interrupted != nil && scenario == .relaunch) {
            for _ in 0..<200 where h.engine.phase != .idle { await Task.yield() }
            XCTAssertEqual(h.engine.phase, .idle)
            XCTAssertTrue(acks.isEmpty, "Unmatched bytes or a stale retry alone must never authorize a write")
            XCTAssertNil(h.engine.lastConfirmedAutoFree)
            XCTAssertFalse(h.engine.lastAutoFreeKeptTail)
            XCTAssertTrue(h.engine.storageFreeingNotice?.contains("Auto-free paused") == true)
            if scenario == .automatic, unresolved {
                let outcome = try XCTUnwrap(h.engine.lastOutcome)
                XCTAssertEqual(services.state.interruptedMismatch, outcome.id)
                // The ordinary recent-sync shortcut expires after ten minutes.
                // An unresolved check must still avoid repeating this exact range.
                let previousCommands = h.radio.commands.count
                h.clock.date = finished + 1200
                h.engine.wakeAutomatic(.foreground)
                h.radio.send(.found(device, "Synthetic"))
                h.radio.ready()
                h.radio.send(.payload(openNewestStatus(requestID: h.radio.lastRequest)))
                XCTAssertEqual(Array(h.radio.commands.dropFirst(previousCommands)), [.status])
                XCTAssertEqual(h.engine.phase, .idle)
                XCTAssertEqual(h.engine.journal.history.last?.id, outcome.id)
                XCTAssertTrue(acks.isEmpty)
                if replayCount > 100 {
                    print("Synthetic 20-minute wake, status only, no writes, at \(start.duration(to: .now))")
                }
                h.close()
                services.state = try JSONDecoder().decode(AutoSyncScheduler.State.self,
                    from: JSONEncoder().encode(services.state))
                h = try Harness(root: root, services: services)
                h.clock.date = finished + 8 * 3600
                h.engine.launch()
                if h.engine.phase == .idle { h.engine.wakeAutomatic(.foreground) }
                h.radio.send(.found(device, "Synthetic"))
                h.radio.ready()
                h.radio.send(.payload(openNewestStatus(requestID: h.radio.lastRequest)))
                XCTAssertEqual(h.radio.commands, [.status])
                XCTAssertEqual(h.engine.phase, .idle)
                XCTAssertEqual(h.engine.journal.history.last?.id, outcome.id)
                XCTAssertEqual(h.engine.interruptedCopies?.matched, 1)
                if interrupted == .oversized {
                    XCTAssertTrue(h.engine.interruptedCopies?.copies.contains(.sizeLimit) == true)
                    XCTAssertTrue(h.engine.interruptedCopies?.requiresLocalRepair == true)
                }
                XCTAssertEqual(h.engine.lastUnresolvedCopyCheck, outcome.finished)
                XCTAssertFalse(h.engine.offerVerificationSync)
                XCTAssertTrue(acks.isEmpty)
                if replayCount > 100 {
                    print("Synthetic 8-hour relaunch, status only, no writes, at \(start.duration(to: .now))")
                }
                // A manual repair remains available without changing the switch.
                h.engine.syncNow()
                h.radio.send(.found(device, "Synthetic"))
                h.radio.ready()
                h.radio.send(.payload(openNewestStatus(requestID: h.radio.lastRequest)))
                XCTAssertEqual(h.engine.phase, .receiving)
            }
            return
        }

        if verifiedReplay {
            // An expensive plan can require an extra live read before the first
            // write. Only reply to actual requests and require confirmation
            // after every simulated write. No physical transport is present.
            var lastAnswered = get1
            var acknowledged = 0
            var confirmed = 0
            var reads = 0
            // Counting Task.yield() calls can starve the archive queue under
            // load. Bound real time without progress and the total replies.
            var deadline = ContinuousClock.now.advanced(by: .seconds(60))
            while h.engine.phase != .idle && reads < replayCount {
                if acks.count > acknowledged {
                    XCTAssertEqual(acks.count, acknowledged + 1)
                    let next = acks[acknowledged] + 1
                    let previous = acknowledged == 0 ? 1000 : acks[acknowledged - 1] + 1
                    XCTAssertGreaterThan(next, previous)
                    XCTAssertLessThanOrEqual(next, min(previous + 256, simNewest - 64))
                    XCTAssertEqual(confirmed, acknowledged)
                    acknowledged += 1
                    h.radio.send(.storageFreeWritten)
                } else if h.radio.lastRequest != lastAnswered, h.radio.commands.last == .status {
                    reads += 1
                    lastAnswered = h.radio.lastRequest
                    h.radio.send(.statusWritten(lastAnswered))
                    h.radio.send(.payload(openNewestStatus(requestID: lastAnswered)))
                    confirmed = acknowledged
                } else {
                    guard ContinuousClock.now < deadline else {
                        XCTFail("No request after \(confirmed) confirmed writes and \(reads) reads: \(h.engine.message)")
                        return
                    }
                    try await Task.sleep(for: .milliseconds(1))
                    continue
                }
                deadline = ContinuousClock.now.advanced(by: .seconds(10))
            }
            XCTAssertEqual(h.engine.phase, .idle, h.engine.message)
            XCTAssertEqual(acks.first, 1031)
            XCTAssertEqual(acks.last, simNewest - 65)
            XCTAssertEqual(confirmed, acks.count)
            XCTAssertEqual(simOldest, simNewest - 64)
            XCTAssertTrue(h.engine.lastAutoFreeKeptTail)
            XCTAssertFalse(h.engine.offerVerificationSync)
            XCTAssertEqual(h.engine.interruptedCopies?.matched, 2)
            XCTAssertNil(h.engine.lastUnresolvedCopyCheck)
            XCTAssertTrue(h.engine.storageFreeingNotice?.contains("64 pages remain") == true,
                          h.engine.storageFreeingNotice ?? h.engine.message)
            XCTAssertFalse(h.radio.commands.dropFirst(commandsBeforeAutoFree).contains(.startBatch))
            if replayCount > 385 {
                print("Synthetic matched replay confirmed \(confirmed) steps, \(simOldest - 1000) freed, \(simNewest - simOldest) retained, at \(start.duration(to: .now))")
            }
            // A confirmed release must remain visible across a relaunch without
            // becoming permission to clear, change or re-use any file.
            h.close()
            services.state = try JSONDecoder().decode(AutoSyncScheduler.State.self,
                from: JSONEncoder().encode(services.state))
            h = try Harness(root: root, services: services)
            h.engine.refreshSummary()
            XCTAssertTrue(h.engine.syncToVerifyCopies)
            XCTAssertTrue(h.engine.lastAutoFreeKeptTail)
            XCTAssertFalse(h.engine.offerVerificationSync)
            XCTAssertEqual(h.engine.lastConfirmedAutoFree?.freed, replayCount - 64)
            XCTAssertEqual(h.engine.lastConfirmedAutoFree?.remaining, 64)
            XCTAssertEqual(h.engine.lastConfirmedAutoFree?.verifiedFiles, 2)
            XCTAssertTrue(h.engine.manualFreeBlock?.contains("left the newest 64") == true)
            let report = KeeperDiagnosticReport.build(engine: h.engine)
            XCTAssertTrue(report.contains("freed=\(replayCount - 64) remaining=64 interruptedVerified=2"))
            XCTAssertFalse(h.engine.canFreeArchivedBacklog)
            XCTAssertFalse(h.engine.canClearReviewEvidence)
            XCTAssertEqual(h.engine.interruptedCopies?.matched, 2)
            XCTAssertTrue(h.radio.commands.isEmpty)
            for (file, original) in originals { XCTAssertEqual(try Data(contentsOf: file), original) }
            h.engine.setProtectedDataAvailable(false)
            XCTAssertNil(h.engine.lastConfirmedAutoFree)
            XCTAssertFalse(KeeperDiagnosticReport.build(engine: h.engine).contains("Last confirmed Auto-free:"))
            h.engine.setProtectedDataAvailable(true)
            try h.store.remember(.init(id: UUID(), name: "Other recorder"))
            h.engine.reloadJournal()
            XCTAssertNil(h.engine.lastConfirmedAutoFree)
            XCTAssertFalse(h.engine.lastAutoFreeKeptTail)
            return
        }

        // 100 pages stored (1000...1099) keeping 64 -> frees 36 pages (1000...1035): 32 probe + 4 remainder.
        for _ in 0..<200 where acks.count < 1 { await Task.yield() }
        XCTAssertEqual(acks, [1031])
        XCTAssertNil(h.engine.lastAutoFreeProgress)
        XCTAssertNil(h.engine.lastConfirmedAutoFree)
        if observeProgress { XCTAssertEqual(h.engine.spaceStep, .confirming) }
        if scenario == .writeInterrupted {
            h.engine.setProtectedDataAvailable(false)
            for _ in 0..<200 where h.engine.phase != .idle { await Task.yield() }
            XCTAssertFalse(h.engine.autoFreeWaitingForUnlock)
            h.engine.setProtectedDataAvailable(true)
            XCTAssertEqual(h.engine.phase, .idle)
            XCTAssertEqual(acks, [1031])
            h.close()
            h = try Harness(root: root)
            h.engine.launch()
            XCTAssertFalse(h.engine.autoFreeWaitingForUnlock)
            XCTAssertEqual(h.engine.phase, .idle)
            XCTAssertTrue(h.radio.commands.isEmpty)
            return
        }
        let commandsBeforeGet2 = h.radio.commands.count
        h.radio.send(.storageFreeWritten)
        let get2 = try await waitGET(after: commandsBeforeGet2)
        h.radio.send(.statusWritten(get2))
        if scenario == .resetAfterWrite {
            h.radio.send(.payload(status(oldest: simOldest, newest: freshNewest, request: get2,
                                         free: simTotal - UInt64(freshNewest - simOldest), total: simTotal, session: 53)))
            for _ in 0..<500 where h.engine.phase != .idle { await Task.yield() }
            XCTAssertEqual(h.engine.phase, .idle)
            XCTAssertEqual(acks, [1031])
            XCTAssertNil(h.engine.lastAutoFreeProgress)
            XCTAssertNil(h.engine.lastConfirmedAutoFree)
            XCTAssertTrue(h.engine.storageFreeingNotice?.contains("couldn’t confirm the last request") == true)
            XCTAssertFalse(h.engine.autoFreeWaitingForUnlock)
            return
        }
        h.radio.send(.payload(openNewestStatus(requestID: get2, newest: freshNewest)))

        for _ in 0..<200 where acks.count < 2 { await Task.yield() }
        XCTAssertEqual(acks, [1031, 1035])
        if scenario == .interruptAfterProbe {
            let progress = try XCTUnwrap(h.engine.lastAutoFreeProgress)
            XCTAssertFalse(h.engine.isEarlierSync(progress.sync))
            XCTAssertEqual(progress.freed, 32)
            XCTAssertEqual(progress.remaining, Int(freshNewest) - 1032)
            XCTAssertNil(h.engine.lastConfirmedAutoFree)
            XCTAssertEqual(h.engine.spaceStep, .confirming)
            XCTAssertTrue(KeeperDiagnosticReport.build(engine: h.engine).contains("progress: "))
            h.engine.setProtectedDataAvailable(false)
            for _ in 0..<500 where h.engine.phase != .idle { await Task.yield() }
            XCTAssertNil(h.engine.lastAutoFreeProgress)
            XCTAssertFalse(h.engine.autoFreeWaitingForUnlock)
            h.close()
            services.state = try JSONDecoder().decode(AutoSyncScheduler.State.self,
                from: JSONEncoder().encode(services.state))
            h = try Harness(root: root, services: services)
            XCTAssertEqual(h.engine.lastAutoFreeProgress, progress)
            XCTAssertNil(h.engine.lastConfirmedAutoFree)
            XCTAssertFalse(h.engine.lastAutoFreeKeptTail)
            XCTAssertTrue(h.radio.commands.isEmpty)
            try h.store.remember(.init(id: UUID(), name: "Other recorder"))
            h.engine.reloadJournal()
            XCTAssertNil(h.engine.lastAutoFreeProgress)
            return
        }
        let commandsBeforeGet3 = h.radio.commands.count
        h.radio.send(.storageFreeWritten)
        let get3 = try await waitGET(after: commandsBeforeGet3)
        h.radio.send(.statusWritten(get3))
        h.radio.send(.payload(openNewestStatus(requestID: get3, newest: freshNewest)))

        for _ in 0..<200 where h.engine.phase != .idle { await Task.yield() }
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(simOldest, 1036)
        XCTAssertNil(h.engine.lastAutoFreeProgress, "The final confirmation supersedes the per-chunk count")
        if interrupted == .duplicates {
            XCTAssertEqual(h.engine.summary.recoveredPendingFiles, 2)
            XCTAssertEqual(h.engine.interruptedCopies?.matched, 2)
            XCTAssertNil(h.engine.lastUnresolvedCopyCheck)
            XCTAssertNil(h.engine.autoFreeEvidenceNotice)
        }
        if let backgroundAtCommit {
            XCTAssertEqual(h.engine.automation?.lastBackgroundSync(for: device), backgroundAtCommit ? finished : nil)
        }
        XCTAssertTrue(h.engine.storageFreeingNotice?.contains("Auto-freed 36 archived pages") == true,
                      h.engine.storageFreeingNotice ?? "")
        XCTAssertTrue(h.engine.storageFreeingNotice?.contains("\(freshNewest - 1036) pages remain") == true,
                      h.engine.storageFreeingNotice ?? "")
        XCTAssertFalse(h.radio.commands.dropFirst(commandsBeforeAutoFree).contains(.startBatch))
        h.engine.setProtectedDataAvailable(true)
        await Task.yield()
        XCTAssertEqual(h.engine.phase, .idle, "repeated unlock must not reconnect")
        // Ensure no legacy single-session lock noise was created.
        XCTAssertFalse(h.engine.storageFreeingNotice?.contains("Run the first storage-free trial again") == true)
    }
    #endif

    @MainActor
    func testAutoFreeAfterSyncSkipsFreeingWhenSyncHasConflict() async throws {
        try await runConflict(.audio)
    }

    @MainActor
    func testAutoFreeRejectsChangedOrAmbiguousStatusInWindow() async throws {
        for conflict in [StatusConflict.preexisting, .changed, .reversed, .otherSession] {
            try await runConflict(conflict)
        }
    }

    private enum StatusConflict { case audio, preexisting, changed, reversed, otherSession }

    @MainActor
    private func runConflict(_ conflict: StatusConflict) async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.setStorageForeground(true)
        try h.store.remember(.init(id: device, name: "Real Pendant"))
        h.engine.reloadJournal()
        h.engine.refreshSummary()
        h.engine.setAutoFreeAfterSync(true)

        func makePage(_ index: UInt32, stamp: UInt64 = 1_700_000_000_000, session: UInt64 = 50) -> Data {
            let frame = Data([0xb8]) + Data(repeating: UInt8(index % 200), count: 39)
            let audioChunk = scalar(1, 0) + message(2, message(4, frame) + scalar(11, 1))
            let chunk = index == 1000 && conflict != .audio ? message(9, scalar(1, 1)) : audioChunk
            let body = scalar(1, stamp + UInt64(index) * 1_000) + message(3, chunk)
            return scalar(2, session) + scalar(4, UInt64(index)) + scalar(5, UInt64(index)) + message(6, body)
        }
        if conflict == .audio || conflict == .preexisting {
            _ = try XCTUnwrap(h.engine.library).ingest(makePage(1000), device: device)
        }

        var acks: [UInt32] = []
        h.radio.storageWriter = { token in
            acks.append(token.upTo)
        }
        func openNewestStatus(requestID: UInt32) -> Data {
            status(oldest: 1000, newest: 1080, request: requestID, free: 920, total: 1000, session: 52)
        }

        h.engine.syncNow()
        h.radio.send(.found(device, "Real Pendant"))
        h.radio.ready()
        h.radio.send(.payload(openNewestStatus(requestID: h.radio.lastRequest)))
        h.radio.send(.wrote(.startBatch))
        let original = makePage(1000)
        let changed = makePage(1000, stamp: 1_700_000_999_000)
        switch conflict {
        case .audio, .preexisting: h.radio.send(.payload(notification([changed])))
        case .changed: h.radio.send(.payload(notification([original, changed])))
        case .reversed: h.radio.send(.payload(notification([changed, original])))
        case .otherSession: h.radio.send(.payload(notification([original, makePage(1000, session: 51)])))
        }
        for i in UInt32(1001)...1079 {
            h.radio.send(.payload(notification([makePage(i)])))
        }
        XCTAssertEqual(h.engine.phase, .stopping)
        h.radio.send(.wrote(.stopBatch))
        let stop = h.radio.lastRequest
        h.radio.send(.payload(openNewestStatus(requestID: stop)))
        for _ in 0..<200 where h.engine.phase != .idle {
            if h.radio.commands.last == .status, h.radio.lastRequest != stop {
                let request = h.radio.lastRequest
                h.radio.send(.statusWritten(request))
                h.radio.send(.payload(openNewestStatus(requestID: request)))
                break
            }
            await Task.yield()
        }
        for _ in 0..<200 where h.engine.phase != .idle { await Task.yield() }
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertTrue(acks.isEmpty, "auto-free must never ACK pages when a conflict occurred")
    }

    @MainActor
    func testFastParallelExportReportsProgressVerifiesHashesAndSupportsCancellation() async throws {
        let work = BufferedWork()
        let h = try Harness(work: work)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let library = try XCTUnwrap(h.engine.library)

        // Ingest 300 pages to exercise the >= 256 multi-threaded export wave.
        for i in UInt32(0)..<300 {
            let frame = Data([0xb8]) + Data(repeating: UInt8(i % 251), count: 39)
            let audioChunk = scalar(1, 0) + message(2, message(4, frame) + scalar(11, 1))
            let body = scalar(1, 1_700_000_000_000 + UInt64(i) * 1_000) + message(3, audioChunk)
            let buf = scalar(2, UInt64(i / 50 + 1)) + scalar(4, UInt64(i)) + scalar(5, UInt64(i)) + message(6, body)
            _ = try library.ingest(buf, device: device)
        }
        h.engine.refreshSummary()
        work.drain()
        XCTAssertEqual(h.engine.summary.pages, 300)

        final class ProgressBox: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [(Int, Int, String)] = []
            func append(_ item: (Int, Int, String)) { lock.withLock { items.append(item) } }
            func snapshot() -> [(Int, Int, String)] { lock.withLock { items } }
        }
        let staging = h.root.appending(path: "ExportStaging")
        let progressBox = ProgressBox()
        let folder = try library.export(
            documents: h.documents,
            staging: staging,
            onProgress: { completed, total, stage in
                progressBox.append((completed, total, stage))
            }
        )
        let progressEvents = progressBox.snapshot()
        XCTAssertTrue(progressEvents.contains { $0.0 == 300 && $0.1 == 300 }, "progress must reach 300/300")
        let manifest = try JSONDecoder().decode(KeeperArchive.Manifest.self,
                                                from: Data(contentsOf: folder.appending(path: "export-manifest.json")))
        XCTAssertEqual(manifest.files.filter { $0.path.hasPrefix("raw/") }.count, 300)
        for file in manifest.files.prefix(20) {
            XCTAssertEqual(KeeperArchive.hash(try Data(contentsOf: folder.appending(path: file.path))), file.sha256)
        }

        // Cancellation leaves no export folder or leftover staging directory.
        let beforeExports = try FileManager.default.contentsOfDirectory(atPath: h.documents.appending(path: "Exports").path).count
        XCTAssertThrowsError(try library.export(documents: h.documents, staging: staging, isCancelled: { true })) { error in
            XCTAssertEqual(error as? KeeperArchiveError, .exportCancelled)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: h.documents.appending(path: "Exports").path).count, beforeExports)
        XCTAssertTrue(((try? FileManager.default.contentsOfDirectory(atPath: staging.path)) ?? []).isEmpty)

        // Engine cancelExport() while export is queued cancels cleanly with expected message.
        work.hold = true
        h.engine.exportArchive(documents: h.documents)
        XCTAssertTrue(h.engine.exporting)
        XCTAssertNotNil(h.engine.exportProgress)
        h.engine.cancelExport()
        work.drain()
        XCTAssertFalse(h.engine.exporting)
        XCTAssertNil(h.engine.exportProgress)
        XCTAssertEqual(h.engine.exportMessage, "Export cancelled.")

        // Corrupting a local raw page fails export with .damagedPage and writes no partial export.
        let firstRaw = try XCTUnwrap(manifest.files.first { $0.path.hasPrefix("raw/") }).path
        let rawOnDisk = h.archiveRoot.appending(path: firstRaw)
        try Data("corrupted-bytes".utf8).write(to: rawOnDisk)
        XCTAssertThrowsError(try library.export(documents: h.documents, staging: staging)) { error in
            if case .damagedPage(let path) = error as? KeeperArchiveError {
                XCTAssertEqual(path, firstRaw)
            } else {
                XCTFail("Expected damagedPage(\(firstRaw)), got \(error)")
            }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: h.documents.appending(path: "Exports").path).count, beforeExports)
    }

    @MainActor
    func testReviewEvidenceInspectionDiagnosticBreakdownAndClearing() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let library = try XCTUnwrap(h.engine.library)

        // Deliver 1 valid page + 2 unverified pages (missing field 6 flash page bytes).
        startSync(h, oldest: 10, newest: 12)
        h.radio.send(.payload(notification([page(10)])))
        let bad1 = scalar(2, 1) + scalar(5, 11)
        let bad2 = scalar(2, 1) + scalar(5, 12)
        h.radio.send(.payload(notification([bad1, bad2])))
        confirmStop(h)

        XCTAssertEqual(h.engine.summary.pages, 1)
        XCTAssertEqual(h.engine.summary.unverifiedFiles, 2)
        XCTAssertTrue(h.engine.canClearReviewEvidence)

        let review = await h.engine.inspectReviewEvidence()
        XCTAssertEqual(review.unverifiedCount, 2)
        XCTAssertEqual(review.sampledUnverified, 2)
        XCTAssertEqual(review.groups.count, 1)
        XCTAssertTrue(review.groups[0].reason.hasPrefix("missingFlashPageField"), review.groups[0].reason)
        XCTAssertEqual(Set(review.groups[0].sampleIndices), [11, 12])

        let report = KeeperDiagnosticReport.build(engine: h.engine)
        XCTAssertTrue(report.contains("--- Unverified Page Breakdown"), report)
        XCTAssertTrue(report.contains("2x missingFlashPageField"), report)

        // Clearing review files removes unverified/ evidence while preserving archived page 10.
        h.engine.clearReviewEvidence()
        XCTAssertEqual(h.engine.summary.unverifiedFiles, 0)
        XCTAssertEqual(h.engine.summary.pages, 1)
        XCTAssertFalse(h.engine.canClearReviewEvidence)
        XCTAssertTrue(h.engine.reviewEvidenceMessage?.contains("Cleared 2 review file(s)") == true,
                      h.engine.reviewEvidenceMessage ?? "")
        let afterReview = await h.engine.inspectReviewEvidence()
        XCTAssertEqual(afterReview.unverifiedCount, 0)
        XCTAssertTrue(afterReview.groups.isEmpty)
        XCTAssertEqual(library.summary().pages, 1)
    }

    #if SWIFT_PACKAGE
    @MainActor
    func testErasedGhostHeadersForArchivedPagesSkipUnverifiedAndAllowAutoFree() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.setStorageForeground(true)
        try h.store.remember(.init(id: device, name: "Real Pendant"))
        h.engine.reloadJournal()
        let library = try XCTUnwrap(h.engine.library)

        // Archive pages 1000...1089 in session 50 first.
        func makePage(_ index: UInt32, session: UInt32) -> Data {
            let frame = Data([0xb8]) + Data(repeating: UInt8(index % 200), count: 39)
            let audioChunk = scalar(1, 0) + message(2, message(4, frame) + scalar(11, 1))
            let body = scalar(1, 1_700_000_000_000 + UInt64(index) * 1_000) + message(3, audioChunk)
            return scalar(2, UInt64(session)) + scalar(4, UInt64(index)) + scalar(5, UInt64(index)) + message(6, body)
        }
        for i in UInt32(1000)...1089 {
            _ = try library.ingest(makePage(i, session: 50), device: device)
        }
        h.engine.refreshSummary()
        h.engine.setAutoFreeAfterSync(true)
        XCTAssertTrue(h.engine.autoFreeAfterSync)

        // Now Pendant rolled oldest back to 1000 (session 51) and emits erased header-only envelopes
        // for already-archived 1000...1039 (including omitted session=0 variants), normal replays for
        // 1040...1089, and new pages 1090...1099.
        var simOldest: UInt32 = 1000
        let simNewestOpen: UInt32 = 1100
        let totalPages: UInt64 = 95_232
        var acks: [UInt32] = []

        h.radio.storageWriter = { token in
            try CommandPolicy.ack(token, scope: token.scope, connection: try XCTUnwrap(h.radio.generation), index: UInt32(acks.count + 1)) { _ in
                acks.append(token.upTo)
                if token.upTo >= simOldest { simOldest = min(simNewestOpen, token.upTo + 1) }
            }
        }
        func openNewestStatus(requestID: UInt32) -> Data {
            let used = simOldest < simNewestOpen ? UInt64(simNewestOpen - simOldest) : 0
            return status(oldest: simOldest, newest: simNewestOpen, request: requestID, free: totalPages - used, total: totalPages, session: 51)
        }

        h.engine.syncNow()
        h.radio.send(.found(device, "Real Pendant"))
        h.radio.ready()
        h.radio.send(.payload(openNewestStatus(requestID: h.radio.lastRequest)))
        XCTAssertEqual(h.engine.phase, .receiving)
        h.radio.send(.wrote(.startBatch))

        for i in UInt32(1000)...1099 {
            if i < 1020 {
                // Header-only with session (50 or 51) and field 7 set, no field 6.
                let s: UInt64 = i < 1010 ? 50 : 51
                let ghost = scalar(1, 1) + scalar(2, s) + scalar(3, 1) + scalar(4, 1) + scalar(5, UInt64(i)) + scalar(7, 1)
                h.radio.send(.payload(notification([ghost])))
            } else if i < 1040 {
                // Header-only with proto3 omitted session (field 2 absent) and field 7 set.
                let ghost = scalar(1, 1) + scalar(4, 1) + scalar(5, UInt64(i)) + scalar(7, 2)
                h.radio.send(.payload(notification([ghost])))
            } else if i < 1090 {
                h.radio.send(.payload(notification([makePage(i, session: 50)])))
            } else {
                h.radio.send(.payload(notification([makePage(i, session: 51)])))
            }
        }
        XCTAssertEqual(h.engine.phase, .stopping)
        h.radio.send(.wrote(.stopBatch))
        let stopReq = h.radio.lastRequest
        let commandsBeforeAutoFree = h.radio.commands.count
        // Hardware sends a response for STOP before the full status for the next request.
        h.radio.send(.payload(message(6, scalar(1, UInt64(stopReq - 1)))))
        XCTAssertTrue(h.engine.recoveryNeeded)
        XCTAssertTrue(acks.isEmpty)
        h.radio.send(.payload(openNewestStatus(requestID: stopReq)))

        func waitGET(after priorCount: Int) async throws -> UInt32 {
            for _ in 0..<200 {
                if h.radio.commands.count > priorCount && h.radio.commands.last == .status { return h.radio.lastRequest }
                await Task.yield()
            }
            XCTFail("Expected GET status during post-sync auto-free")
            return 0
        }
        let get1 = try await waitGET(after: commandsBeforeAutoFree)
        h.radio.send(.statusWritten(get1))
        h.radio.send(.payload(openNewestStatus(requestID: get1)))

        for _ in 0..<200 where acks.count < 1 { await Task.yield() }
        XCTAssertEqual(acks, [1031])
        let commandsBeforeGet2 = h.radio.commands.count
        h.radio.send(.storageFreeWritten)
        let get2 = try await waitGET(after: commandsBeforeGet2)
        h.radio.send(.statusWritten(get2))
        h.radio.send(.payload(openNewestStatus(requestID: get2)))

        for _ in 0..<200 where acks.count < 2 { await Task.yield() }
        XCTAssertEqual(acks, [1031, 1035])
        let commandsBeforeGet3 = h.radio.commands.count
        h.radio.send(.storageFreeWritten)
        let get3 = try await waitGET(after: commandsBeforeGet3)
        h.radio.send(.statusWritten(get3))
        h.radio.send(.payload(openNewestStatus(requestID: get3)))

        for _ in 0..<200 where h.engine.phase != .idle { await Task.yield() }
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(h.engine.summary.unverifiedFiles, 0)
        XCTAssertEqual(h.engine.lastOutcome?.result, .complete)
        XCTAssertEqual(h.engine.lastOutcome?.unverified, 0)
        XCTAssertEqual(h.engine.lastOutcome?.missing, 0)
        XCTAssertEqual(simOldest, 1036)

        // An erased header for an UNARCHIVED page must still be preserved as unverified (never dropped).
        let unarchivedGhost = scalar(1, 1) + scalar(2, 51) + scalar(5, 2000) + scalar(7, 1)
        XCTAssertEqual(try library.ingest(unarchivedGhost, device: device), .unverified(2000))
        XCTAssertEqual(library.summary().unverifiedFiles, 1)
    }
    #endif
}

#if SWIFT_PACKAGE
/// Today's pull (review round 3 on #42): what the pull reports must follow what `syncNow` did, not engine state
/// read afterwards. Each test drives the real engine and feeds `TodayPullTracker` exactly as `RecordingsTab` does.
@MainActor
final class TodayPullEngineTests: XCTestCase, @unchecked Sendable {
    private let off = "Bluetooth is off or unavailable."

    private func pendingTrial(_ f: StorageSyncFixture) async throws {
        let h = f.h
        let request = try await f.reachPrewrite(oldest: 1, trial: true)
        h.radio.send(.statusWritten(request))
        f.reply(oldest: 1)
        try await f.until("pending request") { h.engine.storagePending }
        h.radio.drop()
        try await f.until("storage job relinquished the connection") { h.engine.canSync || h.engine.phase == .finding }
        if h.engine.phase == .finding { h.engine.cancel() }
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertTrue(h.engine.storagePending)
    }

    /// `RecordingsTab.pullToSync`'s `.start` branch.
    private func pull(_ engine: SyncEngine, _ tracker: inout TodayPullTracker) {
        tracker.afterSyncNow(engine.syncNow(), journalProblem: engine.journalProblem)
    }

    /// `RecordingsTab`'s observer of `syncWaitsForExport`, as SwiftUI calls it once the value turns false.
    private func exportWaitObserved(_ engine: SyncEngine, _ tracker: inout TodayPullTracker) {
        guard !engine.syncWaitsForExport else { return }
        tracker.exportWaitEnded(idle: engine.phase == .idle, journalProblem: engine.journalProblem,
                                dropped: engine.keptTapDropped, message: engine.message)
    }

    /// `RecordingsTab.todaySyncStatus`.
    private func shown(_ tracker: TodayPullTracker, _ engine: SyncEngine) -> String? {
        tracker.status(idle: engine.phase == .idle, choosing: engine.phase == .choosing, canSync: engine.canSync,
                       exportWaiting: engine.syncWaitsForExport, engineStatus: engine.syncStatusMessage)
    }

    /// Bug 2a: Bluetooth off during an export (no stopped record, so nothing is kept for the export): the attempt
    /// fails inside `syncNow`. Today must say so, not that the sync waits for the export.
    func testAPullThatFailsDuringAnExportShowsTheFailure() async throws {
        let work = BufferedWork()
        let f = try StorageSyncFixture(work: work)
        let h = f.h
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        try await f.initialSync()
        h.engine.setAutomaticEnabled(false)
        work.hold = true
        h.engine.exportArchive(documents: h.documents)
        XCTAssertTrue(h.engine.exporting)
        h.radio.unavailable = off
        var tracker = TodayPullTracker()
        pull(h.engine, &tracker)
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(h.engine.message, off)
        XCTAssertEqual(shown(tracker, h.engine), off)
        XCTAssertFalse(tracker.awaitingOutcome, "nothing is queued, so nothing will report later")
        work.drain()
    }

    /// Bug 2b: Bluetooth off while a storage check is pending: the owner's check starts and fails inside `syncNow`
    /// (its request is spent). Today must say so, not that the check is still to come.
    func testAPullThatFailsWhileAStorageCheckIsPendingShowsTheFailure() async throws {
        let f = try StorageSyncFixture()
        let h = f.h
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        try await f.initialSync()
        try await pendingTrial(f)
        h.engine.setAutomaticEnabled(false)
        h.radio.unavailable = off
        var tracker = TodayPullTracker()
        pull(h.engine, &tracker)
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(h.engine.message, off)
        XCTAssertTrue(h.engine.storagePending)
        XCTAssertEqual(shown(tracker, h.engine), off)
        XCTAssertFalse(tracker.awaitingOutcome)
    }

    /// Bug 3: the tap kept for an export is dropped when the owner leaves Keeper, with no phase change. Today must
    /// stop saying the sync will start when the export finishes.
    func testTheExportNoteEndsWhenTheKeptTapIsDropped() async throws {
        let work = BufferedWork()
        let f = try StorageSyncFixture(work: work)
        let h = f.h
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        try await f.initialSync()
        var stopped = h.engine.journal
        let window = SyncWindow(oldest: 100, newest: 105, session: 5, freePages: 94, totalPages: 100)
        stopped.active = SyncRecord(id: UUID(), peripheral: device, window: window, started: .distantPast, batchMayBeActive: false)
        try JSONEncoder.keeper.encode(stopped).write(to: h.engine.journalURL)
        try await f.until("other work finished") { !h.engine.maintainingStorage && h.engine.phase == .idle }
        work.hold = true
        h.engine.exportArchive(documents: h.documents)
        var tracker = TodayPullTracker()
        pull(h.engine, &tracker)
        XCTAssertEqual(shown(tracker, h.engine), TodayPullToSync.exportNote, "kept for the export")
        XCTAssertTrue(h.engine.syncWaitsForExport)
        h.engine.setStorageForeground(false)
        XCTAssertNil(shown(tracker, h.engine), "dropped: the note goes at once, even before the observer runs")
        exportWaitObserved(h.engine, &tracker)
        work.drain()
        for _ in 0..<20 { await Task.yield() }
        h.engine.setStorageForeground(true)
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertNil(shown(tracker, h.engine), "the kept tap was dropped: nothing will start")
        XCTAssertFalse(tracker.awaitingOutcome)
    }

    /// The tap kept for an export runs when the export ends, and ends at once (Bluetooth off): Today shows that.
    func testAKeptTapThatFailsWhenTheExportEndsShowsTheFailure() async throws {
        let work = BufferedWork()
        let f = try StorageSyncFixture(work: work)
        let h = f.h
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        try await f.initialSync()
        var stopped = h.engine.journal
        let window = SyncWindow(oldest: 100, newest: 105, session: 5, freePages: 94, totalPages: 100)
        stopped.active = SyncRecord(id: UUID(), peripheral: device, window: window, started: .distantPast, batchMayBeActive: false)
        try JSONEncoder.keeper.encode(stopped).write(to: h.engine.journalURL)
        try await f.until("other work finished") { !h.engine.maintainingStorage && h.engine.phase == .idle }
        work.hold = true
        h.engine.exportArchive(documents: h.documents)
        var tracker = TodayPullTracker()
        pull(h.engine, &tracker)
        XCTAssertEqual(shown(tracker, h.engine), TodayPullToSync.exportNote)
        h.radio.unavailable = off
        work.drain()
        exportWaitObserved(h.engine, &tracker)
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(h.engine.message, off, "the kept tap's one attempt")
        XCTAssertEqual(shown(tracker, h.engine), off)
        XCTAssertFalse(tracker.awaitingOutcome)
    }

    /// The ordinary results: a pull that starts a sync reports it running; one kept for an export says so.
    func testSyncNowReportsWhatItDid() async throws {
        let work = BufferedWork()
        let f = try StorageSyncFixture(work: work)
        let h = f.h
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        try await f.initialSync()
        h.engine.setAutomaticEnabled(false)
        XCTAssertEqual(h.engine.syncNow(), .running)
        XCTAssertEqual(h.engine.syncNow(), .running, "already running")
        h.engine.cancel()
        XCTAssertEqual(h.engine.phase, .idle)
        h.radio.unavailable = off
        XCTAssertEqual(h.engine.syncNow(), .notStarted(off))
        XCTAssertFalse(h.engine.syncWaitsForExport)
    }

    // MARK: Issue #48 repros

    /// Writes an OFF-confirmed (stopped) record, which the next journal reload must retire before anything syncs.
    private func writeStoppedRecord(_ h: Harness) throws {
        var stopped = h.engine.journal
        let window = SyncWindow(oldest: 100, newest: 105, session: 5, freePages: 94, totalPages: 100)
        stopped.active = SyncRecord(id: UUID(), peripheral: device, window: window, started: .distantPast, batchMayBeActive: false)
        try JSONEncoder.keeper.encode(stopped).write(to: h.engine.journalURL)
    }

    /// #48 item 1: with a storage check pending, a pull whose journal re-read fails reports the journal problem, not a
    /// queued check. The owner's request is still kept: after Retry, the check runs, as before.
    func testAPullBlockedByTheJournalWithAStorageCheckPendingReportsTheJournalProblem() async throws {
        let policy = FaultPolicy()
        let f = try StorageSyncFixture(policy: policy)
        let h = f.h
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        try await f.initialSync()
        try await pendingTrial(f)
        h.engine.setAutomaticEnabled(false)
        try writeStoppedRecord(h)
        policy.failJournal = true
        let lookups = h.radio.lookups.count
        XCTAssertEqual(h.engine.syncNow(), .notStarted(SyncEngine.retirementProblem))
        XCTAssertEqual(h.engine.journalProblem, SyncEngine.retirementProblem)
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(h.radio.lookups.count, lookups, "nothing runs until Retry")
        // Retry, as the Sync tab's button does. As on main, Retry itself starts nothing; the storage check is still
        // ahead of any sync: the owner's next Sync now runs it, and so does an automatic wake.
        policy.failJournal = false
        h.engine.reloadJournal()
        h.engine.launch()
        XCTAssertNil(h.engine.journalProblem)
        XCTAssertTrue(h.engine.storagePending)
        XCTAssertEqual(h.engine.syncNow(), .running)
        XCTAssertEqual(h.engine.phase, .finding)
        XCTAssertEqual(h.radio.lookups.count, lookups + 1)
        XCTAssertEqual(h.radio.freshLookups.last, true, "the storage check's search, not a sync")
        h.engine.cancel()
        try await f.until("idle") { h.engine.phase == .idle }
        XCTAssertTrue(h.engine.storagePending)
        h.engine.setAutomaticEnabled(true)
        h.clock.date += 3600
        h.engine.wakeAutomatic(.launch)
        XCTAssertEqual(h.engine.phase, .finding, "automatic reconciliation still runs")
        XCTAssertEqual(h.radio.freshLookups.last, true, "a reconciliation search, not a sync")
        h.engine.cancel()
    }

    /// #48 item 2 (`afterSyncNow` path): a journal problem shows while it blocks syncing, and goes once Retry fixes it.
    func testAJournalProblemNoteGoesOnceRetryFixesIt() async throws {
        let policy = FaultPolicy()
        let f = try StorageSyncFixture(policy: policy)
        let h = f.h
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        try await f.initialSync()
        h.engine.setAutomaticEnabled(false)
        try await f.until("other work finished") { !h.engine.maintainingStorage && h.engine.phase == .idle }
        try writeStoppedRecord(h)
        policy.failJournal = true
        var tracker = TodayPullTracker()
        pull(h.engine, &tracker)
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertFalse(h.engine.canSync)
        XCTAssertEqual(shown(tracker, h.engine), SyncEngine.retirementProblem)
        policy.failJournal = false
        h.engine.reloadJournal()
        XCTAssertNil(h.engine.journalProblem)
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertTrue(h.engine.canSync)
        XCTAssertNil(shown(tracker, h.engine), "Retry fixed it: syncing is no longer blocked")
    }

    /// #48 item 4: the kept tap is dropped (the owner left Keeper) after another message was written meanwhile. Today
    /// must say nothing, not show that other message as the pull's outcome.
    func testADroppedKeptTapSaysNothingWhateverTheMessage() async throws {
        let work = BufferedWork()
        let f = try StorageSyncFixture(work: work)
        let h = f.h
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        try await f.initialSync()
        try writeStoppedRecord(h)
        try await f.until("other work finished") { !h.engine.maintainingStorage && h.engine.phase == .idle }
        work.hold = true
        h.engine.exportArchive(documents: h.documents)
        var tracker = TodayPullTracker()
        pull(h.engine, &tracker)
        XCTAssertEqual(shown(tracker, h.engine), TodayPullToSync.exportNote)
        h.engine.chooseDifferentPendant()
        XCTAssertEqual(h.engine.message, "Wait for the export to finish, then choose a Pendant.")
        h.engine.setStorageForeground(false)
        exportWaitObserved(h.engine, &tracker)
        work.drain()
        for _ in 0..<20 { await Task.yield() }
        h.engine.setStorageForeground(true)
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertNil(tracker.note, "dropped: nothing will start")
        XCTAssertNil(shown(tracker, h.engine))
    }
}
#endif

/// The Pendant's Bluetooth ID changes on the same iPhone while a download is unfinished, so its old ID never answers.
@MainActor
final class SetAsideDownloadTests: XCTestCase, @unchecked Sendable {
    private let newID = UUID(uuidString: "0D2B9E44-7C35-4F0A-8E11-5A6B7C8D9E0F")!
    private let otherID = UUID(uuidString: "3A7C5D21-94BE-4E6D-B0F2-1C2D3E4F5A6B")!

    /// A download of pages 0 to 9 that stops after page 3. The search for its Pendant is still running.
    private func interrupt(_ h: Harness) throws -> SyncRecord {
        startSync(h, oldest: 0, newest: 9)
        deliver(h, [0, 1, 2, 3])
        h.radio.drop()
        XCTAssertEqual(h.engine.phase, .finding)
        return try XCTUnwrap(h.engine.journal.active)
    }

    /// The same, and the search ended without finding it.
    private func miss(_ h: Harness) throws -> SyncRecord {
        let record = try interrupt(h)
        h.scheduler.fire()
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertTrue(h.engine.canSetDownloadAside)
        return record
    }

    /// One complete sync of pages 0 to 9 with a Pendant the owner picks from the list.
    private func syncChoosing(_ id: UUID, _ h: Harness, line: UInt = #line) {
        XCTAssertEqual(h.engine.phase, .choosing, line: line)
        h.radio.send(.found(id, "Test Pendant"))
        h.engine.choose(id)
        h.radio.ready()
        h.radio.send(.payload(status(oldest: 0, newest: 9, request: UInt32(h.radio.commands.count))))
        XCTAssertEqual(h.engine.phase, .receiving, line: line)
        deliver(h, Array(0...9))
        confirmStop(h, line: line)
        XCTAssertEqual(h.engine.phase, .idle, line: line)
        XCTAssertEqual(h.engine.lastOutcome?.result, .complete, line: line)
        XCTAssertEqual(h.engine.pendant?.id, id, line: line)
    }

    private func assertWaiting(_ h: Harness, _ record: SyncRecord, _ label: String = "", line: UInt = #line) {
        XCTAssertEqual(h.engine.journal.active?.id, record.id, label, line: line)
        XCTAssertNil(h.engine.journal.setAside, label, line: line)
        XCTAssertTrue(h.engine.recoveryNeeded, label, line: line)
        XCTAssertEqual(h.engine.pendant?.id, device, label, line: line)
    }

    private func assertSetAside(_ h: Harness, _ record: SyncRecord, _ label: String = "", line: UInt = #line) {
        XCTAssertNil(h.engine.journal.active, label, line: line)
        XCTAssertEqual(h.engine.journal.setAside?.map(\.id), [record.id], label, line: line)
        XCTAssertEqual(h.engine.journal.setAside?.first?.batchMayBeActive, true, label, line: line)
        XCTAssertFalse(h.engine.recoveryNeeded, label, line: line)
        XCTAssertNil(h.engine.pendant, label, line: line)
        XCTAssertFalse(h.engine.autoFreeAfterSync, label, line: line)
    }

    /// Before, Keeper only ever searched for the old ID, also after a relaunch.
    func testAnUnansweredDownloadIsSetAsideAndTheNewIDSyncs() async throws {
        for relaunched in [false, true] {
            var h = try Harness()
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            let record = try miss(h)
            if relaunched {
                h.close()
                h = try Harness(root: h.root)
                h.engine.launch()
                XCTAssertFalse(h.engine.canSetDownloadAside, "this launch has not searched yet")
                while h.engine.phase == .finding { h.scheduler.fire() }
            }
            h.engine.chooseDifferentPendant()
            XCTAssertEqual(h.engine.phase, .idle, "Switch Pendant stays blocked")
            XCTAssertTrue(h.engine.canSetDownloadAside)

            let commands = h.radio.commands.count, connects = h.radio.connects.count, searches = h.radio.searches.count
            h.engine.setDownloadAside()
            XCTAssertEqual(h.radio.commands.count, commands, "nothing is sent")
            XCTAssertEqual(h.radio.connects.count, connects)
            XCTAssertEqual(h.radio.searches.count, searches)
            assertSetAside(h, record)
            XCTAssertEqual(h.engine.journal.setAside, [record], "exactly as unresolved as before")
            XCTAssertEqual(h.engine.journal.history, [], "never an outcome")
            XCTAssertNil(h.engine.journal.outstanding, "no page counts come from it")
            XCTAssertFalse(h.engine.canSetDownloadAside)
            XCTAssertNotNil(h.engine.setAsideNote)

            h.engine.syncNow()
            syncChoosing(newID, h)
            XCTAssertEqual(h.radio.connects.last, newID)
            XCTAssertEqual(h.engine.journal.setAside, [record], "still kept after another Pendant synced")
            XCTAssertEqual(h.engine.journal.history.map(\.peripheral), [newID])
        }
    }

    /// Choosing the old ID again goes through the interrupted download's own recovery, before any new download.
    func testTheOldIDReturningFinishesItsDownloadFirst() async throws {
        for relaunched in [false, true] {
            var h = try Harness()
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            let record = try miss(h)
            h.engine.setDownloadAside()
            h.engine.syncNow()
            syncChoosing(newID, h)

            h.engine.chooseDifferentPendant()
            h.radio.send(.found(device, "Test Pendant"))
            let commands = h.radio.commands.count
            h.engine.choose(device)
            XCTAssertEqual(h.engine.journal.active, record, "current again, as it was")
            XCTAssertNil(h.engine.journal.setAside)
            XCTAssertEqual(h.engine.pendant?.id, device)
            XCTAssertTrue(h.engine.recoveryNeeded)
            XCTAssertFalse(h.engine.canFreeArchivedBacklog)
            XCTAssertEqual(h.engine.phase, .finding)
            XCTAssertEqual(h.radio.searches.last?.wanted, device)
            if relaunched {
                h.engine.cancel()
                h.close()
                h = try Harness(root: h.root)
                assertWaiting(h, record)
                h.engine.syncNow()
            } else { XCTAssertEqual(h.radio.commands.count, commands) }
            h.radio.send(.found(device, "Test Pendant"))
            h.radio.ready()
            XCTAssertEqual(h.radio.commands.last, .stopBatch, "stopped before anything else")
            confirmStop(h)
            XCTAssertEqual(h.engine.journal.history.last?.id, record.id)
            XCTAssertEqual(h.engine.journal.history.last?.result, .interrupted)
            XCTAssertEqual(h.engine.phase, .connecting, "then Sync now continues")
            h.radio.ready()
            h.radio.send(.payload(status(oldest: 0, newest: 9, request: UInt32(h.radio.commands.count))))
            deliver(h, Array(0...9))
            confirmStop(h)
            XCTAssertEqual(h.engine.lastOutcome?.result, .complete)
            XCTAssertEqual(h.engine.lastOutcome?.replayed, 4, "pages saved before the interruption")
        }
    }

    /// A set-aside ID can't be remembered or start a download in any other way.
    func testASetAsideIDCannotBeUsedWithoutItsRecovery() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let record = try miss(h)
        h.engine.setDownloadAside()
        XCTAssertThrowsError(try h.store.remember(.init(id: device, name: "Synthetic")))
        XCTAssertThrowsError(try h.store.begin(SyncRecord(id: UUID(), peripheral: device, window: record.window,
                                                          started: h.clock.date, batchMayBeActive: true)))
        XCTAssertThrowsError(try h.store.takeUpSetAside(.init(id: newID, name: "Synthetic")), "nothing set aside for it")
        assertSetAside(h, record)
    }

    /// A second ID can be set aside too, and each one keeps its own record.
    func testTwoIDsCanBeSetAside() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let first = try miss(h)
        h.engine.setDownloadAside()
        h.engine.syncNow()
        h.radio.send(.found(newID, "Test Pendant"))
        h.engine.choose(newID)
        h.radio.ready()
        h.radio.send(.payload(status(oldest: 0, newest: 9, request: UInt32(h.radio.commands.count))))
        h.radio.respondToStart()
        h.radio.drop()
        h.scheduler.fire()
        let second = try XCTUnwrap(h.engine.journal.active)
        h.engine.setDownloadAside()
        XCTAssertEqual(h.engine.journal.setAside, [first, second])
        h.engine.syncNow()
        h.radio.send(.found(device, "Test Pendant"))
        h.engine.choose(device)
        XCTAssertEqual(h.engine.journal.active, first)
        XCTAssertEqual(h.engine.journal.setAside, [second])
    }

    func testItIsOfferedOnlyAfterASearchMissedThePendant() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let record = try interrupt(h)
        XCTAssertFalse(h.engine.canSetDownloadAside, "still searching")
        h.engine.cancel()
        XCTAssertFalse(h.engine.canSetDownloadAside, "the owner stopped the search")
        h.engine.setDownloadAside()
        assertWaiting(h, record, "not offered, so it does nothing")

        h.radio.unavailable = "Bluetooth is off."
        h.engine.syncNow()
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertFalse(h.engine.canSetDownloadAside, "Bluetooth off says nothing about the Pendant")
        h.radio.unavailable = nil
        h.radio.searchState = .waitingForBluetooth
        h.engine.syncNow()
        while h.engine.phase == .finding { h.scheduler.fire() }
        XCTAssertFalse(h.engine.canSetDownloadAside, "Bluetooth never became ready")
        h.radio.searchState = .scanning

        // iOS can hand back the saved Pendant without hearing it. Its connection request then never completes.
        h.engine.stopInterruptedSync()
        h.radio.send(.found(device, "Test Pendant"))
        XCTAssertEqual(h.engine.phase, .connecting)
        h.scheduler.fire()
        XCTAssertFalse(h.engine.canSetDownloadAside, "the second search is running")
        h.engine.cancel()
        XCTAssertTrue(h.engine.canSetDownloadAside)

        // It answers after all, although the attempt fails.
        h.engine.stopInterruptedSync()
        h.radio.send(.found(device, "Test Pendant"))
        h.radio.link()
        h.scheduler.fire()
        h.engine.cancel()
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertFalse(h.engine.canSetDownloadAside, "the old ID linked")
        assertWaiting(h, record)
    }

    func testItIsNotOfferedWhileSomethingElseIsWrong() async throws {
        var h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let record = try miss(h)
        h.engine.setProtectedDataAvailable(false)
        XCTAssertFalse(h.engine.canSetDownloadAside, "locked iPhone")
        h.engine.setProtectedDataAvailable(true)
        XCTAssertTrue(h.engine.canSetDownloadAside)
        h.engine.makeFreeing = { _, _ in throw StorageFreeingError.unavailable }
        XCTAssertFalse(h.engine.canSetDownloadAside, "a pending storage-free request can't be ruled out")
        h.close()
        for fault in ["diskFull", "io"] {
            let marker = h.archiveRoot.appending(path: ".fault")
            try Data(fault.utf8).write(to: marker)
            h = try Harness(root: h.root)
            h.engine.launch()
            while h.engine.phase == .finding { h.scheduler.fire() }
            XCTAssertFalse(h.engine.archiveReady, fault)
            XCTAssertFalse(h.engine.canSetDownloadAside, fault)
            assertWaiting(h, record, fault)
            h.close()
            try FileManager.default.removeItem(at: marker)
        }
        // A damaged journal keeps a possibly active batch with no known pages.
        try Data("{".utf8).write(to: h.root.appending(path: "Support/sync-journal.json"))
        h = try Harness(root: h.root)
        h.engine.launch()
        while h.engine.phase == .finding { h.scheduler.fire() }
        XCTAssertTrue(h.engine.recoveryNeeded)
        XCTAssertEqual(h.engine.journal.active?.peripheral, device)
        XCTAssertFalse(h.engine.canSetDownloadAside, "damaged journal")
    }

    /// Cancelling the dialog runs nothing: its one other button is the only caller.
    func testOnlyTheConfirmedButtonSetsItAside() async throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("App")
        var calls = 0
        for file in try FileManager.default.contentsOfDirectory(atPath: app.path) where file.hasSuffix(".swift") {
            let text = try String(contentsOf: app.appendingPathComponent(file), encoding: .utf8)
            calls += text.components(separatedBy: ".setDownloadAside()").count - 1
        }
        XCTAssertEqual(calls, 1)
        let views = try String(contentsOf: app.appendingPathComponent("KeeperViews.swift"), encoding: .utf8)
        XCTAssertTrue(views.contains("Button(\"Set aside\", role: .destructive) { engine.setDownloadAside() }"))
        XCTAssertTrue(views.contains("if engine.canSetDownloadAside {"))
        XCTAssertTrue(views.contains("Text(SyncEngine.setAsideWarning)"))
        XCTAssertTrue(views.contains("Text(SyncEngine.storageWaitReason)"))
    }

    func testAFailedWriteLeavesTheDownloadWaiting() async throws {
        let policy = FaultPolicy()
        let h = try Harness(policy: policy)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let record = try miss(h)
        policy.failJournal = true
        h.engine.setDownloadAside()
        assertWaiting(h, record)
        XCTAssertNotNil(h.engine.interruptedSyncMessage)
        policy.failJournal = false
        XCTAssertTrue(h.engine.canSetDownloadAside, "it can be tried again")
        h.engine.setDownloadAside()
        assertSetAside(h, record)
    }

    /// Automatic sync waits for a chosen Pendant instead of alerting about, or looking for, the old one.
    func testAutomaticSyncWaitsForAChosenPendant() async throws {
        let services = AutomationSpy()
        services.state = .init(enabled: true, qualified: true)
        let h = try Harness(services: services)
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        h.engine.launch()
        _ = try miss(h)
        XCTAssertEqual(h.radio.standing, device)
        h.radio.onConnection?(device, .connected)
        XCTAssertFalse(h.engine.canSetDownloadAside, "it came back between attempts")
        h.engine.cancel()
        XCTAssertFalse(h.engine.canSetDownloadAside)
        h.engine.stopInterruptedSync()
        while h.engine.phase == .finding { h.scheduler.fire() }
        XCTAssertTrue(h.engine.canSetDownloadAside)
        h.engine.setDownloadAside()
        XCTAssertNil(h.radio.standing)
        let searches = h.radio.searches.count
        h.clock.date += 86_400
        for wake in AutoSyncScheduler.Trigger.allCases { h.engine.wakeAutomatic(wake) }
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(h.radio.searches.count, searches)
    }

    private func journalFile(_ root: URL) -> URL { root.appending(path: "Support/sync-journal.json") }

    private func keptCopies(_ root: URL) throws -> [Data] {
        let folder = root.appending(path: "Support")
        return try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("sync-journal-unreadable-") }
            .map { try Data(contentsOf: folder.appending(path: $0)) }
    }

    private func edited(_ journal: SyncJournal, _ edit: (inout [String: Any]) throws -> Void) throws -> Data {
        var top = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder.keeper.encode(journal)) as? [String: Any])
        try edit(&top)
        return try JSONSerialization.data(withJSONObject: top)
    }

    /// A journal with an unfinished download of the new ID, a finished one, missing pages, and downloads of two other
    /// IDs set aside: the old ID's first.
    private func crowdedJournal(_ h: Harness) throws -> SyncJournal {
        let record = try miss(h)
        h.engine.setDownloadAside()
        h.engine.syncNow()
        syncChoosing(newID, h)
        var journal = h.engine.journal
        var other = record
        other.id = UUID()
        other.peripheral = otherID
        journal.setAside = [record, other]
        journal.active = SyncRecord(id: UUID(), peripheral: newID, window: record.window, started: h.clock.date, batchMayBeActive: true)
        // Pages the archive doesn't have, so they stay missing.
        let window = SyncWindow(oldest: 20, newest: 29, session: 3, freePages: 99_990, totalPages: 100_000)
        journal.outstanding = [.init(id: UUID(), peripheral: newID, window: window, gaps: [.init(first: 25, last: 26)])]
        h.close()
        return try JSONDecoder.keeper.decode(SyncJournal.self, from: JSONEncoder.keeper.encode(journal))
    }

    /// Damage in one entry never costs another record, and its ID stays blocked whenever it can be read.
    func testADamagedSetAsideEntryCostsNothingElse() async throws {
        let base = try Harness()
        defer { try? FileManager.default.removeItem(at: base.root) }
        let journal = try crowdedJournal(base)
        let reversed: [String: Any] = ["oldest": 9, "newest": 0, "session": 3]
        let kinds: [(name: String, blocked: Bool, edit: (inout [String: Any]) -> Any)] = [
            ("lost ID", true, { $0["id"] = nil; return $0 }),
            ("unreadable ID", true, { $0["id"] = "x"; return $0 }),
            ("lost start time", true, { $0["started"] = nil; return $0 }),
            ("window of the wrong type", true, { $0["window"] = 7; return $0 }),
            ("null window", true, { $0["window"] = NSNull(); return $0 }),
            ("lost window of a started batch", true, { $0["window"] = nil; $0["startConfirmed"] = true; return $0 }),
            ("lost window of a verified batch", true, { $0["window"] = nil; $0["verified"] = true; return $0 }),
            ("reversed window", true, { $0["window"] = ($0["window"] as? [String: Any] ?? [:]).merging(reversed) { $1 }; return $0 }),
            ("not active", true, { $0["batchMayBeActive"] = false; return $0 }),
            ("damaged window key", true, { $0["windw"] = $0.removeValue(forKey: "window"); return $0 }),
            ("unknown key", true, { $0["verifie"] = true; return $0 }),
            ("lost peripheral", false, { $0["peripheral"] = nil; return $0 }),
            ("unreadable peripheral", false, { $0["peripheral"] = "6F1C2A90"; return $0 }),
            ("not a record", false, { _ in "x" }),
        ]
        for kind in kinds {
            let bytes = try edited(journal) { top in
                var saved = try XCTUnwrap(top["setAside"] as? [Any])
                var first = try XCTUnwrap(saved[0] as? [String: Any])
                saved[0] = kind.edit(&first)
                top["setAside"] = saved
            }
            try bytes.write(to: journalFile(base.root))
            let before = try keptCopies(base.root).count
            let h = try Harness(root: base.root)
            defer { h.close() }
            XCTAssertNil(h.engine.journalProblem, kind.name)
            let loaded = h.engine.journal
            XCTAssertEqual(loaded.active?.id, journal.active?.id, kind.name)
            XCTAssertEqual(loaded.active?.window, journal.active?.window, kind.name)
            XCTAssertEqual(loaded.history, journal.history, kind.name)
            XCTAssertEqual(loaded.outstanding, journal.outstanding, kind.name)
            XCTAssertEqual(loaded.pendant, journal.pendant, kind.name)
            XCTAssertEqual(loaded.setAside?.last, journal.setAside?.last, "\(kind.name): the healthy one is untouched")
            XCTAssertEqual(loaded.setAside?.count, kind.blocked ? 2 : 1, kind.name)
            XCTAssertEqual(loaded.isSetAside(device), kind.blocked, kind.name)
            XCTAssertTrue(loaded.setAside?.allSatisfy(\.batchMayBeActive) == true, kind.name)
            XCTAssertTrue(loaded.storageLockIsPending, kind.name)
            let copies = try keptCopies(base.root)
            XCTAssertEqual(copies.count, before + 1, kind.name)
            XCTAssertTrue(copies.contains(bytes), "\(kind.name): kept byte for byte")
            h.engine.reloadJournal()
            XCTAssertEqual(try keptCopies(base.root).count, before + 1, "\(kind.name): repaired once")
            XCTAssertEqual(h.engine.journal.setAside, loaded.setAside, kind.name)
        }
        // One record where the list should be: its ID can still be read.
        try edited(journal) { $0["setAside"] = try XCTUnwrap($0["setAside"] as? [Any])[0] }.write(to: journalFile(base.root))
        let single = try Harness(root: base.root)
        XCTAssertEqual(single.engine.journal.setAside, [try XCTUnwrap(journal.setAside)[0]])
        XCTAssertEqual(single.engine.journal.active?.id, journal.active?.id)
        XCTAssertTrue(single.engine.journal.storageLockIsPending)
        single.close()
        try edited(journal) { $0["setAside"] = 7 }.write(to: journalFile(base.root))
        let h = try Harness(root: base.root)
        defer { h.close() }
        XCTAssertEqual(h.engine.journal.active?.id, journal.active?.id)
        XCTAssertEqual(h.engine.journal.history, journal.history)
        XCTAssertNil(h.engine.journal.setAside)
        XCTAssertTrue(h.engine.journal.storageLockIsPending)
    }

    /// Damage elsewhere replaces the journal as on `main`, but the IDs set aside stay blocked.
    func testDamageElsewhereKeepsWhatIsSetAside() async throws {
        let base = try Harness()
        defer { try? FileManager.default.removeItem(at: base.root) }
        let journal = try crowdedJournal(base)
        try edited(journal) { $0["history"] = 7 }.write(to: journalFile(base.root))
        let h = try Harness(root: base.root)
        defer { h.close() }
        XCTAssertEqual(h.engine.journal.active?.peripheral, newID)
        XCTAssertNil(h.engine.journal.active?.window)
        XCTAssertEqual(h.engine.journal.setAside, journal.setAside)
        XCTAssertTrue(h.engine.journal.storageLockIsPending)
    }

    /// The recorder file still names the ID that was set aside, so the replacement asks for that one. It keeps its known
    /// pages, stays held, and can be set aside again after a relaunch.
    func testDamageElsewhereKeepsThePagesOfTheIDTheRecorderFileNames() async throws {
        var h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let record = try miss(h)
        h.engine.setDownloadAside()
        h.close()
        try edited(h.engine.journal) { $0["history"] = 7 }.write(to: journalFile(h.root))
        h = try Harness(root: h.root)
        XCTAssertEqual(h.engine.journal.active?.peripheral, device)
        XCTAssertEqual(h.engine.journal.active?.window, record.window)
        XCTAssertEqual(h.engine.journal.active?.held, true)
        XCTAssertNotEqual(h.engine.journal.active?.startConfirmed, true)
        XCTAssertNil(h.engine.journal.setAside)
        XCTAssertTrue(h.engine.recoveryNeeded)
        XCTAssertTrue(h.engine.journal.storageLockIsPending)
    }

    /// Two records that share a sync's ID, which only damage can cause, are still two blocked Pendants, and neither's
    /// result can be recorded for the other.
    func testChoosingOneIDNeverUnblocksAnother() async throws {
        let base = try Harness()
        defer { try? FileManager.default.removeItem(at: base.root) }
        var journal = try crowdedJournal(base)
        let first = try XCTUnwrap(journal.setAside?[0].id)
        journal.setAside?[1].id = first
        let missing = try XCTUnwrap(journal.outstanding?.first).id
        XCTAssertFalse(journal.history.contains { $0.id == missing }, "its history row is gone")
        for shared in [try XCTUnwrap(journal.active).id, try XCTUnwrap(journal.history.last).id, missing] {
            var damaged = journal
            damaged.setAside?[0].id = shared
            try JSONEncoder.keeper.encode(damaged).write(to: journalFile(base.root))
            let h = try Harness(root: base.root)
            defer { h.close() }
            let loaded = h.engine.journal
            XCTAssertEqual(loaded.setAside?.map(\.peripheral), [device, otherID])
            XCTAssertEqual(loaded.setAside?.map(\.window), journal.setAside?.map(\.window))
            XCTAssertFalse(loaded.isSetAside(newID))
            XCTAssertNotEqual(loaded.setAside?[0].id, shared)
            XCTAssertEqual(loaded.active?.id, journal.active?.id)
            XCTAssertEqual(loaded.history, journal.history)
            XCTAssertEqual(loaded.outstanding, journal.outstanding)
            XCTAssertTrue(loaded.storageLockIsPending)
        }
        journal.active = nil
        try JSONEncoder.keeper.encode(journal).write(to: journalFile(base.root))
        let h = try Harness(root: base.root)
        defer { h.close() }
        XCTAssertEqual(Set(try XCTUnwrap(h.engine.journal.setAside).map(\.id)).count, 2)
        XCTAssertTrue(h.engine.journal.storageLockIsPending)
        let kept = try keptCopies(base.root).count, repaired = h.engine.journal.setAside
        h.engine.reloadJournal()
        XCTAssertEqual(try keptCopies(base.root).count, kept, "repaired once")
        XCTAssertEqual(h.engine.journal.setAside, repaired)
        try h.store.takeUpSetAside(.init(id: device, name: "Test Pendant"))
        XCTAssertEqual(h.store.journal.active?.peripheral, device)
        XCTAssertTrue(h.store.journal.isSetAside(otherID))
        XCTAssertThrowsError(try h.store.remember(.init(id: otherID, name: "Other")))
    }

    /// Contradictions are damage too. Every ID involved stays blocked, once.
    func testAContradictionKeepsEveryIDBlockedOnce() async throws {
        let base = try Harness()
        defer { try? FileManager.default.removeItem(at: base.root) }
        let journal = try crowdedJournal(base)
        let saved = try XCTUnwrap(journal.setAside), active = try XCTUnwrap(journal.active)
        var both = saved[0]
        both.id = UUID()
        both.peripheral = newID
        let vague = SyncRecord(id: UUID(), peripheral: device, window: nil, started: base.clock.date, batchMayBeActive: true)
        let cases: [(name: String, edit: (inout SyncJournal) -> Void, setAside: [SyncRecord], active: UUID?, chosen: UUID?)] = [
            ("current and set aside", { $0.setAside = [both] + saved }, saved, active.id, newID),
            ("twice", { $0.setAside = [vague] + saved }, saved, active.id, newID),
            ("the current Pendant", { $0.active = nil; $0.setAside = [both] + saved }, [both] + saved, nil, nil),
        ]
        for item in cases {
            var damaged = journal
            item.edit(&damaged)
            try JSONEncoder.keeper.encode(damaged).write(to: journalFile(base.root))
            let before = try keptCopies(base.root).count
            let h = try Harness(root: base.root)
            defer { h.close() }
            XCTAssertNil(h.engine.journalProblem, item.name)
            XCTAssertEqual(h.engine.journal.setAside, item.setAside, item.name)
            XCTAssertEqual(h.engine.journal.active?.id, item.active, item.name)
            XCTAssertEqual(h.engine.recoveryNeeded, item.active != nil, item.name)
            XCTAssertEqual(h.engine.pendant?.id, item.chosen, item.name)
            XCTAssertEqual(h.engine.journal.history, journal.history, item.name)
            XCTAssertTrue(h.engine.journal.storageLockIsPending, item.name)
            XCTAssertEqual(try keptCopies(base.root).count, before + 1, item.name)
        }
    }

    /// An ID blocked by a damaged entry goes through the usual stop and check when it is chosen, then syncs.
    func testABlockedIDWithUnknownPagesRecoversWhenChosen() async throws {
        var h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        _ = try miss(h)
        h.engine.setDownloadAside()
        h.close()
        try edited(h.engine.journal) { $0["setAside"] = [["peripheral": device.uuidString]] }.write(to: journalFile(h.root))
        h = try Harness(root: h.root)
        XCTAssertNotNil(h.engine.setAsideNote)
        h.engine.syncNow()
        h.radio.send(.found(device, "Test Pendant"))
        h.engine.choose(device)
        XCTAssertTrue(h.engine.recoveryNeeded)
        h.radio.send(.found(device, "Test Pendant"))
        h.radio.ready()
        XCTAssertEqual(h.radio.commands, [.stopBatch], "stopped before anything else")
        confirmStop(h)
        XCTAssertNil(h.engine.journal.active)
        XCTAssertEqual(h.engine.phase, .connecting, "then Sync now continues")
    }

    /// Damage found by any load isn't something setting aside may hide, also once the journal has been rewritten.
    func testItIsNotOfferedAfterADamagedJournal() async throws {
        var h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let record = try miss(h)
        h.close()
        try edited(h.engine.journal) { $0["histry"] = [] as [Any] }.write(to: journalFile(h.root))
        h = try Harness(root: h.root)
        for round in 0..<2 {
            h.engine.stopInterruptedSync()
            while h.engine.phase == .finding { h.scheduler.fire() }
            XCTAssertNotNil(h.engine.journal.active?.window)
            XCTAssertFalse(h.engine.canSetDownloadAside, "round \(round)")
            h.engine.setDownloadAside()
            assertWaiting(h, record)
            try JSONEncoder.keeper.encode(h.engine.journal).write(to: journalFile(h.root))
            h.engine.reloadJournal()
        }
    }

    /// Nor for a later download in the same session, after the damaged journal was replaced or repaired.
    func testItIsNotOfferedForALaterDownloadAfterDamage() async throws {
        for damaged in [#"{"#, #"{"version":1,"history":[],"events":[],"setAside":["x"]}"#] {
            var h = try Harness()
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            _ = try miss(h)
            h.close()
            try Data(damaged.utf8).write(to: journalFile(h.root))
            h = try Harness(root: h.root)
            XCTAssertEqual(try keptCopies(h.root).count, 1, damaged)
            if h.engine.recoveryNeeded {
                h.engine.stopInterruptedSync()
                h.radio.send(.found(device, "Test Pendant"))
                h.radio.ready()
                confirmStop(h)
            }
            XCTAssertEqual(h.engine.phase, .idle, damaged)
            _ = try interrupt(h)
            h.scheduler.fire()
            XCTAssertEqual(h.engine.phase, .idle, damaged)
            XCTAssertNotNil(h.engine.journal.active?.window, damaged)
            XCTAssertFalse(h.engine.canSetDownloadAside, damaged)
        }
    }

    func testTheNoteNamesOneOrSeveral() async throws {
        let base = try Harness()
        defer { try? FileManager.default.removeItem(at: base.root) }
        var journal = try crowdedJournal(base)
        for count in [2, 1] {
            journal.setAside = Array(try XCTUnwrap(journal.setAside).prefix(count))
            try JSONEncoder.keeper.encode(journal).write(to: journalFile(base.root))
            let h = try Harness(root: base.root)
            defer { h.close() }
            let note = try XCTUnwrap(h.engine.setAsideNote)
            XCTAssertEqual(note, count == 1 ? "Unfinished download set aside: …\(device.uuidString.suffix(6)). If that Pendant appears again, choose it to finish."
                : "Unfinished downloads set aside: …\(device.uuidString.suffix(6)), …\(otherID.uuidString.suffix(6)). If one of these Pendants appears again, choose it to finish.")
        }
    }

    /// A journal without the field, as `main` writes it, loads as before, and one with nothing set aside is unchanged.
    func testAJournalWithoutSetAsideDownloadsIsUnchanged() async throws {
        let h = try Harness()
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        let record = try miss(h)
        let file = h.root.appending(path: "Support/sync-journal.json")
        func keys() throws -> Set<String> {
            Set(try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]).keys)
        }
        XCTAssertFalse(try keys().contains("setAside"))
        XCTAssertEqual(try JSONDecoder.keeper.decode(SyncJournal.self, from: Data(contentsOf: file)).active?.id, record.id)
        h.engine.setDownloadAside()
        // What `main` knows (its `SyncJournal.fieldKeys`): the one new key is what makes it lock storage freeing.
        let main: Set<String> = ["version", "pendant", "active", "history", "events", "outstanding", "storageLockPending", "storageLockIncident"]
        XCTAssertEqual(try keys().subtracting(main), ["setAside"])
        XCTAssertEqual(SyncJournalStore.unrecognisedKeys(in: try Data(contentsOf: file)), [])
        h.engine.syncNow()
        h.radio.send(.found(device, "Test Pendant"))
        h.engine.choose(device)
        XCTAssertFalse(try keys().contains("setAside"), "gone once nothing is set aside")
    }

    /// Damage inside a set-aside record locks storage freeing, as in the active one.
    func testAnUnknownKeyInASetAsideRecordIsNoticed() async throws {
        let json = #"{"version":1,"setAside":[{"id":"x","verifie":true}],"active":{"windw":1}}"#
        XCTAssertEqual(SyncJournalStore.unrecognisedKeys(in: Data(json.utf8)), ["active.windw", "setAside.verifie"])
    }

    #if SWIFT_PACKAGE
    private func copyOf(_ root: URL) throws -> URL {
        let copy = root.deletingLastPathComponent().appending(path: "PendantKeeper-" + UUID().uuidString)
        try FileManager.default.copyItem(at: root, to: copy)
        return copy
    }

    /// Ends the process after every write of setting aside, and of choosing the old ID again. Each relaunch finds the
    /// download either waiting or set aside, never both, and Auto-free off. `held` ends the batch before its START was
    /// confirmed, which adds the storage-freeing lock's own write.
    func testAKillAtAnyWriteLeavesOneState() async throws {
        for held in [false, true] {
            let h = try Harness()
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            h.engine.syncNow()
            syncChoosing(device, h)
            h.engine.setAutoFreeAfterSync(true)
            XCTAssertTrue(h.engine.autoFreeAfterSync)
            if held { h.radio.startResponse = .held }
            startSync(h, oldest: 0, newest: 9)
            h.radio.respondToStart()
            h.radio.drop()
            while h.engine.phase == .finding { h.scheduler.fire() }
            let record = try XCTUnwrap(h.engine.journal.active)
            XCTAssertEqual(record.held, held)
            XCTAssertTrue(h.engine.canSetDownloadAside)

            let autoFree = "Support/auto-free-setting.json"
            var points = [try copyOf(h.root)]
            defer { points.forEach { try? FileManager.default.removeItem(at: $0) } }
            h.store.afterCommit = { _ in (try? self.copyOf(h.root)).map { points.append($0) } }
            h.engine.setDownloadAside()
            assertSetAside(h, record)
            XCTAssertEqual(points.count, held ? 3 : 2, "every journal write")
            // Only the Auto-free setting was written.
            let first = try copyOf(points[0])
            try Data(contentsOf: h.root.appending(path: autoFree)).write(to: first.appending(path: autoFree))
            points.insert(first, at: 1)
            for (index, point) in points.enumerated() {
                let r = try Harness(root: point)
                defer { r.close() }
                let label = "held \(held), write \(index)"
                XCTAssertEqual(r.engine.autoFreeAfterSync, index == 0, label)
                if index == points.count - 1 {
                    assertSetAside(r, record, label)
                    r.engine.syncNow()
                    XCTAssertEqual(r.engine.phase, .choosing, label)
                } else {
                    assertWaiting(r, record, label)
                    r.engine.syncNow()
                    XCTAssertEqual(r.radio.searches.last?.wanted, device, label)
                }
            }

            var returns: [URL] = []
            defer { returns.forEach { try? FileManager.default.removeItem(at: $0) } }
            h.store.afterCommit = { _ in (try? self.copyOf(h.root)).map { returns.append($0) } }
            h.engine.syncNow()
            h.radio.send(.found(device, "Test Pendant"))
            h.engine.choose(device)
            h.store.afterCommit = nil
            XCTAssertEqual(returns.count, 1)
            // The recorder's own file is written before the journal: with only that one, it is still set aside.
            let before = try copyOf(try XCTUnwrap(points.last))
            returns.insert(before, at: 0)
            try JSONEncoder().encode(device).write(to: before.appending(path: "Support/batch-recorder.json"))
            for (index, point) in returns.enumerated() {
                let r = try Harness(root: point)
                defer { r.close() }
                if index == 0 { assertSetAside(r, record, "held \(held)") } else { assertWaiting(r, record, "held \(held)") }
            }
        }
    }

    private struct DirectorySyncFailed: Error {}

    /// Fails write `number` from now on: before its rename (`landed` false, any file in `Support`), or after the rename of
    /// a journal write, when only the directory sync is lost.
    private func failWrite(_ number: Int, landed: Bool, _ h: Harness, _ policy: NthWritePolicy) {
        policy.failing = landed ? 0 : number
        var left = number
        h.store.directorySyncFault = !landed ? nil : {
            left -= 1
            if left == 0 { throw DirectorySyncFailed() }
        }
    }

    private func settle(_ h: Harness) {
        for _ in 0..<20 where h.engine.phase != .idle && h.engine.phase != .choosing {
            if h.engine.phase == .disconnecting { h.radio.send(.disconnected(nil)) }
            else if h.engine.phase == .finding { h.scheduler.fire() }
            else { h.engine.cancel() }
        }
    }

    /// Any write of setting aside, or of choosing a Pendant, fails before or after its rename. What Keeper goes by is
    /// what is on disk, so nothing that follows, a second failure included, makes the journal unreadable or unblocks the
    /// old ID.
    func testAFailedWriteNeverSplitsMemoryFromDisk() async throws {
        enum Step: CaseIterable { case aside, asideHeld, returning, newPendant }
        enum Next: Hashable { case choose(Int, landed: Bool), automatic, relaunch }
        let followers: [Next] = [.automatic, .relaunch] + [false, true].flatMap { l in (1...3).map { .choose($0, landed: l) } }
        var failures: [Step: Int] = [:]
        for step in Step.allCases {
            for landed in [false, true] {
                for next in followers {
                    for number in 1...6 {
                        let label = "\(step), landed \(landed), write \(number), then \(next)"
                        let policy = NthWritePolicy(), services = AutomationSpy()
                        services.state = .init(enabled: true, qualified: true)
                        let h = try Harness(policy: policy, services: services)
                        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
                        h.engine.launch()
                        if step == .asideHeld {
                            h.radio.startResponse = .held
                            startSync(h, oldest: 0, newest: 9)
                            h.radio.respondToStart()
                            h.radio.drop()
                            while h.engine.phase == .finding { h.scheduler.fire() }
                            h.radio.startResponse = .success
                        } else { _ = try miss(h) }
                        XCTAssertTrue(h.engine.canSetDownloadAside, label)
                        if step == .returning || step == .newPendant {
                            h.engine.setDownloadAside()
                            h.engine.syncNow()
                            if step == .returning {
                                syncChoosing(newID, h)
                                h.engine.chooseDifferentPendant()
                            }
                            h.radio.send(.found(step == .returning ? device : newID, "Test Pendant"))
                        }
                        failWrite(number, landed: landed, h, policy)
                        let commands = h.radio.commands.count, connects = h.radio.connects.count
                        switch step {
                        case .aside, .asideHeld: h.engine.setDownloadAside()
                        case .returning: h.engine.choose(device)
                        case .newPendant: h.engine.choose(newID)
                        }
                        let failed = step == .returning || step == .newPendant ? h.engine.phase != .connecting && h.engine.phase != .finding
                            : landed ? h.engine.recoveryNeeded || number <= (step == .asideHeld ? 2 : 1) : policy.failing == 0
                        failWrite(0, landed: false, h, policy)
                        guard failed else { break }
                        failures[step, default: 0] += 1
                        settle(h)
                        XCTAssertEqual(h.engine.phase, .idle, label)
                        XCTAssertEqual(h.radio.commands.count, commands, "\(label): nothing is sent")
                        XCTAssertEqual(h.radio.connects.count, connects, "\(label): nothing is connected")

                        func check(_ engine: SyncEngine, _ moment: String, line: UInt = #line) throws {
                            XCTAssertNil(engine.journalProblem, "\(label), \(moment)", line: line)
                            XCTAssertEqual(try JSONEncoder.keeper.encode(engine.journal), try Data(contentsOf: journalFile(h.root)),
                                           "\(label), \(moment): memory is what is on disk", line: line)
                            XCTAssertTrue(engine.journal.active?.peripheral == device || engine.journal.isSetAside(device),
                                          "\(label), \(moment): the old ID is blocked", line: line)
                            XCTAssertEqual(engine.recoveryNeeded, engine.journal.active != nil, "\(label), \(moment)", line: line)
                            XCTAssertEqual(engine.pendant?.id, engine.journal.pendant?.id, "\(label), \(moment)", line: line)
                        }
                        try check(h.engine, "after the failure")
                        XCTAssertEqual(h.radio.standing, h.engine.recoveryNeeded ? device : h.engine.pendant?.id, label)

                        switch next {
                        case .relaunch: break
                        case .automatic:
                            h.clock.date += 86_400
                            for wake in AutoSyncScheduler.Trigger.allCases { h.engine.wakeAutomatic(wake) }
                            settle(h)
                            XCTAssertEqual(h.radio.commands.count, commands, label)
                            try check(h.engine, "after automatic sync")
                        case let .choose(second, secondLanded):
                            h.engine.chooseDifferentPendant()
                            XCTAssertEqual(h.engine.phase == .choosing, !h.engine.recoveryNeeded, "\(label): blocked while it waits")
                            guard h.engine.phase == .choosing else { break }
                            h.radio.send(.found(newID, "Test Pendant"))
                            failWrite(second, landed: secondLanded, h, policy)
                            h.engine.choose(newID)
                            let chosen = h.engine.phase == .connecting
                            if chosen {
                                h.radio.ready()
                                h.radio.send(.payload(status(oldest: 0, newest: 9, request: UInt32(h.radio.commands.count))))
                                h.radio.drop()
                            }
                            settle(h)
                            failWrite(0, landed: false, h, policy)
                            if !chosen { try check(h.engine, "after the second failure") }
                        }
                        h.close()
                        let r = try Harness(root: h.root)
                        defer { r.close() }
                        try check(r.engine, "relaunched")
                        if r.engine.recoveryNeeded { r.engine.syncNow() } else {
                            r.engine.chooseDifferentPendant()
                            XCTAssertEqual(r.engine.phase, .choosing, label)
                            r.radio.send(.found(device, "Test Pendant"))
                            r.engine.choose(device)
                        }
                        XCTAssertEqual(r.radio.searches.last?.wanted, r.engine.journal.active?.peripheral, "\(label): its recovery comes first")
                    }
                }
            }
        }
        // Eight followers for each failed write. Setting aside: the setting (before its rename only), the journal, and the
        // diagnostics file after it is done; held adds the lock's journal write. Choosing the old ID: the recorder's file
        // (before its rename only) and the journal. A new Pendant: the journal.
        XCTAssertEqual(failures, [.aside: 32, .asideHeld: 48, .returning: 24, .newPendant: 16])
    }

    /// The journal can't be read back either: as for any unreadable journal, nothing runs until Retry reads it.
    func testAFailedWriteThatCannotBeReadBackBlocksEverything() async throws {
        for choosing in [false, true] {
            let services = AutomationSpy()
            services.state = .init(enabled: true, qualified: true)
            let h = try Harness(services: services)
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            h.engine.launch()
            let record = try miss(h)
            if choosing {
                h.engine.setDownloadAside()
                h.engine.syncNow()
                h.radio.send(.found(device, "Test Pendant"))
            }
            let file = journalFile(h.root), away = h.root.appending(path: "away.json")
            h.store.directorySyncFault = {
                try FileManager.default.moveItem(at: file, to: away)
                try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
                throw DirectorySyncFailed()
            }
            if choosing { h.engine.choose(device) } else { h.engine.setDownloadAside() }
            h.store.directorySyncFault = nil
            settle(h)
            let label = "choosing \(choosing)"
            XCTAssertNotNil(h.engine.journalProblem, label)
            XCTAssertNil(h.radio.standing, label)
            XCTAssertFalse(h.engine.canSync, label)
            let searches = h.radio.searches.count
            h.clock.date += 86_400
            for wake in AutoSyncScheduler.Trigger.allCases where wake != .unlock { h.engine.wakeAutomatic(wake) }
            h.engine.syncNow()
            h.engine.stopInterruptedSync()
            h.engine.checkOnFreshConnection()
            h.engine.chooseDifferentPendant()
            XCTAssertEqual(h.engine.phase, .idle, label)
            XCTAssertEqual(h.radio.searches.count, searches, label)

            try FileManager.default.removeItem(at: file)
            try FileManager.default.moveItem(at: away, to: file)
            h.engine.reloadJournal()
            XCTAssertNil(h.engine.journalProblem, label)
            if choosing { assertWaiting(h, record, label) } else { assertSetAside(h, record, label) }
        }
    }

    /// The new ID's own download starts, and that write lands although it fails. Choosing the old ID next must not leave
    /// the recorder's file naming one ID while the journal on disk has the other's download active.
    func testAFailedStartNeverMakesTheJournalUnreadable() async throws {
        for number in 1...4 {
            let policy = NthWritePolicy()
            let h = try Harness(policy: policy)
            defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
            _ = try miss(h)
            h.engine.setDownloadAside()
            h.engine.syncNow()
            h.radio.send(.found(newID, "Test Pendant"))
            h.engine.choose(newID)
            h.radio.ready()
            failWrite(1, landed: true, h, policy)
            h.radio.send(.payload(status(oldest: 0, newest: 9, request: UInt32(h.radio.commands.count))))
            XCTAssertNotEqual(h.radio.commands.last, .startBatch)
            settle(h)
            let onDisk = try JSONDecoder.keeper.decode(SyncJournal.self, from: Data(contentsOf: journalFile(h.root)))
            XCTAssertEqual(onDisk.active?.peripheral, newID, "it landed")
            h.engine.chooseDifferentPendant()
            h.radio.send(.found(device, "Test Pendant"))
            failWrite(number, landed: false, h, policy)
            h.engine.choose(device)
            settle(h)
            XCTAssertNil(h.engine.journalProblem, "write \(number)")
            h.close()
            let r = try Harness(root: h.root)
            defer { r.close() }
            XCTAssertNil(r.engine.journalProblem, "write \(number)")
            XCTAssertTrue(r.engine.journal.active?.peripheral == device || r.engine.journal.isSetAside(device), "write \(number)")
        }
    }

    /// The coordinator's own state save failed: storage freeing needs a relaunch first, so this isn't offered.
    func testItIsNotOfferedWhileFreeingIsFaulted() async throws {
        let f = try StorageSyncFixture()
        let h = f.h
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        try await f.passFirstTrial()
        h.clock.date += 601
        h.engine.syncNow()
        f.connect()
        f.reply(oldest: 33)
        h.radio.respondToStart()
        h.radio.drop()
        while h.engine.phase == .finding { h.scheduler.fire() }
        XCTAssertTrue(h.engine.canSetDownloadAside)
        let state = h.archiveRoot.appending(path: "storage-freeing/state.json")
        let saved = try Data(contentsOf: state)
        try FileManager.default.removeItem(at: state)
        try FileManager.default.createDirectory(at: state.appending(path: "x"), withIntermediateDirectories: true)
        try h.store.deferStorageLock("Synthetic lock")
        h.engine.reloadJournal()
        try FileManager.default.removeItem(at: state)
        try saved.write(to: state)
        h.engine.reloadJournal()
        XCTAssertNil(h.engine.journal.storageLockPending, "recorded")
        XCTAssertTrue(h.engine.canSync)
        XCTAssertFalse(h.engine.storagePending)
        XCTAssertFalse(h.engine.canSetDownloadAside)
    }

    /// A damaged set-aside entry takes the permit of an ID that passed its trial.
    func testADamagedEntryLocksFreeing() async throws {
        let f = try StorageSyncFixture()
        let h = f.h
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        try await f.passFirstTrial()
        let permit = h.root.appending(path: "Support/Archive/storage-freeing/owner-trial.permit")
        XCTAssertTrue(FileManager.default.fileExists(atPath: permit.path))
        try edited(h.engine.journal) { $0["setAside"] = ["x"] }.write(to: journalFile(h.root))
        h.engine.reloadJournal()
        XCTAssertFalse(FileManager.default.fileExists(atPath: permit.path))
        XCTAssertFalse(h.engine.storageTrialPassed)
        XCTAssertNil(h.engine.journal.storageLockPending, "recorded by the coordinator")
    }

    /// The old ID passed its trial and has Auto-free on. The new one frees nothing, also after its copies are old
    /// enough and after a relaunch. The old one is stopped and checked first; then, as the confirmation says, its passed
    /// trial still counts, so its follow-up sync frees space again although Auto-free stays off.
    func testNothingAboutFreeingCarriesOver() async throws {
        let f = try StorageSyncFixture()
        let h = f.h
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        try await f.passFirstTrial()
        h.engine.setAutoFreeAfterSync(true)
        XCTAssertTrue(h.engine.autoFreeAfterSync)
        h.clock.date += 601
        h.engine.syncNow()
        f.connect()
        f.reply(oldest: 33)
        XCTAssertEqual(h.engine.phase, .receiving)
        h.radio.respondToStart()
        h.radio.drop()
        while h.engine.phase == .finding { h.scheduler.fire() }
        XCTAssertTrue(h.engine.canSetDownloadAside)
        let record = try XCTUnwrap(h.engine.journal.active)
        h.engine.setDownloadAside()
        assertSetAside(h, record)
        XCTAssertFalse(h.engine.storageTrialPassed)
        XCTAssertFalse(h.engine.canStartStorageTrial, "no Pendant is chosen")

        for round in 0..<3 {
            h.engine.syncNow()
            f.connect(newID)
            f.reply(oldest: 33)
            f.deliverAndStop(oldest: 33)
            try await f.until("new ID, sync \(round)") { h.engine.phase == .idle && h.engine.canSync }
            XCTAssertEqual(h.engine.lastOutcome?.result, .complete)
            XCTAssertEqual(f.writes, [32], "nothing is freed for the new ID")
            XCTAssertFalse(h.engine.storageTrialPassed)
            XCTAssertFalse(h.engine.autoFreeAfterSync)
            h.clock.date += 86_401
        }
        XCTAssertTrue(h.engine.canStartStorageTrial, "a new trial is needed, as for any new Pendant")

        let copy = try copyOf(h.root)
        defer { try? FileManager.default.removeItem(at: copy) }
        let r = try StorageSyncFixture(root: copy, date: h.clock.date)
        defer { r.h.close() }
        try await r.until("relaunched") { r.h.engine.library != nil && !r.h.engine.maintainingStorage }
        XCTAssertEqual(r.h.engine.pendant?.id, newID)
        XCTAssertFalse(r.h.engine.storageTrialPassed)
        XCTAssertFalse(r.h.engine.autoFreeAfterSync)

        h.engine.chooseDifferentPendant()
        h.radio.send(.found(device, "Synthetic"))
        h.engine.choose(device)
        XCTAssertTrue(h.engine.recoveryNeeded)
        XCTAssertFalse(h.engine.canStartStorageTrial)
        XCTAssertFalse(h.engine.canFreeArchivedBacklog)
        h.radio.send(.found(device, "Synthetic"))
        h.radio.ready()
        XCTAssertEqual(h.radio.commands.last, .stopBatch)
        XCTAssertEqual(f.writes, [32])
        confirmStop(h)
        XCTAssertEqual(h.engine.journal.history.last?.id, record.id)
        XCTAssertEqual(h.engine.phase, .connecting, "then Sync now continues")
        h.radio.ready()
        f.reply(oldest: 33)
        XCTAssertEqual(f.writes, [32], "nothing is freed before its copies are checked again")
        let count = h.radio.commands.count
        f.deliverAndStop(oldest: 33)
        let pre = try await f.waitForGET(after: count + 2)
        XCTAssertFalse(h.engine.autoFreeAfterSync)
        h.radio.send(.statusWritten(pre))
        f.reply(oldest: 33)
        try await f.until("the passed trial frees again") { f.writes.count == 2 }
        XCTAssertTrue(h.engine.storageTrialPassed)
        XCTAssertTrue(SyncEngine.setAsideWarning.contains("If it had passed the storage-free trial, it then goes on freeing space by itself."))
        h.engine.cancel()
        try await f.until("stopped") { h.engine.phase == .idle }
    }

    /// `main` doesn't know the new key. Reading the same bytes with a key this build doesn't know shows what it does: the
    /// permit goes and the old ID has to pass a new trial.
    func testAnOlderBuildLocksFreeing() async throws {
        let f = try StorageSyncFixture()
        let h = f.h
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        try await f.passFirstTrial()
        h.clock.date += 601
        h.engine.syncNow()
        f.connect()
        f.reply(oldest: 33)
        h.radio.respondToStart()
        h.radio.drop()
        while h.engine.phase == .finding { h.scheduler.fire() }
        h.engine.setDownloadAside()
        let permit = "Support/Archive/storage-freeing/owner-trial.permit"
        XCTAssertTrue(FileManager.default.fileExists(atPath: h.root.appending(path: permit).path))
        let copy = try copyOf(h.root)
        defer { try? FileManager.default.removeItem(at: copy) }
        let file = copy.appending(path: "Support/sync-journal.json")
        let text = try String(contentsOf: file, encoding: .utf8)
        try Data(text.replacingOccurrences(of: "\"setAside\"", with: "\"unknownToMain\"").utf8).write(to: file)
        let r = try StorageSyncFixture(root: copy, date: h.clock.date)
        defer { r.h.close() }
        try await r.until("relaunched") { r.h.engine.library != nil && !r.h.engine.maintainingStorage }
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.appending(path: permit).path))
        r.h.engine.syncNow()
        r.connect()
        r.reply(oldest: 33)
        r.deliverAndStop(oldest: 33)
        try await r.until("synced") { r.h.engine.phase == .idle }
        XCTAssertFalse(r.h.engine.storageTrialPassed)
        XCTAssertEqual(r.writes, [])
    }

    /// Left as on `main`: Core keeps one pending storage-free request for the whole archive, so the check waits for the
    /// old ID, nothing is written again and no other ID can be chosen.
    func testAnUnconfirmedStorageWriteKeepsWaitingForTheOldID() async throws {
        let f = try StorageSyncFixture()
        let h = f.h
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        try await f.initialSync()
        let pre = try await f.reachPrewrite(oldest: 1, trial: true)
        h.radio.send(.statusWritten(pre))
        f.reply(oldest: 1)
        try await f.until("trial submission") { f.writes == [32] }
        h.radio.drop()
        try await f.until("disconnected") { h.engine.phase == .idle }
        XCTAssertTrue(h.engine.storagePending)
        try await f.until("storage job unwound") { h.engine.canSync }
        let searches = h.radio.searches.count
        h.engine.chooseDifferentPendant()
        XCTAssertEqual(h.engine.phase, .idle)
        XCTAssertEqual(h.radio.searches.count, searches)
        try await f.until("the check starts") { h.engine.syncNow(); return h.engine.phase != .idle }
        XCTAssertEqual(h.radio.searches.last?.wanted, device)
        while h.engine.phase == .finding { h.scheduler.fire() }
        XCTAssertFalse(h.engine.canSetDownloadAside)
        h.engine.setDownloadAside()
        XCTAssertTrue(h.engine.storagePending)
        XCTAssertNil(h.engine.journal.setAside)
        XCTAssertEqual(f.writes, [32])
    }

    /// The app ended during a trial's own download: both wait, so setting the download aside would not help and isn't offered.
    func testADownloadIsNotSetAsideWhileAStorageWriteIsUnconfirmed() async throws {
        let f = try StorageSyncFixture()
        let h = f.h
        defer { h.close(); try? FileManager.default.removeItem(at: h.root) }
        try await f.initialSync()
        let pre = try await f.reachPrewrite(oldest: 1, trial: true)
        h.radio.send(.statusWritten(pre))
        f.reply(oldest: 1)
        try await f.until("trial submission") { f.writes == [32] }
        h.radio.send(.storageFreeWritten)
        let post = try await f.waitForGET(after: Int(pre))
        h.radio.send(.statusWritten(post))
        f.reply(oldest: 33)
        try await f.until("trial observation") { h.engine.phase == .receiving }
        h.radio.respondToStart()
        let copy = try copyOf(h.root)
        defer { try? FileManager.default.removeItem(at: copy) }
        let r = try StorageSyncFixture(root: copy, date: h.clock.date)
        defer { r.h.close() }
        try await r.until("relaunched and searched") {
            while r.h.engine.phase == .finding { r.h.scheduler.fire() }
            return r.h.engine.canSync
        }
        XCTAssertTrue(r.h.engine.recoveryNeeded)
        XCTAssertTrue(r.h.engine.storagePending)
        XCTAssertFalse(r.h.engine.canSetDownloadAside)
        r.h.engine.setDownloadAside()
        XCTAssertNotNil(r.h.engine.journal.active)
        XCTAssertNil(r.h.engine.journal.setAside)
    }
    #endif
}
