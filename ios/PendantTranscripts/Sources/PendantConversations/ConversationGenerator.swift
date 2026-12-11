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
/// (`ConversationSegmenter`), keeps every cached card whose source fingerprint still matches, and writes the
/// rest (`ConversationWriter`). Each card is stored as soon as it is written, in its own transaction, so a day
/// too busy for one run keeps what each run finished and the next run goes on from there; once the whole day
/// is written it is stored whole and marked so (`ConversationCache.replaceDay`). Re-transcribing a recording or
/// a recording that grows changes the fingerprint, so its cards are written again.
///
/// Before each card is given to the writer, and again right before each commit, it checks that no sync batch
/// is running (`isSyncBatchRunning`), that the Private marks still give the answer the day was read with, and
/// (before each commit) that the transcripts still read as they did. It stops at the first change, at the
/// deadline and on cancellation; a card it was writing then is not stored, and cards stored earlier stay.
///
/// Privacy that cannot be judged now (a locked iPhone with a day marked, or a marks file that cannot be read)
/// reads every recording as Private. That is not a decision that they are Private, so the run then stops
/// before it touches the cache (`privacyUnknown`); the read API meanwhile shows every card as Private. A day
/// that cannot be read is skipped, so older days still get their cards.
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
        if await ConversationPrivacy.isUnknown(marks) { return .privacyUnknown }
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
            case .written, .unchanged, .skipped: break
            case .transcriptsChanged: outcome = .transcriptsChanged
            case .stopped(let reason): return reason
            }
        }
        return outcome
    }

    /// Whether any day's cards are missing or out of date, newest day first, stopping at the first one. It
    /// writes nothing and generates nothing: the charging step asks it when the deadline has passed before
    /// card work could start (`ConversationChargeRun`). Privacy that cannot be judged now counts as out of
    /// date; a day that cannot be read does not (the run skips it too).
    public func needsWork() async throws -> Bool {
        if await ConversationPrivacy.isUnknown(marks) { return true }
        let days = Set(try await store.daysWithSummaries()).union(try await store.daysNeedingSummary())
        let whole = try await cache.days()
        guard whole.isSubset(of: days), days.isSubset(of: whole) else { return true }
        let writer = await self.writer.prepared()
        for key in days.sorted(by: >) {
            try Task.checkCancellation()
            guard let cached = try await cache.day(key) else { return true }
            guard let day = try? await ConversationDay.read(key, store: store, marks: marks, rules: rules) else { continue }
            if cached.fingerprint != day.fingerprint || cached.timeZone != day.timeZone
                || !cached.conversations.allSatisfy({ Self.isReusable($0, by: writer) }) {
                return true
            }
        }
        return false
    }

    private enum DayResult {
        case written, unchanged, skipped, transcriptsChanged
        case stopped(ConversationRunOutcome)
    }

    private func write(_ key: String, with writer: PreparedWriter, deadline: Date) async throws -> DayResult {
        let day: ConversationDay
        do {
            day = try await ConversationDay.read(key, store: store, marks: marks, rules: rules)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // One day that cannot be read now never keeps older days from their cards. It is logged without
            // text, and the run does not ask to be repeated for it: a later charge run tries it again.
            AILog.notice(.cards, "conversation day skipped", .error(AILog.ErrorKind(error)))
            return .skipped
        }
        switch await day.privacyStillHolds(marks) {
        case .unchanged: break
        case .unknown: return .stopped(.privacyUnknown)
        case .changed: return .stopped(.privacyChanged)
        }
        let whole = try await cache.day(key)
        let stored: [StoredConversation]
        if let whole { stored = whole.conversations } else { stored = try await cache.conversations(on: key) }
        let byID = Dictionary(stored.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        if let whole, whole.fingerprint == day.fingerprint, whole.timeZone == day.timeZone,
           whole.conversations.allSatisfy({ Self.isReusable($0, by: writer) }) {
            return .unchanged
        }
        activity.generating(key)
        defer { activity.generating(nil) }
        let started = now()
        var rows: [StoredConversation] = []
        for (position, span) in day.spans.enumerated() {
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
            if let stop = await check(day, recordings: nil) { return stop }
            let written = try await writer.write(span)
            try Task.checkCancellation()
            let row = Self.row(for: span, notes: written, writer: writer.key, generatedAt: started)
            if let stop = await check(day, recordings: Set(span.sources.map(\.recordingID))) { return stop }
            try await cache.storeConversation(row, position: position)
            progress.recordCommit()
            rows.append(row)
        }
        if let stop = await check(day, recordings: Set(day.versions.keys)) { return stop }
        try await cache.replaceDay(StoredDay(day: key, timeZone: day.timeZone, fingerprint: day.fingerprint,
                                             generatedAt: started, conversations: rows))
        progress.recordCommit()
        return .written
    }

    /// Whether anything stops the day before a card is written or stored: a sync batch, a Private answer that
    /// no longer holds, or (with `recordings`, right before a commit) a transcript that no longer reads as it
    /// did, as when a recording grew or was re-transcribed meanwhile. Nil to go on.
    private func check(_ day: ConversationDay, recordings: Set<String>?) async -> DayResult? {
        if await isSyncBatchRunning() { return .stopped(.stoppedForSync) }
        switch await day.privacyStillHolds(marks) {
        case .unchanged: break
        case .unknown: return .stopped(.privacyUnknown)
        case .changed: return .stopped(.privacyChanged)
        }
        if let recordings, await store.versions(of: recordings) != day.versions.filter({ recordings.contains($0.key) }) {
            return .transcriptsChanged
        }
        return nil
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
