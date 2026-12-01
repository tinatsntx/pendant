import Combine
import Foundation
import PendantCore

@MainActor
final class TrialSession: ObservableObject {
    enum Phase { case idle, finding, identifying, connecting, clearingBatch, reconnecting, status, authorizeSkip, beforeRecording, record, receiving, stopping, disconnecting, done }
    enum RecoveryState: Equatable { case none, available(UUID, abandoned: Bool), blocked, ownerReview(TrialFiles.OwnerReview) }
    @Published private(set) var phase = Phase.idle
    @Published private(set) var message = TrialSession.idleMessage
    @Published private(set) var names: [UUID: String] = [:]
    @Published private(set) var recovery = RecoveryState.none
    private static let idleMessage = "Pause recording and close Limitless before checking storage."
    private let radio: any TrialRadio
    private let documents: URL
    private let recoveryStore: TrialFiles.RecoveryStore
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
    private(set) var recoveryPeripheral: UUID?
    private var unverifiableWindow = false
    private var cleanupOnly = false
    private var freshStatusOnly = false
    private var preflightRequest: UInt32?
    private var stopStatusRequest: UInt32?
    private var stopReason: String?
    private var count = 0
    private var lastSeenFields = ""
    private var statusRejection = ""
    private var isComplete = false
    private var excluded: Set<UInt32> = []
    private let outsideLimit: Int64 = 32

    var blockedWindow: UUID? { unverifiableWindow && recoveryRecord?.abandoned == false ? recoveryRecord?.window : nil }
    var pendingCleanup: UUID? {
        guard recovery != .blocked || unverifiableWindow, recoveryRecord?.cleanupPending == true else { return nil }
        return recoveryRecord?.window
    }

    init(radio: any TrialRadio = TrialBluetooth(), documents: URL = .documentsDirectory,
         applicationSupport: URL = .applicationSupportDirectory,
         readRecovery: @escaping (URL) throws -> Data = { try Data(contentsOf: $0) },
         recoveryCheckpoint: @escaping (TrialFiles.RecoveryStore.Step) throws -> Void = { _ in },
         sleep: @escaping @Sendable (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }) {
        self.radio = radio
        self.documents = documents
        self.recoveryStore = .init(documents: documents, applicationSupport: applicationSupport,
                                   read: readRecovery, checkpoint: recoveryCheckpoint)
        self.readRecovery = readRecovery
        self.sleep = sleep
        reloadRecovery()
        radio.event = { [weak self] in self?.receive($0) }
    }

    func reloadRecovery() {
        guard phase == .idle else { return }
        recoveryRecord = nil
        window = nil
        recoveryPeripheral = nil
        unverifiableWindow = false
        do {
            let journal = try recoveryStore.load()
            if let review = journal.ownerReview {
                recovery = .ownerReview(review)
                message = "Needs owner review. New batches are blocked. Abandon the conflicting recovery records to proceed to batch cleanup."
                return
            }
            recoveryRecord = journal.active
            if let record = recoveryRecord {
                if record.abandoned {
                    recoveryPeripheral = record.peripheral
                    recovery = .available(record.window, abandoned: true)
                    message = "The saved window was abandoned. New batches are blocked until this Pendant reports downloads are off in response to a fresh status request."
                    return
                }
                var path: URL?
                var data: Data?
                do {
                    let location = try TrialFiles.reportURL(for: record.window, in: documents)
                    path = location
                    let bytes = try readRecovery(location)
                    data = bytes
                    let prior = try PreviousWindow(id: record.window, data: bytes)
                    guard record.peripheral == nil || record.peripheral == prior.peripheral else { throw CoreError.invalidScope }
                    window = prior
                    recoveryPeripheral = prior.peripheral
                } catch {
                    guard try error is DecodingError || error as? CoreError == .invalidScope || error as? CoreError == .conflict ||
                        path.map({ try TrialFiles.missing($0, after: error) }) == true else { throw error }
                    unverifiableWindow = true
                    recoveryPeripheral = record.peripheral ?? data.flatMap { PreviousWindow.recorder(in: $0, for: record.window) }
                    recovery = .blocked
                    message = "The saved report cannot verify the recording window. You can abandon it."
                    if record.cleanupPending { message += " New batches are blocked until the saved Pendant reports downloads are off." }
                    return
                }
                recovery = .available(record.window, abandoned: false)
                message = "Resume the saved recording window or choose to abandon it."
                if record.cleanupPending { message += " New batches are blocked until this Pendant reports downloads are off." }
            } else {
                recovery = .none
                message = Self.idleMessage
            }
        } catch {
            recovery = .blocked
            if error is DecodingError || error as? CoreError == .invalidScope {
                message = "The saved recovery record is invalid. New batches are blocked."
            } else {
                message = "The saved recovery record could not be read. Unlock the iPhone and retry recovery. New batches are blocked."
            }
        }
    }

