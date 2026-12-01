import Combine
import Foundation
import PendantCore

@MainActor
final class TrialSession: ObservableObject {
    enum Phase { case idle, finding, connecting, clearingBatch, reconnecting, status, authorizeSkip, beforeRecording, record, receiving, stopping, disconnecting, done }
    enum RecoveryState: Equatable { case none, available(UUID, abandoned: Bool), blocked }
    @Published private(set) var phase = Phase.idle
    @Published private(set) var message = TrialSession.idleMessage
    @Published private(set) var names: [UUID: String] = [:]
    @Published private(set) var recovery = RecoveryState.none
    private static let idleMessage = "Pause recording and close Limitless before checking storage."
    private let radio: any TrialRadio
    private let documents: URL
    private let readRecovery: (URL) throws -> Data
    private let sleep: @Sendable (UInt64) async throws -> Void
    private var report = TrialReport()
    private var files: TrialFiles?
    private var selected: UUID?
    private var pass = 0
    private(set) var deadline: Task<Void, Never>?
    private var deadlineGeneration = 0
    private var recoveryRecord: TrialFiles.Recovery?
    private var window: PreviousWindow?
    private var stopStatusRequest: UInt32?
    private var stopReason: String?
    private var count = 0
    private var lastSeenFields = ""
    private var statusRejection = ""
    private var isComplete = false
    private var excluded: Set<UInt32> = []
    private let outsideLimit: Int64 = 32

    init(radio: any TrialRadio = TrialBluetooth(), documents: URL = .documentsDirectory,
         readRecovery: @escaping (URL) throws -> Data = { try Data(contentsOf: $0) },
         sleep: @escaping @Sendable (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }) {
        self.radio = radio
        self.documents = documents
        self.readRecovery = readRecovery
        self.sleep = sleep
        reloadRecovery()
        radio.event = { [weak self] in self?.receive($0) }
    }

    func reloadRecovery() {
        guard phase == .idle else { return }
        do {
            recoveryRecord = try TrialFiles.loadRecovery(in: documents, read: readRecovery)
            if let record = recoveryRecord {
                window = try PreviousWindow(id: record.window, documents: documents, fromRecovery: true, read: readRecovery)
                recovery = .available(record.window, abandoned: record.abandoned)
                message = record.abandoned ? "The saved window was abandoned. The prior batch still needs cleanup."
                    : "Resume the saved recording window or choose to abandon it."
            } else {
                window = nil
                recovery = .none
                message = Self.idleMessage
            }
        } catch {
            window = nil
            recovery = .blocked
            if error is DecodingError || error as? CoreError == .invalidScope {
                message = "The saved recovery record is invalid. New batches are blocked."
            } else {
                message = "The saved recovery record could not be read. Unlock the iPhone and retry recovery. New batches are blocked."
            }
        }
    }

    private func saveRecovery(_ next: TrialFiles.Recovery?) throws {
        try TrialFiles.saveRecovery(next, replacing: recoveryRecord, in: documents)
        recoveryRecord = next
    }

    func abandon(_ id: UUID) {
        guard phase == .idle else { return }
        reloadRecovery()
        guard case .available(_, abandoned: false) = recovery, var record = recoveryRecord, record.window == id else { return }
        do {
            record.abandoned = true
            try saveRecovery(record.cleanupPending ? record : nil)
            reloadRecovery()
            if !record.cleanupPending { message = "The saved recording window was abandoned. Its archives are still on this iPhone." }
        } catch { message = "Could not save the decision to abandon this window. Retry recovery." }
    }

    func find() {
        guard phase == .idle else { return }
        reloadRecovery()
        guard recovery == .none else { return }
        do {
            files = try TrialFiles(id: report.trial, documents: documents)
            try status(.finding, "Choose your Pendant.")
            radio.find(previous: nil)
            timeout(90)
        } catch { finish("Could not prepare trial files: \(error)") }
    }

    func resumeIfRequested() {
        guard phase == .idle, let value = ProcessInfo.processInfo.environment["PENDANT_RESUME_TRIAL"],
              let id = UUID(uuidString: value) else { return }
        resume(id)
    }

