import Combine
import Foundation
import PendantCore

@MainActor
protocol SyncTimer: AnyObject { func cancel() }

@MainActor
protocol SyncScheduler: AnyObject {
    func after(_ seconds: Double, _ action: @escaping @MainActor () -> Void) -> any SyncTimer
}

@MainActor
final class TaskScheduler: SyncScheduler {
    private final class Handle: SyncTimer {
        var task: Task<Void, Never>?
        func cancel() { task?.cancel() }
    }

    func after(_ seconds: Double, _ action: @escaping @MainActor () -> Void) -> any SyncTimer {
        let handle = Handle()
        handle.task = Task { @MainActor in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard !Task.isCancelled else { return }
            action()
        }
        return handle
    }
}

/// Pendant Keeper's sync state machine. It keeps Pendant Trial's hardware-validated rules:
/// a correlated status reply with downloads OFF before any batch, a durable journal entry before
/// the batch request, and a correlated OFF reply before the batch gate is cleared.
@MainActor
final class SyncEngine: ObservableObject {
    enum Phase: Equatable {
        case idle, choosing, finding, connecting, checkingStatus, receiving, stopping
        case stoppingInterrupted, disconnecting
    }

    enum Purpose: Equatable { case sync, cleanup(thenSync: Bool), freshStatus }

    struct Progress: Equatable {
        let window: SyncWindow
        let started: Date
        var firstPage: Date?
        var lastPage: Date?
        var received = 0
        var newPages = 0
        var replayed = 0
        var conflicts = 0
        var unverified = 0
        var outsideWindow = 0
        var malformedNotifications = 0

        var fraction: Double { window.count == 0 ? 1 : min(1, Double(received) / Double(window.count)) }
        var rate: Double? {
            guard let firstPage, let lastPage, received > 1 else { return nil }
            let elapsed = lastPage.timeIntervalSince(firstPage)
            return elapsed > 0 ? Double(received - 1) / elapsed : nil
        }
        var remainingSeconds: Double? {
            guard let rate, rate > 0 else { return nil }
            return Double(max(0, window.count - received)) / rate
        }
    }

    struct Timing {
        var find: Double = 30
        var choose: Double = 120
        var connect: Double = 25
        var status: Double = 15
        var firstPage: Double = 30
        var stall: Double = 20
        var stop: Double = 10
        var disconnect: Double = 8
    }

    @Published private(set) var phase = Phase.idle
    @Published private(set) var message = ""
    @Published private(set) var progress: Progress?
    @Published private(set) var candidates: [UUID: String] = [:]
    @Published private(set) var pendant: RememberedPendant?
    @Published private(set) var recoveryNeeded = false
    @Published private(set) var journalProblem: String?
    @Published private(set) var lastOutcome: SyncOutcome?
    @Published private(set) var summary = ArchiveSummary()
    @Published private(set) var exportMessage: String?

    let library: KeeperArchive?
    let libraryProblem: String?
    private let radio: any KeeperRadio
    private let store: SyncJournalStore
    private let scheduler: any SyncScheduler
    private let now: () -> Date
    let timing: Timing

    private var purpose = Purpose.sync
    private var target: UUID?
    private var timer: (any SyncTimer)?
    private var preflightRequest: UInt32?
    private var stopStatusRequest: UInt32?
    private var statusRejection = ""
    private var stopReason: String?
    private var receivedIndices = Set<UInt32>()
    private var afterDisconnect: (() -> Void)?
    private var automaticCleanupUsed = false
    private var archiveChanged = false

    static let idleHint = "Close the Limitless app, keep the Pendant near this iPhone, then tap Sync now."

    init(radio: any KeeperRadio, store: SyncJournalStore, library: KeeperArchive?, libraryProblem: String? = nil,
         scheduler: any SyncScheduler = TaskScheduler(), now: @escaping () -> Date = Date.init, timing: Timing = Timing()) {
        self.radio = radio
        self.store = store
        self.library = library
        self.libraryProblem = library == nil ? (libraryProblem ?? "The archive could not be opened.") : nil
        self.scheduler = scheduler
        self.now = now
        self.timing = timing
        radio.event = { [weak self] in self?.receive($0) }
        reloadJournal()
        refreshSummary()
    }

