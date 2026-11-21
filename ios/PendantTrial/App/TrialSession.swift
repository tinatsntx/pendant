import Foundation
import PendantCore

@MainActor
final class TrialSession: ObservableObject {
    enum Phase { case idle, finding, connecting, clearingBatch, reconnecting, status, authorizeSkip, beforeRecording, record, receiving, stopping, disconnecting, done }
    @Published private(set) var phase = Phase.idle
    @Published private(set) var message = "Pause recording and close Limitless before checking storage."
    @Published private(set) var names: [UUID: String] = [:]
    private let radio: any TrialRadio
    private var report = TrialReport()
    private var files: TrialFiles?
    private var selected: UUID?
    private var pass = 0
    private var deadline: Task<Void, Never>?
    private var batchActive = false
    private var shouldStopPriorBatch = false
    let interruptedID: UUID?
    private var stopReason: String?
    private var count = 0
    private var lastSeenFields = ""
    private var statusRejection = ""
    private var isComplete = false
    private var excluded: Set<UInt32> = []
    private let outsideLimit: Int64 = 32

    init(radio: any TrialRadio = TrialBluetooth()) {
        self.radio = radio
        if let id = TrialFiles.activeBatch, let prior = try? PreviousWindow(id: id), prior.interrupted {
            interruptedID = id
        } else { interruptedID = nil }
        radio.event = { [weak self] in self?.receive($0) }
    }

    func find() {
        guard phase == .idle, interruptedID == nil else { return }
        do {
            files = try TrialFiles(id: report.trial)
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
        guard phase == .idle, interruptedID == nil || interruptedID == id else { return }
        do {
            let prior = try PreviousWindow(id: id)
            shouldStopPriorBatch = prior.interrupted
            files = try TrialFiles(id: report.trial)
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
    private func send(_ command: TrialCommand) throws {
        // Log all attempted command writes, even if CoreBluetooth rejects the operation.
        report.commands.append("\(Date().ISO8601Format()) pass \(pass) \(command.rawValue)")
        try files?.save(report)
        if command == .startBatch {
            try TrialFiles.markBatch(report.trial)
            batchActive = true
        }
        try radio.write(command)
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
                if shouldStopPriorBatch {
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
                } else if phase == .receiving {
                    for bytes in try FlashPage.storageBuffers(in: data) {
                        guard let files else { throw CoreError.storageFailure }
                        switch try files.capture(bytes, expected: Set(report.expected), excluded: excluded) {
                        case .discarded(let index):
                            if !report.discardedBaseline[pass - 1].contains(index) {
                                report.discardedBaseline[pass - 1].append(index)
                            }
                        case .stored(let complete): isComplete = complete
                        }
                    }
                    if isComplete { try stopBatch() }
                }
            case .wrote(let command):
                if phase == .clearingBatch && command == .stopBatch {
                    shouldStopPriorBatch = false
                    try status(.reconnecting, "Reconnecting to download the saved recording window.")
                    timeout(10)
                    radio.disconnect()
                } else if phase == .stopping && command == .stopBatch {
                    batchActive = false
                    try status(.disconnecting, "Closing download \(pass).")
                    timeout(10)
                    radio.disconnect()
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
                    deadline?.cancel()
                    let marks = try files?.finish() ?? []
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
                        finish("Compared \(marks.count) pages. Flash bytes \(result.flash ? "match" : "differ"). Complete storage buffers \(result.buffer ? "match" : "differ").")
                    }
                } else { abort("Pendant disconnected before the trial finished.") }
            case .failed(let reason): abort(reason)
            }
        } catch { abort("Trial stopped: \(error)") }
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
        let lower = baseline.isEmpty ? Int64(current.oldest) : baseline.newest + 1
        guard lower <= current.newest else {
            abort("The Pendant has no newly sealed pages after the baseline."); return
        }
        if pass == 1 && report.expected.isEmpty {
            guard current.newest - lower < 256 else {
                abort("The device reported more than 256 new pages."); return
            }
            report.expected = Array(UInt32(lower)...UInt32(current.newest))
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
        try status(.stopping, "Stopping the batch and closing this connection.")
        timeout(8)
        try send(.stopBatch)
    }
    func abort(_ reason: String) {
        guard phase != .done else { return }
        if batchActive, phase != .stopping, phase != .disconnecting {
            stopReason = reason
            do { try stopBatch(); return } catch { }
        }
        finish(stopReason ?? reason)
    }

    private func finish(_ result: String) {
        guard phase != .done else { return }
        phase = .done
        deadline?.cancel()
        radio.disconnect()
        var text = result
        if pass > 0, let files {
            do {
                let partial = try files.finish()
                if !partial.isEmpty {
                    if pass == 1 { report.first = partial } else { report.second = partial }
                }
            } catch { text += " Archive verification failed (\(error))." }
        }
        if batchActive {
            text += " Batch-stop confirmation unavailable. Relaunch to resume the saved window."
        } else {
            report.finished = Date()
        }
        report.result = text
        message = text
        do {
            try files?.save(report)
            if !batchActive {
                try TrialFiles.clearBatch(report.trial)
                if let prior = report.resumedFrom, !shouldStopPriorBatch {
                    try TrialFiles.clearBatch(prior)
                }
            }
        } catch { message += " Could not finish saving the trial state." }
    }
    private func timeout(_ seconds: UInt64) {
        deadline?.cancel()
        deadline = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: seconds * 1_000_000_000) } catch { return }
            guard let self else { return }
            self.abort("Timed out. Received \(self.count) messages on this connection. Last fields [\(self.lastSeenFields)]." + self.statusRejection)
        }
    }
}