    private func saveRecovery(_ next: TrialFiles.Recovery?, event: TrialFiles.RecoveryEvent? = nil) throws {
        try recoveryStore.save(next, replacing: recoveryRecord, event: event)
        recoveryRecord = next
    }

    func abandon(_ id: UUID) {
        guard phase == .idle else { return }
        reloadRecovery()
        guard var record = recoveryRecord, record.window == id, !record.abandoned,
              recovery != .blocked || unverifiableWindow else { return }
        do {
            record.abandoned = true
            record.peripheral = recoveryPeripheral ?? record.peripheral
            try saveRecovery(record.cleanupPending ? record : nil,
                             event: .init(action: .abandoned, window: id, peripheral: record.peripheral))
            reloadRecovery()
            if !record.cleanupPending { message = "The saved recording window was abandoned. Its archives are still on this iPhone." }
        } catch { message = "Could not save the decision to abandon this window. Retry recovery." }
    }

    func abandon(_ review: TrialFiles.OwnerReview) {
        guard phase == .idle else { return }
        do { try recoveryStore.abandon(review) }
        catch {
            reloadRecovery()
            message = "Could not save the decision to abandon these records. " + message
            return
        }
        reloadRecovery()
    }

    func findRecoveryRecorder() {
        guard phase == .idle else { return }
        reloadRecovery()
        guard pendingCleanup != nil, recoveryPeripheral == nil else { return }
        phase = .identifying
        message = "Identify the same Pendant used for the saved window."
        timeout(90)
        radio.find(previous: nil)
    }

    func recoverRecorder(_ id: UUID) {
        guard phase == .identifying, names[id] != nil, var record = recoveryRecord else { return }
        do {
            record.peripheral = id
            try saveRecovery(record, event: .init(action: .recoveredRecorder, window: record.window, peripheral: id))
            cancelDeadline()
            phase = .idle
            names = [:]
            radio.disconnect()
            reloadRecovery()
        } catch { message = "Could not save the recorder identity. Retry while the iPhone is unlocked." }
    }

    func retryBatchCleanup(freshStatusOnly: Bool = false) {
        guard phase == .idle else { return }
        reloadRecovery()
        guard let id = pendingCleanup, let peripheral = recoveryPeripheral else { return }
        do {
            files = try TrialFiles(id: report.trial, documents: documents)
            report.resumedFrom = id
            selected = peripheral
            report.peripheral = peripheral.uuidString
            cleanupOnly = true
            self.freshStatusOnly = freshStatusOnly
            try status(.finding, freshStatusOnly ? "Opening a fresh connection to check if downloads are off."
                       : "Reconnecting to the saved Pendant to stop the prior batch.")
            timeout(30)
            radio.find(previous: peripheral)
        } catch { finish("Could not prepare batch cleanup (\(error)).") }
    }