    static func live(protectedDataAvailable available: Bool) -> SyncEngine {
        var problem: String?
        let library: KeeperArchive?
        do { library = try KeeperArchive(root: KeeperArchive.defaultRoot(), protectedDataAvailable: available) }
        catch { library = nil; problem = "The archive could not be opened (\(error))." }
        let directory = (try? SyncJournalStore.defaultDirectory())
            ?? URL.applicationSupportDirectory.appending(path: "Pendant Keeper", directoryHint: .isDirectory)
        return SyncEngine(radio: KeeperBluetooth(), store: SyncJournalStore(directory: directory),
                          library: library, libraryProblem: problem)
    }

    var journal: SyncJournal { store.journal }
    var journalURL: URL { store.file }
    var isBusy: Bool { phase != .idle }
    var canSync: Bool {
        phase == .idle && journalProblem == nil && library?.state == .ready && library?.indexed == true
    }

    // MARK: Journal

    func reloadJournal() {
        guard phase == .idle else { return }
        do {
            var journal = try store.load()
            // Killed after a correlated OFF but before completion: the batch is known to be stopped.
            if let record = journal.active, !record.batchMayBeActive {
                try store.complete(outcome(for: record, result: .interrupted,
                                           note: "The app stopped after the Pendant confirmed downloads were off."))
                journal = store.journal
            }
            journalProblem = nil
            pendant = journal.pendant
            lastOutcome = journal.history.last
            recoveryNeeded = journal.active?.batchMayBeActive == true
            message = recoveryNeeded
                ? "The last sync was interrupted. Pendant Keeper must first stop the Pendant’s download on a fresh connection."
                : Self.idleHint
        } catch {
            journalProblem = "The sync journal could not be read. Unlock the iPhone and tap Retry. Syncing is blocked until then."
            message = journalProblem ?? ""
        }
    }

    // MARK: Actions

    /// Called at launch. An interrupted batch is stopped before anything else.
    func launch() {
        if recoveryNeeded, phase == .idle, journalProblem == nil { stopInterruptedSync() }
    }

    func syncNow() {
        guard phase == .idle else { return }
        reloadJournal()
        guard journalProblem == nil else { return }
        guard canSync else {
            message = libraryProblem ?? KeeperArchiveError.notIndexed.errorDescription ?? ""
            return
        }
        automaticCleanupUsed = false
        if recoveryNeeded { begin(.cleanup(thenSync: true)) } else { begin(.sync) }
    }

    func stopInterruptedSync() {
        guard phase == .idle, recoveryNeeded else { return }
        automaticCleanupUsed = false
        begin(.cleanup(thenSync: false))
    }

    /// Status only, no stop command: for when a stop write could not be confirmed.
    func checkOnFreshConnection() {
        guard phase == .idle, recoveryNeeded else { return }
        automaticCleanupUsed = false
        begin(.freshStatus)
    }

    func chooseDifferentPendant() {
        guard phase == .idle, !recoveryNeeded, journalProblem == nil else { return }
        purpose = .sync
        startChoosing()
    }

    func choose(_ id: UUID) {
        guard phase == .choosing, let name = candidates[id] else { return }
        do { try store.remember(.init(id: id, name: name)) }
        catch { end("Could not save the chosen Pendant (\(error))."); return }
        pendant = journal.pendant
        target = id
        connect()
    }

    /// The user's Stop button. A running batch is stopped cleanly and stays resumable.
    func cancel() {
        switch phase {
        case .receiving: stopBatch(reason: "Stopped. Tap Sync now to continue; pages already saved are kept.")
        case .choosing, .finding, .connecting, .checkingStatus:
            automaticCleanupUsed = true
            end("Cancelled.")
        default: break
        }
    }

    func setProtectedDataAvailable(_ available: Bool) {
        guard let library else { return }
        let wasReady = library.state == .ready
        do { try library.setProtectedDataAvailable(available) }
        catch { message = "The archive could not change protection state (\(error))." }
        if available {
            if journalProblem != nil { reloadJournal() }
            if !wasReady && library.state == .ready { library.notifyConsumers() }
        }
        if phase == .idle && (available || wasReady) { refreshSummary() }
    }

