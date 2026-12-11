import Foundation
import PendantModels
import PendantTranscripts

/// What the charge run is doing now, for the cards' "generating" state. One per process.
public final class ConversationActivity: @unchecked Sendable {
    public static let shared = ConversationActivity()

    private let lock = NSLock()
    private var running = false
    private var day: String?

    public init() {}

    /// The day whose cards are being written now, if any.
    public var generatingDay: String? { lock.withLock { day } }
    public var isRunning: Bool { lock.withLock { running } }

    func begin() -> Bool {
        lock.withLock {
            guard !running else { return false }
            running = true
            return true
        }
    }

    func generating(_ day: String?) { lock.withLock { self.day = day } }

    func end() {
        lock.withLock {
            running = false
            day = nil
        }
    }
}

/// How a charge run ended.
public enum ConversationRunOutcome: Sendable, Equatable {
    /// Every day's cards match its transcripts.
    case finished
    /// A sync batch was running or started: nothing was generated from then on.
    case stoppedForSync
    /// The run's deadline came first.
    case deadlineReached
    /// A day's transcripts changed while its cards were being written; that day was left for the next run.
    case transcriptsChanged
    /// Another run is under way in this process.
    case alreadyRunning
    /// The Private marks cannot be judged now (a locked iPhone, or a marks file that cannot be read). The
    /// cached cards were left exactly as they were.
    case privacyUnknown
    /// A Private mark changed while a day was being written. That day's unfinished work was dropped.
    case privacyChanged

    /// Whether the owner should ask for another charging run.
    public var needsAnotherRun: Bool {
        switch self {
        case .finished, .alreadyRunning: false
        case .stoppedForSync, .deadlineReached, .transcriptsChanged, .privacyUnknown, .privacyChanged: true
        }
    }
}

/// How much a charge run stored, read by the charging step however the run ended (`ConversationChargeRun`).
public final class ConversationProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var commits = 0

    public init() {}

    /// Cache transactions this run committed.
    public var committed: Int { lock.withLock { commits } }

    func recordCommit() { lock.withLock { commits += 1 } }
}

/// Writes the conversation cards on charge (Phase 2a), after transcription and daily notes.
///
/// For each day with transcripts, newest first, it splits the day into conversations
/// (`ConversationSegmenter`), keeps every cached card whose source fingerprint still matches, writes the
/// rest (`ConversationWriter`), and replaces the day's cards in one transaction. Re-transcribing a
/// recording or a recording that grows changes the fingerprint, so its cards are written again. A day
/// whose transcripts changed while it was written is left for the next run.
///
/// It never generates while a sync batch is running: `isSyncBatchRunning` is asked before the run, before
/// each day and before each conversation the writer is given, and the run stops at the first yes. It stops
/// at the deadline and on cancellation the same way. A stopped run writes nothing for the day it was on, so
/// the cache holds whole days only.
///
/// It reads transcripts only through `TranscriptStore`'s read API and writes only `Assistant Cache`.
public struct ConversationGenerator: Sendable {
    let store: TranscriptStore
    let cache: ConversationCache
    let marks: any PrivacyMarks
    let writer: ConversationWriter
    let rules: ConversationRules
    let activity: ConversationActivity
    let progress: ConversationProgress
    let isSyncBatchRunning: @Sendable () async -> Bool
    let now: @Sendable () -> Date

    public init(store: TranscriptStore, cache: ConversationCache, marks: any PrivacyMarks, writer: ConversationWriter,
                rules: ConversationRules = .standard, activity: ConversationActivity = .shared,
                progress: ConversationProgress = ConversationProgress(),
                isSyncBatchRunning: @escaping @Sendable () async -> Bool, now: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store
        self.cache = cache
        self.marks = marks
        self.writer = writer
        self.rules = rules
        self.activity = activity
        self.progress = progress
        self.isSyncBatchRunning = isSyncBatchRunning
        self.now = now
    }

    public func run(until deadline: Date) async throws -> ConversationRunOutcome {
        guard activity.begin() else { return .alreadyRunning }
        defer { activity.end() }
        try Task.checkCancellation()
        if await isSyncBatchRunning() { return .stoppedForSync }
        try await cache.prepare()
        let writer = await self.writer.prepared()
        let days = Set(try await store.daysWithSummaries()).union(try await store.daysNeedingSummary())
        try await cache.removeDays(notIn: days)
        var outcome = ConversationRunOutcome.finished
        for day in days.sorted(by: >) {
            try Task.checkCancellation()
            if now() >= deadline { return .deadlineReached }
            if await isSyncBatchRunning() { return .stoppedForSync }
            switch try await write(day, with: writer, deadline: deadline) {
            case .written, .unchanged: break
            case .transcriptsChanged: outcome = .transcriptsChanged
            case .stopped(let reason): return reason
            }
        }
        return outcome
    }

    private enum DayResult {
        case written, unchanged, transcriptsChanged
        case stopped(ConversationRunOutcome)
    }

    private func write(_ key: String, with writer: PreparedWriter, deadline: Date) async throws -> DayResult {
        let day = try await ConversationDay.read(key, store: store, marks: marks, rules: rules)
        let cached = try await cache.day(key)
        let byID = Dictionary((cached?.conversations ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        if let cached, cached.fingerprint == day.fingerprint, cached.timeZone == day.timeZone,
           cached.conversations.allSatisfy({ Self.isReusable($0, by: writer) }) {
            return .unchanged
        }
        activity.generating(key)
        defer { activity.generating(nil) }
        let started = now()
        var rows: [StoredConversation] = []
        for span in day.spans {
            if let row = byID[span.id], row.sourceFingerprint == span.fingerprint, row.isPrivate == span.isPrivate,
               Self.isReusable(row, by: writer) {
                rows.append(row)
                continue
            }
            if span.isPrivate {
                rows.append(Self.row(for: span, notes: nil, writer: "private", generatedAt: started))
                continue
            }
            try Task.checkCancellation()
            if now() >= deadline { return .stopped(.deadlineReached) }
            if await isSyncBatchRunning() { return .stopped(.stoppedForSync) }
            let written = try await writer.write(span)
            try Task.checkCancellation()
            rows.append(Self.row(for: span, notes: written, writer: writer.key, generatedAt: started))
        }
        // The day must still read as it did: a recording that grew or was re-transcribed meanwhile is
        // written on the next run, never stored under the old fingerprint.
        guard await store.versions(of: Set(day.versions.keys)) == day.versions else { return .transcriptsChanged }
        try await cache.replaceDay(StoredDay(day: key, timeZone: day.timeZone, fingerprint: day.fingerprint,
                                             generatedAt: started, conversations: rows))
        progress.recordCommit()
        return .written
    }

    /// A cached card is kept when it was made by the writer this run would use, when it is Private (it has
    /// no text), or when it was written by the model and no model is available now.
    static func isReusable(_ row: StoredConversation, by writer: PreparedWriter) -> Bool {
        row.isPrivate || row.writer == writer.key || (!writer.hasModel && row.engine == .onDeviceModel)
    }

    static func row(for span: ConversationSpan, notes: WrittenNotes?, writer: String, generatedAt: Date) -> StoredConversation {
        StoredConversation(id: span.id, day: span.day, start: span.start, end: span.end, sources: span.sources,
                           firstPassage: span.firstPassage, sourceFingerprint: span.fingerprint, isPrivate: span.isPrivate,
                           notes: notes?.notes, engine: notes?.engine, writer: writer, modelID: notes?.modelID,
                           promptVersion: notes?.promptVersion ?? "none", generatedAt: generatedAt)
    }
}