    func resume(_ id: UUID) {
        guard phase == .idle else { return }
        reloadRecovery()
        guard recovery != .blocked, recoveryRecord == nil || recoveryRecord?.window == id else { return }
        do {
            let prior = try window ?? PreviousWindow(id: id, documents: documents, read: readRecovery)
            if recoveryRecord == nil { try saveRecovery(.init(window: id, cleanupPending: prior.interrupted)) }
            files = try TrialFiles(id: report.trial, documents: documents)
            report.resumedFrom = id
            report.snapshots = Array(prior.snapshots.prefix(2))
            report.expected = prior.expected
            let lower = prior.snapshots[1].oldest
            if let first = prior.expected.first, lower < first { excluded = Set(lower..<first) }
            selected = prior.peripheral
            report.peripheral = prior.peripheral.uuidString
            pass = 1
            try status(.finding, "Reconnecting to the same Pendant for the saved recording window.")
            timeout(30)
            radio.find(previous: prior.peripheral)
        } catch { finish("Could not resume the saved test window (\(error)).") }
    }

    func choose(_ id: UUID) {
        guard phase == .finding, names[id] != nil else { return }
        selected = id
        report.peripheral = id.uuidString
        connect()
    }

    private func connect() {
        guard let selected else { return }
        count = 0
        lastSeenFields = ""
        statusRejection = ""
        do {
            try status(.connecting, "Connecting for " + (pass == 0 ? "the storage baseline." : "download \(pass)."))
            timeout(25)
            radio.connect(selected)
        } catch { abort("Could not prepare the connection: \(error)") }
    }

    func allowBaselineTransit() {
        guard phase == .authorizeSkip, let baseline = report.snapshots.first, !baseline.isEmpty,
              baseline.newest - Int64(baseline.oldest) < outsideLimit else { return }
        excluded = Set(baseline.oldest...UInt32(baseline.newest))
        do {
            try status(.record, "Ready to record")
            timeout(300)
        } catch { abort("Could not save baseline selection.") }
    }

    func recorded() {
        guard phase == .record else { return }
        pass = 1
        connect()
    }

    private func status(_ next: Phase, _ text: String) throws {
        phase = next
        message = text
        report.result = text
        try files?.save(report)
    }
    @discardableResult
    private func send(_ command: TrialCommand) throws -> UInt32 {
        // Log all attempted command writes, even if CoreBluetooth rejects the operation.
        report.commands.append("\(Date().ISO8601Format()) pass \(pass) \(command.rawValue)")
        try files?.save(report)
        if command == .startBatch {
            guard var record = recoveryRecord, !record.abandoned, !record.cleanupPending else { throw CoreError.conflict }
            record.cleanupPending = true
            try saveRecovery(record)
        }
        return try radio.write(command)
    }