    func refreshSummary() {
        if let library { summary = library.summary() }
    }

    func exportArchive(documents: URL = .documentsDirectory) {
        guard phase == .idle, let library else { return }
        do {
            let staging = store.directory.appending(path: "ExportStaging", directoryHint: .isDirectory)
            let extra = ["sync-journal.json": try JSONEncoder.keeper.encode(store.journal)]
            let folder = try library.export(documents: documents, staging: staging, extra: extra)
            exportMessage = "Exported to Files › On My iPhone › Pendant Keeper › Exports › \(folder.lastPathComponent)."
        } catch {
            exportMessage = "Export failed: \(error.localizedDescription)"
        }
    }

    // MARK: Connection flow

    private func begin(_ next: Purpose) {
        purpose = next
        progress = next == .sync ? nil : progress
        let wanted: UUID?
        switch next {
        case .sync: wanted = pendant?.id
        case .cleanup, .freshStatus: wanted = journal.active?.peripheral ?? pendant?.id
        }
        guard let wanted else { startChoosing(); return }
        target = wanted
        phase = .finding
        message = next == .sync ? "Looking for your Pendant…" : "Reconnecting to stop the interrupted download…"
        arm(timing.find) { [weak self] in
            self?.fail("Couldn’t find the Pendant. Keep it close to the iPhone and make sure the Limitless app is closed.")
        }
        radio.find(previous: wanted)
    }

    private func startChoosing() {
        candidates = [:]
        phase = .choosing
        message = "Choose your Pendant. It appears here when this iPhone is already paired with it. Pendant Keeper syncs it right away."
        arm(timing.choose) { [weak self] in self?.end("No Pendant was chosen.") }
        radio.find(previous: nil)
    }

    private func connect() {
        guard let target else { return }
        preflightRequest = nil
        stopStatusRequest = nil
        statusRejection = ""
        phase = .connecting
        message = "Connecting…"
        arm(timing.connect) { [weak self] in self?.fail("The Pendant didn’t finish connecting.") }
        radio.connect(target)
    }

    private func receive(_ event: KeeperRadioEvent) {
        guard phase != .idle else { return }
        do {
            switch event {
            case let .found(id, name):
                if phase == .choosing { candidates[id] = name }
                else if phase == .finding, id == target { connect() }
            case .ready:
                guard phase == .connecting else { return }
                switch purpose {
                case .sync:
                    phase = .checkingStatus
                    message = "Checking the Pendant’s storage and that downloads are off…"
                    arm(timing.status) { [weak self] in
                        guard let self else { return }
                        self.fail("The Pendant didn’t confirm that downloads are off." + self.statusRejection)
                    }
                    preflightRequest = try send(.status)
                case .cleanup:
                    phase = .stoppingInterrupted
                    message = "Stopping the interrupted download…"
                    arm(timing.stop) { [weak self] in self?.fail("The Pendant didn’t confirm that the interrupted download stopped.") }
                    try send(.stopBatch)
                case .freshStatus:
                    phase = .stoppingInterrupted
                    message = "Checking whether downloads are off on this fresh connection…"
                    arm(timing.stop) { [weak self] in self?.fail("The Pendant didn’t confirm that downloads are off.") }
                    stopStatusRequest = try send(.status)
                }
            case let .payload(data):
                switch phase {
                case .checkingStatus: try preflight(data)
                case .receiving: capture(data)
                case .stopping:
                    capture(data)
                    try confirmStop(data)
                case .stoppingInterrupted: try confirmStop(data)
                default: break
                }
            case let .wrote(command):
                if (phase == .stopping || phase == .stoppingInterrupted), command == .stopBatch, stopStatusRequest == nil {
                    stopStatusRequest = try send(.status)
                }
            case .disconnected:
                if phase == .disconnecting {
                    runAfterDisconnect()
                } else {
                    fail("The Pendant disconnected.")
                }
            case let .failed(reason):
                fail(reason)
            }
        } catch {
            fail("Sync stopped: \(error)")
        }
    }

    @discardableResult
    private func send(_ command: KeeperCommand) throws -> UInt32 {
        try radio.write(command)
    }

