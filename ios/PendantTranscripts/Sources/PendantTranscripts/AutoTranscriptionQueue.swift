import Foundation

public struct RecordingRevision: Codable, Equatable, Sendable {
    public let start: Date
    public let duration: TimeInterval
    public let revision: String

    public init(start: Date, duration: TimeInterval, revision: String) {
        self.start = start
        self.duration = duration
        self.revision = revision
    }
}

public struct TranscriptionRecording: Sendable {
    public let id: String
    public let source: RecordingRevision
    let inICloudDrive: Bool
    let wallClockAt: (@Sendable (TimeInterval) -> Date)?

    public init(id: String, start: Date, duration: TimeInterval, revision: String, inICloudDrive: Bool = false,
                wallClockAt: (@Sendable (TimeInterval) -> Date)? = nil) {
        self.id = id
        self.inICloudDrive = inICloudDrive
        self.source = RecordingRevision(start: start, duration: duration, revision: revision)
        self.wallClockAt = wallClockAt
    }
}

public struct AutoTranscriptionStatus: Codable, Equatable, Sendable {
    public internal(set) var queuedCount = 0
    public internal(set) var lastRun: Date?
    public internal(set) var engineUnavailableReason: String?
    public internal(set) var lastFailure: String?
}

public enum TranscriptionWorkError: Error { case deadlineReached, alreadyRunning }

/// Cancel active export, recognition or summary work when the budget expires. The task
/// group joins its children, including any synchronous atomic commit already in progress.
public func withTranscriptionDeadline<T: Sendable>(
    _ deadline: Date, operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try Task.checkCancellation()
    let remaining = deadline.timeIntervalSinceNow
    guard remaining > 0 else { throw TranscriptionWorkError.deadlineReached }
    return try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask(operation: operation)
        group.addTask {
            try await Task.sleep(for: .seconds(remaining))
            throw TranscriptionWorkError.deadlineReached
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}

public actor AutoTranscriptionQueue {
    private let store: TranscriptStore
    private let transcriber: any Transcriber
    private let unavailableReason: @Sendable () async throws -> String?
    private var running = false

    public init(store: TranscriptStore, transcriber: any Transcriber,
                unavailableReason: @escaping @Sendable () async throws -> String?) {
        self.store = store
        self.transcriber = transcriber
        self.unavailableReason = unavailableReason
    }

    /// Each entry describes one distinct recording in the same immutable index snapshot.
    public func pending(in recordings: [TranscriptionRecording]) async throws -> [TranscriptionRecording] {
        let saved = try await store.indexedRevisions()
        return recordings.filter { !$0.inICloudDrive && saved[$0.id] != $0.source }
            .sorted { ($0.source.start, $0.id) < ($1.source.start, $1.id) }
    }

    /// Refresh the displayed backlog after a sync, without starting recognition.
    @discardableResult
    public func refresh(_ recordings: [TranscriptionRecording]) async throws -> Int {
        let count = try await pending(in: recordings).count
        if !running { try await store.updateQueuedCount(count) }
        return count
    }

    public func needsCharging() async throws -> Bool {
        if try await store.autoTranscriptionStatus().queuedCount > 0 { return true }
        return try await !store.daysNeedingSummary().isEmpty
    }

    public func run(_ recordings: [TranscriptionRecording], deadline: Date,
                    exportWAV: @escaping @Sendable (String) async throws -> URL) async throws {
        guard !running else { throw TranscriptionWorkError.alreadyRunning }
        running = true
        defer { running = false }
        try await withTranscriptionDeadline(deadline) {
            try await self.process(recordings, exportWAV: exportWAV)
        }
    }

    private func process(_ recordings: [TranscriptionRecording],
                         exportWAV: @Sendable (String) async throws -> URL) async throws {
        let work = try await pending(in: recordings)
        var status = AutoTranscriptionStatus()
        status.queuedCount = work.count
        status.lastRun = Date()
        try await store.saveStatus(status)
        guard !work.isEmpty else { return }
        if let reason = try await unavailableReason() {
            status.engineUnavailableReason = reason
            try await store.saveStatus(status)
            return
        }

        for recording in work {
            try Task.checkCancellation()
            let previous = try await store.transcript(for: recording.id)
            if previous?.sourceRevision == recording.source {
                status.queuedCount -= 1
                try await store.saveStatus(status)
                continue
            }
            let result: TranscriptionResult
            do {
                let url = try await exportWAV(recording.id)
                try Task.checkCancellation()
                result = try await transcriber.transcribe(audioURL: url, recordingID: recording.id,
                                                          recordingStart: recording.source.start) { _ in }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                status.lastFailure = "\(recording.id): \(error.localizedDescription)"
                try await store.saveStatus(status)
                continue
            }
            try Task.checkCancellation()
            switch result {
            case .transcribed(let transcript):
                guard transcript.recordingID == recording.id, transcript.recordingStart == recording.source.start else {
                    throw CocoaError(.coderInvalidValue)
                }
                if try await store.saveAutomatically(transcript, recording: recording, replacing: previous) {
                    status.queuedCount -= 1
                }
            case .unavailable(let reason):
                status.engineUnavailableReason = reason
            }
            try await store.saveStatus(status)
            if status.engineUnavailableReason != nil { return }
        }
    }
}