    private func receive(_ event: TrialBluetooth.Event) {
        guard phase != .done else { return }
        do {
            switch event {
            case let .found(id, name):
                if phase == .finding {
                    if report.resumedFrom != nil, selected == id { connect() }
                    else { names[id] = name }
                }
            case .ready:
                guard phase == .connecting else { return }
                if recoveryRecord?.cleanupPending == true {
                    try status(.clearingBatch, "Stopping the interrupted batch before reconnecting.")
                    timeout(10)
                    try send(.stopBatch)
                    return
                }
                try status(.status, "Reading the Pendant’s flash-page range.")
                timeout(15)
                try send(.status)
            case let .payload(data):
                count += 1
                if phase == .status {
                    let fields = try TrialStorageSnapshot.fieldNumbers(in: data)
                    lastSeenFields = fields.map(String.init).joined(separator: ",")
                    guard fields.contains(4) || fields.contains(5) else { return }
                    let snapshot: TrialStorageSnapshot
                    do { snapshot = try TrialStorageSnapshot(payload: data) }
                    catch { statusRejection = " Storage message \(lastSeenFields) could not be interpreted (\(error))."; return }
                    try accept(snapshot)
                } else if phase == .receiving || phase == .stopping {
                    try captureNotification(data)
                    if phase == .stopping { try confirmStop(from: data) }
                } else if phase == .clearingBatch {
                    try confirmStop(from: data)
                }
            case .wrote(let command):
                if (phase == .clearingBatch || phase == .stopping) && command == .stopBatch && stopStatusRequest == nil {
                    stopStatusRequest = try send(.status)
                }
            case .disconnected:
                if phase == .reconnecting {
                    connect()
                } else if phase == .beforeRecording {
                    if let baseline = report.snapshots.first, !baseline.isEmpty {
                        try status(.authorizeSkip, "Existing pages \(baseline.oldest)–\(baseline.newest) will be discarded in memory. Both downloads will save only pages from the test window.")
                    } else { try status(.record, "Ready to record") }
                    timeout(300)
                } else if phase == .disconnecting {
                    cancelDeadline()
                    let marks = try files?.finish(allowIncomplete: stopReason != nil) ?? []
                    if pass == 1 { report.first = marks } else { report.second = marks }
                    if let stopReason { finish(stopReason); return }
                    guard isComplete, marks.map(\.index) == report.expected else { throw CoreError.conflict }
                    if pass == 1 {
                        pass = 2
                        connect()
                    } else {
                        let result = try TrialFiles.compare(first: report.first, second: report.second, expected: report.expected)
                        report.flashHashesMatch = result.flash
                        report.bufferHashesMatch = result.buffer
                        finish("Compared \(marks.count) pages. Flash bytes \(result.flash ? "match" : "differ"). Complete storage buffers \(result.buffer ? "match" : "differ").",
                               completed: result.flash && result.buffer)
                    }
                } else { abort("Pendant disconnected before the trial finished.") }
            case .failed(let reason): abort(reason)
            }
        } catch { abort("Trial stopped: \(error)") }
    }

    private func captureNotification(_ payload: Data) throws {
        guard let files else { throw CoreError.storageFailure }
        let parsed = FlashPage.storageBufferPrefix(in: payload)
        let expected = Set(report.expected)
        var errors: [TrialPageError] = []
        for bytes in parsed.buffers {
            do {
                switch try files.capture(bytes, expected: expected, excluded: excluded) {
                case .discarded(let index):
                    if !report.discardedBaseline[pass - 1].contains(index) {
                        report.discardedBaseline[pass - 1].append(index)
                    }
                case .stored(let complete): isComplete = complete
                }
            } catch {
                let index = (try? FlashPage.trialIndex(of: bytes))
                    ?? FlashPage.trialIndexCandidates(of: bytes).first(where: expected.contains)
                errors.append(.init(index: index, reason: String(describing: error)))
            }
        }
        if !parsed.complete { errors.append(.init(index: nil, reason: "Malformed notification")) }
        if !errors.isEmpty {
            report.pageErrors[pass - 1].append(contentsOf: errors)
            if stopReason == nil {
                stopReason = "Download \(pass) failed to verify \(errors.count) page envelope(s) in a notification. See the trial report."
            }
        }
        if phase == .receiving && (isComplete || stopReason != nil) { try stopBatch() }
    }

    private func confirmStop(from payload: Data) throws {
        guard let request = stopStatusRequest,
              (try? TrialStorageSnapshot.confirmsBatchStopped(payload, requestID: request)) == true,
              var record = recoveryRecord, record.cleanupPending else { return }
        stopStatusRequest = nil
        record.cleanupPending = false
        try saveRecovery(record.abandoned ? nil : record)
        if record.abandoned {
            finish("The prior batch stopped. The abandoned window’s archives are still on this iPhone.")
            return
        }
        if phase == .clearingBatch {
            try status(.reconnecting, "Reconnecting to download the saved recording window.")
        } else {
            try status(.disconnecting, "Closing download \(pass).")
        }
        timeout(10)
        radio.disconnect()
    }