    private func preflight(_ data: Data) throws {
        let fields = (try? TrialStorageSnapshot.fieldNumbers(in: data)) ?? []
        guard fields.contains(5) else { return }
        guard let request = preflightRequest,
              (try? TrialStorageSnapshot.confirmsBatchStopped(data, requestID: request)) == true else {
            statusRejection = " A matching reply with downloads off is required before a sync can start."
            return
        }
        let snapshot: TrialStorageSnapshot
        do { snapshot = try TrialStorageSnapshot(payload: data) }
        catch { statusRejection = " The storage status could not be read (\(error))."; return }
        preflightRequest = nil
        guard !snapshot.isEmpty, let newest = UInt32(exactly: snapshot.newest) else {
            disconnect(then: { [weak self] in self?.end("The Pendant has no stored pages to sync.") })
            return
        }
        let window = SyncWindow(oldest: snapshot.oldest, newest: newest, session: snapshot.session,
                                freePages: snapshot.freePages, totalPages: snapshot.totalPages)
        guard let target else { throw JournalError.wrongRecorder }
        let record = SyncRecord(id: UUID(), peripheral: target, window: window, started: now(), batchMayBeActive: true)
        // The journal entry is durable before the batch request is written.
        try store.begin(record)
        recoveryNeeded = true
        receivedIndices = []
        stopReason = nil
        progress = Progress(window: window, started: now())
        phase = .receiving
        message = "Downloading \(window.count.formatted()) pages…"
        arm(timing.firstPage) { [weak self] in
            self?.stopBatch(reason: "The Pendant didn’t start sending pages. Tap Sync now to try again.")
        }
        try send(.startBatch)
    }

    private func capture(_ data: Data) {
        guard var current = progress, let library, let device = journal.active?.peripheral else { return }
        let parsed = FlashPage.storageBufferPrefix(in: data)
        guard !parsed.buffers.isEmpty || !parsed.complete else { return }
        let time = now()
        let previousCount = current.received
        if !parsed.complete { current.malformedNotifications += 1 }
        var storageFailure: Error?
        for buffer in parsed.buffers {
            let result: IngestResult
            do { result = try library.ingest(buffer, device: device) }
            catch { storageFailure = error; break }
            if result.changesArchive { archiveChanged = true }
            switch result {
            case .stored: current.newPages += 1
            case .replay: current.replayed += 1
            case .conflict: current.conflicts += 1
            case .unverified: current.unverified += 1
            }
            if let index = result.index {
                if current.window.contains(index) {
                    if case .unverified = result { continue }
                    if receivedIndices.insert(index).inserted {
                        current.received += 1
                        if current.firstPage == nil { current.firstPage = time }
                        current.lastPage = time
                    }
                } else {
                    current.outsideWindow += 1
                }
            }
        }
        progress = current
        if let storageFailure {
            let reason = "The archive couldn’t save pages (\(storageFailure.localizedDescription)). Nothing on the Pendant was removed."
            if phase == .receiving {
                stopBatch(reason: reason)
            } else {
                stopReason = reason
            }
            return
        }
        guard phase == .receiving else { return }
        if current.received == current.window.count {
            stopBatch(reason: nil)
        } else if current.received > previousCount {
            arm(timing.stall) { [weak self] in
                self?.stopBatch(reason: "The Pendant stopped sending pages. Tap Sync now to continue; saved pages are kept.")
            }
        }
    }

    private func stopBatch(reason: String?) {
        guard phase == .receiving else { return }
        stopReason = reason
        stopStatusRequest = nil
        phase = .stopping
        message = "Stopping the download and confirming the Pendant is idle…"
        arm(timing.stop) { [weak self] in self?.fail("The Pendant didn’t confirm that the download stopped.") }
        do { try send(.stopBatch) }
        catch { fail("Could not send the stop command (\(error)).") }
    }