    func confirmRecorderIdle(window id: UUID, peripheral: UUID) {
        guard phase == .idle else { return }
        reloadRecovery()
        guard pendingCleanup == id, recoveryPeripheral == peripheral else { return }
        do {
            try saveRecovery(recoveryRecord, event: .init(action: .operatorObservedIdle, window: id, peripheral: peripheral))
            message = "Idle observation saved. You can abandon the window. New batches are blocked until this Pendant reports downloads are off in response to a fresh status request."
        } catch { message = "Could not save the idle observation. New batches are blocked until the Pendant confirms its status." }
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

    func resumeIfRequested(_ value: String? = ProcessInfo.processInfo.environment["PENDANT_RESUME_TRIAL"]) {
        guard phase == .idle, let value,
              let id = UUID(uuidString: value) else { return }
        resume(id)
    }

    func resume(_ id: UUID) {
        guard phase == .idle else { return }
        reloadRecovery()
        guard recovery == .available(id, abandoned: false), let prior = window else {
            message = "Resume requires an active original window with a verifiable report. " + message
            return
        }
        do {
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
        guard phase == .finding, names[id] != nil, report.resumedFrom == nil else { return }
        selected = id
        report.peripheral = id.uuidString
        connect()
    }

    private func connect() {
        guard let selected else { return }
        count = 0
        lastSeenFields = ""
        statusRejection = ""
        preflightRequest = nil
        stopStatusRequest = nil
        do {
            let purpose = cleanupOnly ? "batch cleanup." : (pass == 0 ? "the storage baseline." : "download \(pass).")
            try status(.connecting, "Connecting for " + purpose)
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
    private func send(_ command: TrialCommand, confirmedIdleBy requestID: UInt32? = nil) throws -> UInt32 {
        // Log all attempted command writes, even if CoreBluetooth rejects the operation.
        report.commands.append("\(Date().ISO8601Format()) pass \(pass) \(command.rawValue)")
        try files?.save(report)
        if command == .startBatch {
            guard let requestID, requestID == preflightRequest, let selected,
                  var record = recoveryRecord, !record.abandoned, !record.cleanupPending,
                  record.peripheral == nil || record.peripheral == selected else { throw CoreError.conflict }
            preflightRequest = nil
            record.peripheral = selected
            record.cleanupPending = true
            try saveRecovery(record)
        }
        return try radio.write(command)
    }

    private func receive(_ event: TrialBluetooth.Event) {
        guard phase != .done, phase != .idle else { return }
        do {
            switch event {
            case let .found(id, name):
                if phase == .identifying {
                    names[id] = name
                } else if phase == .finding {
                    if report.resumedFrom != nil, selected == id { connect() }
                    else if report.resumedFrom == nil { names[id] = name }
                }
            case .ready:
                guard phase == .connecting else { return }
                if recoveryRecord?.cleanupPending == true {
                    if freshStatusOnly {
                        try status(.clearingBatch, "Checking download mode on this fresh connection.")
                        timeout(10)
                        stopStatusRequest = try send(.status)
                        return
                    }
                    try status(.clearingBatch, "Stopping the interrupted batch and checking the recorder status.")
                    timeout(10)
                    try send(.stopBatch)
                    return
                }
                try status(.status, "Checking the Pendant’s page range and whether downloads are off.")
                timeout(15)
                preflightRequest = try send(.status)
            case let .payload(data):
                count += 1
                if phase == .status {
                    let fields = try TrialStorageSnapshot.fieldNumbers(in: data)
                    lastSeenFields = fields.map(String.init).joined(separator: ",")
                    guard fields.contains(5) else { return }
                    guard let request = preflightRequest,
                          (try? TrialStorageSnapshot.confirmsBatchStopped(data, requestID: request)) == true else {
                        statusRejection = Self.idleReplyRequired
                        return
                    }
                    let snapshot: TrialStorageSnapshot
                    do { snapshot = try TrialStorageSnapshot(payload: data) }
                    catch { statusRejection = " Storage message \(lastSeenFields) could not be interpreted (\(error))."; return }
                    try accept(snapshot, confirmedIdleBy: request)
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
        guard let request = stopStatusRequest, let selected,
              (try? TrialStorageSnapshot.confirmsBatchStopped(payload, requestID: request)) == true,
              let record = recoveryRecord, record.cleanupPending else { return }
        let evidence: TrialFiles.RecoveryAction = freshStatusOnly ? .correlatedFreshStatus : .correlatedStopStatus
        guard record.peripheral == nil || record.peripheral == selected else { throw CoreError.conflict }
        var stopped = record
        stopped.peripheral = selected
        stopped.cleanupPending = false
        try saveRecovery(stopped.abandoned ? nil : stopped,
                         event: .init(action: evidence, window: record.window, peripheral: selected, requestID: request))
        stopStatusRequest = nil
        if record.abandoned {
            finish("The prior batch stopped. The abandoned window’s archives are still on this iPhone.")
            return
        }
        if cleanupOnly {
            finish("The prior batch stopped.")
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

    private func accept(_ current: TrialStorageSnapshot, confirmedIdleBy requestID: UInt32) throws {
        guard let files, let selected else { throw CoreError.storageFailure }
        report.snapshots.append(current)
        if pass == 0 {
            guard current.isEmpty || current.newest - Int64(current.oldest) < outsideLimit else {
                abort("Baseline contains pages \(current.oldest)–\(current.newest). Stopped before recording or downloading."); return
            }
            try status(.beforeRecording, "Baseline checked. Disconnecting for offline recording.")
            try saveRecovery(.init(window: report.trial, cleanupPending: false, peripheral: selected))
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
        try send(.startBatch, confirmedIdleBy: requestID)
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
            text += " New batches are blocked until this Pendant reports downloads are off in response to a fresh status request."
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
            let waitingForIdle = self.phase == .status && self.statusRejection.isEmpty ? Self.idleReplyRequired : ""
            self.abort("Timed out. Received \(self.count) messages on this connection. Last fields [\(self.lastSeenFields)]." + self.statusRejection + waitingForIdle)
        }
    }

    private static let idleReplyRequired = " This step requires a fresh, matching reply from this Pendant with downloads off."

    private func cancelDeadline() {
        deadlineGeneration += 1
        deadline?.cancel()
        deadline = nil
    }
}