    private func accept(_ current: TrialStorageSnapshot) throws {
        guard let files, let selected else { throw CoreError.storageFailure }
        report.snapshots.append(current)
        if pass == 0 {
            guard current.isEmpty || current.newest - Int64(current.oldest) < outsideLimit else {
                abort("Baseline contains pages \(current.oldest)–\(current.newest). Stopped before recording or downloading."); return
            }
            try status(.beforeRecording, "Baseline checked. Disconnecting for offline recording.")
            timeout(10)
            radio.disconnect()
            return
        }
        guard let baseline = report.snapshots.first, current.totalPages == baseline.totalPages, !current.isEmpty else {
            abort("Download \(pass) preflight found no comparable stored page range."); return
        }
        if !baseline.isEmpty && (excluded.isEmpty || current.oldest != baseline.oldest) {
            abort("The historical page range changed. Stopped before requesting the batch."); return
        }
        let lower = baseline.isEmpty ? Int64(baseline.oldest) : baseline.newest + 1
        guard lower <= current.newest else {
            abort("The Pendant has no newly sealed pages after the baseline."); return
        }
        if pass == 1 && report.expected.isEmpty {
            guard current.oldest == baseline.oldest else {
                abort("The oldest page changed from \(baseline.oldest) to \(current.oldest) before the recording window was defined."); return
            }
            guard current.newest - lower < 256 else {
                abort("The device reported more than 256 new pages."); return
            }
            report.expected = Array(UInt32(lower)...UInt32(current.newest))
            try files.save(report)
            try saveRecovery(.init(window: report.trial, cleanupPending: false))
        } else {
            guard let first = report.expected.first, let last = report.expected.last,
                  first >= current.oldest, Int64(last) <= current.newest else {
                abort("The Pendant no longer reports the complete saved recording window."); return
            }
            let added = current.newest - Int64(last)
            let historical = Int64(first) - Int64(current.oldest)
            guard historical + added <= outsideLimit else {
                abort("More than \(outsideLimit) pages outside the test window would be received."); return
            }
            if added > 0 { excluded.formUnion((last + 1)...UInt32(current.newest)) }
        }
        try files.start(pass: pass, device: selected)
        isComplete = false
        try status(.receiving, "Downloading \(report.expected.count) test-window pages, pass \(pass) of 2.")
        timeout(80)
        try send(.startBatch)
    }

    private func stopBatch() throws {
        stopStatusRequest = nil
        try status(.stopping, "Stopping the batch and closing this connection.")
        timeout(8)
        try send(.stopBatch)
    }
    func abort(_ reason: String) {
        guard phase != .done else { return }
        if recoveryRecord?.cleanupPending == true, phase == .receiving {
            stopReason = reason
            do { try stopBatch(); return } catch { }
        }
        finish(stopReason ?? reason)
    }

    private func finish(_ result: String, completed: Bool = false) {
        guard phase != .done else { return }
        phase = .done
        cancelDeadline()
        radio.disconnect()
        var text = result
        if pass > 0, let files {
            do {
                let partial = try files.finish(allowIncomplete: !completed)
                if !partial.isEmpty {
                    if pass == 1 { report.first = partial } else { report.second = partial }
                }
            } catch { text += " Archive verification failed (\(error))." }
        }
        if recoveryRecord?.cleanupPending == true {
            text += " Batch-stop confirmation unavailable."
        }
        if !completed && recoveryRecord != nil { text += " Relaunch to recover the saved window." }
        if completed { report.finished = Date() }
        report.result = text
        message = text
        do {
            try files?.save(report)
            if completed {
                guard recoveryRecord?.cleanupPending == false else { throw CoreError.conflict }
                try saveRecovery(nil)
            }
        } catch { message += " Could not finish saving the trial state." }
    }
    private func timeout(_ seconds: UInt64) {
        cancelDeadline()
        let generation = deadlineGeneration
        deadline = Task { [weak self, sleep] in
            do { try await sleep(seconds * 1_000_000_000) } catch { return }
            guard !Task.isCancelled, let self, self.deadlineGeneration == generation else { return }
            self.abort("Timed out. Received \(self.count) messages on this connection. Last fields [\(self.lastSeenFields)]." + self.statusRejection)
        }
    }

    private func cancelDeadline() {
        deadlineGeneration += 1
        deadline?.cancel()
        deadline = nil
    }
}