    private func confirmStop(_ data: Data) throws {
        guard let request = stopStatusRequest, let target,
              (try? TrialStorageSnapshot.confirmsBatchStopped(data, requestID: request)) == true,
              let record = journal.active, record.batchMayBeActive else { return }
        try store.clearGate(peripheral: target, requestID: request, fresh: purpose == .freshStatus)
        stopStatusRequest = nil
        recoveryNeeded = false
        if phase == .stopping {
            disconnect(then: { [weak self] in self?.finishSync() })
            return
        }
        // An interrupted batch is now confirmed off. Retire it; its saved pages stay in the archive.
        try store.complete(outcome(for: journal.active ?? record, result: .interrupted,
                                   note: "Stopped on a later connection."))
        lastOutcome = journal.history.last
        if purpose == .cleanup(thenSync: true) {
            disconnect(onTimeout: { [weak self] in
                self?.end("The interrupted download is stopped. Tap Sync now to reconnect.")
            }, then: { [weak self] in
                guard let self else { return }
                self.purpose = .sync
                self.progress = nil
                self.connect()
            })
        } else {
            disconnect(then: { [weak self] in
                self?.end("The interrupted download is stopped. You can sync now.")
            })
        }
    }

    private func finishSync() {
        guard let record = journal.active, let current = progress else {
            end("Sync finished.")
            return
        }
        let missing = max(0, current.window.count - current.received)
        let complete = stopReason == nil && missing == 0
        var result = outcome(for: record, result: complete ? .complete : .incomplete, note: stopReason ?? "")
        result.received = current.received
        result.newPages = current.newPages
        result.replayed = current.replayed
        result.conflicts = current.conflicts
        result.unverified = current.unverified + current.malformedNotifications
        result.outsideWindow = current.outsideWindow
        result.missing = missing
        do { try store.complete(result) }
        catch { end("The sync stopped cleanly but its record could not be saved (\(error))."); return }
        lastOutcome = result
        var text = complete
            ? "Synced. \(current.newPages.formatted()) new pages saved; \(current.replayed.formatted()) were already archived."
            : (stopReason ?? "The sync ended early.") + " \(missing.formatted()) of \(current.window.count.formatted()) pages still to download."
        if current.conflicts > 0 {
            text += " \(current.conflicts) page(s) differed from the archived copy and were kept separately for review."
        }
        end(text)
    }

    private func outcome(for record: SyncRecord, result: SyncOutcome.Result, note: String) -> SyncOutcome {
        SyncOutcome(id: record.id, peripheral: record.peripheral, window: record.window, started: record.started,
                    finished: now(), result: result, note: note)
    }

    private func disconnect(onTimeout: (() -> Void)? = nil, then next: @escaping () -> Void) {
        phase = .disconnecting
        afterDisconnect = next
        arm(timing.disconnect) { [weak self] in
            if let onTimeout { onTimeout() } else { self?.runAfterDisconnect() }
        }
        radio.disconnect()
    }

    private func runAfterDisconnect() {
        guard phase == .disconnecting, let next = afterDisconnect else { return }
        afterDisconnect = nil
        cancelTimer()
        next()
    }

    /// A timeout, radio failure or unexpected disconnect.
    private func fail(_ reason: String) {
        guard phase != .idle else { return }
        if phase == .receiving {
            stopBatch(reason: reason)
            return
        }
        end(reason)
    }

    private func end(_ text: String) {
        cancelTimer()
        let gate = journal.active?.batchMayBeActive == true
        recoveryNeeded = gate
        candidates = [:]
        preflightRequest = nil
        stopStatusRequest = nil
        if gate && !automaticCleanupUsed {
            automaticCleanupUsed = true
            message = text + " Reconnecting to make sure the Pendant stopped sending…"
            disconnect(then: { [weak self] in self?.begin(.cleanup(thenSync: false)) })
            return
        }
        message = gate
            ? text + " The Pendant may still be sending. Tap “Stop interrupted sync” with the Pendant nearby."
            : text
        afterDisconnect = nil
        phase = .idle
        radio.disconnect()
        refreshSummary()
        if archiveChanged {
            archiveChanged = false
            library?.notifyConsumers()
        }
    }

    // MARK: Timers

    private func arm(_ seconds: Double, _ action: @escaping @MainActor () -> Void) {
        timer?.cancel()
        timer = scheduler.after(seconds, action)
    }

    private func cancelTimer() {
        timer?.cancel()
        timer = nil
    }
}
