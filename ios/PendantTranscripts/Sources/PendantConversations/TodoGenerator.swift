import CryptoKit
import Foundation
import PendantAssistant
import PendantModels
import PendantTranscripts

// Phase 4a-1: the to-dos Keeper pulls from each day's recordings on charge (docs/keeper-ai-design.md §16).
// It reads transcripts only through `TranscriptStore`'s read API, as the conversation cards do, and writes
// only to-dos, through `TodoStore` (`AssistantStore` in Keeper). It never reads the daily notes.

/// One day as the to-dos see it: the passages the shared source check allows now, read in one store call.
struct TodoDay: Sendable {
    let day: String
    let timeZone: TimeZone
    /// The allowed passages, in the day's order, each with its ordinal and digest as the passage index has them.
    let passages: [TodoPassage]
    /// The version of every transcript the day was read from, to check nothing changed before writing.
    let versions: [String: String]
    let recordingIDs: Set<String>
    let sources: [String: TranscriptSource]
    let privateIDs: Set<String>

    /// Reads the day through `TranscriptStore.daySnapshot`, as the cards and Today do. Each passage's recording
    /// is judged by the shared rule (`SourceCheck`'s, through `ConversationDay.privateRecordings`) on the
    /// transcript read with its text, in one read of the marks: a recording that is Private, that Keeper could
    /// not mark, or that has no readable transcript in the same read is left out.
    static func read(_ day: String, store: TranscriptStore, marks: any PrivacyMarks,
                     in scheduleZone: TimeZone? = nil) async throws -> TodoDay {
        let snapshot = try await store.daySnapshot(day, in: scheduleZone)
        let ids = Set(snapshot.day.passages.map(\.recordingID)).union(snapshot.transcripts.keys)
        let sources = ConversationDay.sources(in: snapshot, among: ids)
        let storeZone = await store.timeZone
        let zone = scheduleZone ?? storeZone
        // Each recording's passages as the passage index numbers them (`PassageIndex.passageRows`): segments
        // with words, from 0, with their end and words, listed by start in their order.
        var rows: [String: [TimeInterval: [(ordinal: Int, end: TimeInterval, text: String)]]] = [:]
        for (id, read) in snapshot.transcripts {
            var byStart: [TimeInterval: [(ordinal: Int, end: TimeInterval, text: String)]] = [:]
            var ordinal = 0
            for segment in read.transcript.segments {
                let text = TodoExtraction.tidy(segment.text)
                guard !text.isEmpty else { continue }
                byStart[segment.startOffset, default: []].append((ordinal, segment.endOffset, text))
                ordinal += 1
            }
            rows[id] = byStart
        }
        // Each of the day's passages is its own segment: the first not yet taken with its start and its words. Two
        // segments may start at the same offset (the store saves them, the index numbers them apart), so the start
        // alone never names one (Codex review, PR #62).
        var taken: [String: Set<Int>] = [:]
        var candidates: [TodoPassage] = []
        for passage in snapshot.day.passages {
            let id = passage.recordingID
            guard let read = snapshot.transcripts[id],
                  let row = rows[id]?[passage.offset]?.first(where: { $0.text == passage.text
                                                                      && !taken[id, default: []].contains($0.ordinal) }) else { continue }
            taken[id, default: []].insert(row.ordinal)
            candidates.append(TodoPassage(recordingID: id, ordinal: row.ordinal, startOffset: passage.offset, endOffset: row.end,
                                          date: passage.date, text: row.text,
                                          hash: Self.passageHash(id, passage.offset, row.end, row.text),
                                          recordingRevision: read.transcript.sourceRevision?.revision, sourceVersion: read.version))
        }
        // One read of the marks judges the day: the passages kept and the answer every later check compares with
        // come from the same answer, so a mark saved while the day is read is seen by the next check (review
        // round 1, C1). The rule is `SourceCheck`'s, over every recording read: an ID Keeper could not mark counts
        // as Private, and the marks judge each transcript by the source read with its text.
        let privateIDs = await ConversationDay.privateRecordings(among: ids, sources: sources, marks: marks)
        // A recording with no transcript source read with its text is not vouched for: left out too.
        let playback = PlaybackTimes.saved
        let allowed = candidates.filter {
            !privateIDs.contains($0.recordingID) && sources[$0.recordingID] != nil &&
            !playback.contains($0.date) && !MeetingSignal.likelyPlayback($0.text)
        }
        return TodoDay(day: day, timeZone: zone, passages: allowed, versions: snapshot.transcripts.mapValues(\.version),
                       recordingIDs: ids, sources: sources, privateIDs: privateIDs)
    }

    /// The Private check made again on what the day was read from.
    func privacyStillHolds(_ marks: any PrivacyMarks) async -> ConversationDay.PrivacyCheck {
        if await ConversationPrivacy.isUnknown(marks) { return .unknown }
        let now = await ConversationDay.privateRecordings(among: recordingIDs, sources: sources, marks: marks)
        return now == privateIDs ? .unchanged : .changed
    }

    /// `TranscriptPassage.hash`, the digest Ask's citations and stars keep, so a to-do's source reads "source
    /// changed" by the same rule once the passage changes.
    static func passageHash(_ id: String, _ start: TimeInterval, _ end: TimeInterval, _ text: String) -> String {
        sha256("\(id)\n\(start)\n\(end)\n\(text)")
    }

    static func sha256(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The day's chunks (`TodoExtraction.chunks`), over every allowed passage.
    var chunks: [TodoChunk] { TodoExtraction.chunks(passages, digest: Self.sha256) }

    /// Changes whenever any chunk does, or the zone the day is named in.
    static func fingerprint(_ chunks: [TodoChunk], timeZone: TimeZone) -> String {
        sha256("todo-day-1\n\(timeZone.identifier)\n" + chunks.map(\.fingerprint).joined(separator: "\n"))
    }
}

/// Pulls to-dos on charge (phase 4a-1), after the conversation cards.
///
/// For each day with transcripts, newest first, it reads the passages the shared source check allows now
/// (`TodoDay`), splits all of them into chunks the on-device model can take (`TodoExtraction.chunks`; nothing is
/// sampled, so an item in the day's last passage is found), and pulls each chunk that changed: with Apple's
/// on-device model when one can answer (`OnDeviceTodoModel`), its every item checked by hand, else with the
/// daily note cues and first-person commitments. Each chunk's suggestions are
/// stored in their own transaction, so a long day goes on across runs; once every chunk is pulled the day is
/// marked with its fingerprint.
///
/// A day whose allowed passages changed (a re-transcription, a recording that grew, a Private mark) first loses
/// the undecided suggestions of chunks that no longer exist, and of chunks leaning on them, in one transaction;
/// then only changed chunks are pulled again. The owner's decisions (accepted, dismissed, done, edited, deleted)
/// are never touched, and the store leaves out any candidate the owner already decided (`TodoDedupe`).
///
/// A model that refuses, answers something unusable, or fails for good is replaced by the extractive engine for
/// that chunk, stored under the model's writer so it is not asked again. A model that could not take a chunk
/// now (busy, assets not ready) is replaced too, but stored under the extractive writer, so a later run asks the
/// model again; that run ends `modelBusy` and is not counted as progress, and a run in which the model is still
/// busy stores the same suggestions under the same IDs, so the charging step's retry limit holds.
///
/// Before each chunk and again before each commit it checks for a sync batch, that the Private marks give the
/// answer the day was read with and (before each commit) that the transcripts read as they did; each commit also
/// compares the privacy epoch inside its transaction (`TodoPrivacyChanged`). Privacy that cannot be judged now (a
/// locked iPhone) stops the run before anything is read or written (`privacyUnknown`).
public struct TodoGenerator: Sendable {
    /// The to-dos' own single-run lock: a to-do run never waits on, or blocks, the cards' run.
    public static let activity = ConversationActivity()

    let store: TranscriptStore
    let todos: any TodoStore
    let marks: any PrivacyMarks
    /// Nil: no model in this build or test; the extractive engine pulls every chunk.
    let model: (any TodoModelSource)?
    let activity: ConversationActivity
    let progress: ConversationProgress
    let isSyncBatchRunning: @Sendable () async -> Bool
    let now: @Sendable () -> Date
    let makeID: @Sendable () -> String
    let privacyEpoch: PrivacyEpoch?

    public init(store: TranscriptStore, todos: any TodoStore, marks: any PrivacyMarks, model: (any TodoModelSource)?,
                activity: ConversationActivity = TodoGenerator.activity, progress: ConversationProgress = ConversationProgress(),
                isSyncBatchRunning: @escaping @Sendable () async -> Bool, now: @escaping @Sendable () -> Date = { Date() },
                makeID: @escaping @Sendable () -> String = { UUID().uuidString }, privacyEpoch: PrivacyEpoch? = nil) {
        self.store = store
        self.todos = todos
        self.marks = marks
        self.model = model
        self.activity = activity
        self.progress = progress
        self.isSyncBatchRunning = isSyncBatchRunning
        self.now = now
        self.makeID = makeID
        self.privacyEpoch = privacyEpoch ?? (marks as? StoredPrivacyMarks)?.epoch
    }

    public func run(until deadline: Date, onlyDays: Set<String>? = nil) async throws -> ConversationRunOutcome {
        guard activity.begin() else { return .alreadyRunning }
        defer { activity.end() }
        try Task.checkCancellation()
        if await isSyncBatchRunning() { return .stoppedForSync }
        if await ConversationPrivacy.isUnknown(marks) { return .privacyUnknown }
        let ref = await model?.model()
        let writer = ref.map(TodoWriterKey.model) ?? TodoWriterKey.extractive
        let days = Set(try await store.daysWithSummaries()).union(try await store.daysNeedingSummary())
        var outcome = ConversationRunOutcome.finished
        // First, the days the to-do store still holds work on that the transcript store lists no more (a
        // re-transcription moved their last passage to another day, or left it with no words): each is cleared as an
        // empty day, so their undecided suggestions do not stay for good. Before the other days, as clearing one
        // drops the chunks leaning on it, which are then pulled again below.
        for day in try await leftDays(listed: days) where onlyDays?.contains(day) ?? true {
            try Task.checkCancellation()
            if now() >= deadline { return .deadlineReached }
            if await isSyncBatchRunning() { return .stoppedForSync }
            if let stop = try await clearLeft(day) { return stop }
        }
        // A chunk may lean on a suggestion of another day (a recording that spans midnight says a thing on both), so
        // pulling one day can drop a day already pulled in this run (`AssistantStore.dropChunks`, review round 1,
        // C3). Each pass pulls again every day that ended pulled and has lost its record since; a day still open
        // after `maximumDayPasses` is left for the next run, which the outcome asks for.
        var visit = days.filter { onlyDays?.contains($0) ?? true }.sorted(by: >)
        var pulled: Set<String> = []
        var passes = 0
        while !visit.isEmpty {
            passes += 1
            for day in visit {
                try Task.checkCancellation()
                if now() >= deadline { return .deadlineReached }
                if await isSyncBatchRunning() { return .stoppedForSync }
                switch try await pull(day, model: ref, writer: writer, deadline: deadline) {
                case .written, .unchanged: pulled.insert(day)
                case .skipped: break
                case .writtenModelBusy:
                    pulled.insert(day)
                    if outcome == .finished { outcome = .modelBusy }
                case .transcriptsChanged: outcome = .transcriptsChanged
                case .stopped(let reason): return reason
                }
            }
            let recorded = Set(try await todos.todoDays().map(\.day))
            visit = pulled.subtracting(recorded).sorted(by: >)
            pulled.subtract(visit)
            if passes >= Self.maximumDayPasses, !visit.isEmpty { return .todoDaysReopened }
        }
        return outcome
    }

    /// Passes over the days one run makes at most: each after the first pulls again the days the one before reopened.
    static let maximumDayPasses = 3

    /// Days with to-do work stored (a day record, or an undecided suggestion) that are not among `listed`, the days
    /// the transcript store lists, newest first.
    private func leftDays(listed: Set<String>) async throws -> [String] {
        var held = Set(try await todos.todoDays().map(\.day))
        for todo in try await todos.todos() where todo.isUndecided { held.insert(todo.day) }
        return held.subtracting(listed).sorted(by: >)
    }

    /// Whether `day`, which the transcript store no longer lists, reads as gone: a read of its own that succeeds
    /// and finds no passage. A read that fails (a locked iPhone, a file that can't be read now) never counts.
    private func isGone(_ day: String) async throws -> Bool {
        do {
            return try await store.daySnapshot(day).day.passages.isEmpty
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            AILog.notice(.todos, "to-do day skipped", .error(AILog.ErrorKind(error)))
            return false
        }
    }

    /// Clears a day the transcript store lists no more as an empty day (Codex review, PR #62): its undecided
    /// suggestions, its chunks' records and its record go, with every chunk leaning on them, in one transaction
    /// checked against the privacy epoch; the owner's decisions stay as they are. Nil when it went through or the
    /// day was not gone after all.
    private func clearLeft(_ day: String) async throws -> ConversationRunOutcome? {
        guard try await isGone(day) else { return nil }
        let seen = privacyEpoch?.value
        if await isSyncBatchRunning() { return .stoppedForSync }
        do {
            let start = try await todos.beginTodoDay(day, keeping: [], stillCurrent: unchanged(since: seen))
            if start.removed > 0 { progress.recordCommit() }
        } catch is TodoPrivacyChanged {
            return .privacyChanged
        }
        return nil
    }

    /// Whether any day still needs pulling, newest first. It writes and generates nothing: the charging step asks
    /// it when the deadline passed before to-do work could start. Privacy that cannot be judged counts as work.
    public func needsWork() async throws -> Bool {
        if await ConversationPrivacy.isUnknown(marks) { return true }
        let ref = await model?.model()
        let writer = ref.map(TodoWriterKey.model) ?? TodoWriterKey.extractive
        let records = Dictionary(try await todos.todoDays().map { ($0.day, $0) }, uniquingKeysWith: { first, _ in first })
        let days = Set(try await store.daysWithSummaries()).union(try await store.daysNeedingSummary())
        for key in try await leftDays(listed: days) {
            if try await isGone(key) { return true }
        }
        for key in days.sorted(by: >) {
            try Task.checkCancellation()
            let day: TodoDay
            do {
                day = try await TodoDay.read(key, store: store, marks: marks)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                continue
            }
            guard let record = records[key], record.fingerprint == TodoDay.fingerprint(day.chunks, timeZone: day.timeZone),
                  TodoWriterKey.isReusable(record.writer, by: writer, hasModel: ref != nil) else { return true }
        }
        return false
    }

    private enum DayResult {
        case written, writtenModelBusy, unchanged, skipped, transcriptsChanged
        case stopped(ConversationRunOutcome)
    }

    private func pull(_ key: String, model ref: ModelRef?, writer: String, deadline: Date) async throws -> DayResult {
        let day: TodoDay
        do {
            day = try await TodoDay.read(key, store: store, marks: marks)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            AILog.notice(.todos, "to-do day skipped", .error(AILog.ErrorKind(error)))
            return .skipped
        }
        switch await day.privacyStillHolds(marks) {
        case .unchanged: break
        case .unknown: return .stopped(.privacyUnknown)
        case .changed: return .stopped(.privacyChanged)
        }
        let chunks = day.chunks
        let fingerprint = TodoDay.fingerprint(chunks, timeZone: day.timeZone)
        let hasModel = ref != nil
        let record = try await todos.todoDays().first { $0.day == key }
        if let record, record.fingerprint == fingerprint, TodoWriterKey.isReusable(record.writer, by: writer, hasModel: hasModel) {
            return .unchanged
        }
        let stored = try await todos.todoChunks(onDay: key)
        let current = Set(chunks.map(\.fingerprint))
        var keep = Set(chunks.map(\.fingerprint).filter { stored[$0].map { TodoWriterKey.isReusable($0, by: writer, hasModel: hasModel) } ?? false })
        let started = now()

        // First, every chunk pulled before that is gone (the day's passages changed), known by its record or by an
        // undecided suggestion's own fingerprint (a Private mark removes a mixed chunk's record and leaves its other
        // suggestions, Codex review of PR #62): its undecided suggestions, its record and the day's record go, in one
        // transaction, so the day never keeps them while the rest is pulled; so do those of every chunk leaning on
        // it, pulled again below (review round 1, C3). A chunk still there keeps its suggestions until it is pulled
        // again: its new answer replaces them, keeping the IDs of those it repeats, so a run that only asks a busy
        // model again changes nothing and is no progress (C7, C8): only a removal counts.
        do {
            let seen = privacyEpoch?.value
            if let stop = await check(day, recordings: nil) { return stop }
            let start: TodoDayStart
            do {
                start = try await todos.beginTodoDay(key, keeping: current, stillCurrent: unchanged(since: seen))
            } catch is TodoPrivacyChanged {
                return .stopped(.privacyChanged)
            }
            keep.formIntersection(start.kept)
            if start.removed > 0 { progress.recordCommit() }
        }

        var modelBusy = false
        var pending = chunks.filter { !keep.contains($0.fingerprint) }
        var passes = 0
        while !pending.isEmpty {
            passes += 1
            for chunk in pending {
                try Task.checkCancellation()
                if now() >= deadline { return .stopped(.deadlineReached) }
                if let stop = await check(day, recordings: nil) { return stop }
                var suggestions = TodoChunkSuggestions(day: key, chunk: chunk.fingerprint, writer: writer, modelID: nil,
                                                       promptVersion: TodoExtraction.extractiveVersion, candidates: [], made: started)
                var retryLater = false
                if let ref, let model {
                    switch try await TodoExtraction.ask(model, model: ref, chunk: chunk, passages: day.passages, timeZone: day.timeZone) {
                    case .todos(let found):
                        suggestions.candidates = found
                        suggestions.modelID = "\(ref)"
                        suggestions.promptVersion = TodoExtraction.promptVersion
                    case .unusable:
                        suggestions.candidates = Self.extractive(chunk, passages: day.passages, timeZone: day.timeZone)
                    case .retryLater:
                        suggestions.candidates = Self.extractive(chunk, passages: day.passages, timeZone: day.timeZone)
                        suggestions.writer = TodoWriterKey.extractive
                        retryLater = true
                    }
                } else {
                    suggestions.candidates = Self.extractive(chunk, passages: day.passages, timeZone: day.timeZone)
                }
                try Task.checkCancellation()
                let recordings = Set(chunk.passages.map { day.passages[$0].recordingID })
                let seen = privacyEpoch?.value
                if let stop = await check(day, recordings: recordings) { return stop }
                do {
                    try await todos.storeTodoChunk(suggestions, makeID: makeID, stillCurrent: unchanged(since: seen))
                } catch is TodoPrivacyChanged {
                    return .stopped(.privacyChanged)
                }
                if retryLater { modelBusy = true } else { progress.recordCommit() }
            }
            // Storing a chunk's new answer drops every chunk that leaned on a suggestion it no longer lists (C3): such
            // a chunk of this day is pulled again now, before the day is marked whole. Should that not settle, the
            // day is left unmarked for the next run.
            let recorded = try await todos.todoChunks(onDay: key)
            pending = chunks.filter { recorded[$0.fingerprint] == nil }
            if passes >= 3, !pending.isEmpty { return modelBusy ? .writtenModelBusy : .written }
        }

        let seen = privacyEpoch?.value
        if let stop = await check(day, recordings: Set(day.versions.keys)) { return stop }
        do {
            try await todos.finishTodoDay(TodoDayRecord(day: key, fingerprint: fingerprint,
                                                        writer: modelBusy ? TodoWriterKey.extractive : writer, updated: started),
                                          stillCurrent: unchanged(since: seen))
        } catch is TodoPrivacyChanged {
            return .stopped(.privacyChanged)
        }
        if modelBusy { return .writtenModelBusy }
        progress.recordCommit()
        return .written
    }

    /// Include first-person promises such as “I'll call” that lack a daily
    /// note cue. Each suggestion still needs a checked passage and quote.
    static func extractive(_ chunk: TodoChunk, passages: [TodoPassage], timeZone: TimeZone) -> [TodoCandidate] {
        var found: [TodoCandidate] = []
        for entry in chunk.entries {
            // Each sentence's work is linear in its passage; a cancelled run stores nothing it pulled.
            if Task.isCancelled { break }
            let passage = passages[entry.passage]
            for sentence in TodoExtraction.sentences(in: entry.text)
                where ExtractiveActionItems.isAction(sentence) || MeetingSignal.commitment(sentence) {
                if let candidate = TodoExtraction.extractive(sentence: sentence, passage: passage, timeZone: timeZone) {
                    found.append(candidate)
                }
            }
        }
        return Array(TodoExtraction.merge(found).prefix(TodoExtraction.maximumPerChunk))
    }

    /// Whether anything stops the day before a chunk is pulled or stored (as `ConversationGenerator.check`).
    private func check(_ day: TodoDay, recordings: Set<String>?) async -> DayResult? {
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

    private func unchanged(since seen: UInt64?) -> @Sendable () -> Bool {
        let epoch = privacyEpoch
        return { epoch?.value == seen }
    }
}

/// Removes undecided to-do suggestions drawn from a recording that is now Private, as Keeper saves the mark
/// (`ConversationCache.removeCards(nowPrivateUnder:)` for the cards). Marks that cannot judge now count every
/// recording as Private, so every undecided suggestion goes; the next charging run pulls the day again from
/// what is still allowed. The owner's decisions stay: their sources then show their time only.
public enum TodoPrivacy {
    public static func removeSuggestionsNowPrivate(from todos: any TodoStore, marks: any PrivacyMarks) async throws {
        let listed = try await todos.undecidedSuggestionRecordings()
        guard !listed.recordings.isEmpty || listed.unsourced else { return }
        let everything = await ConversationPrivacy.isUnknown(marks)
        let invalid = listed.recordings.filter { !PrivateMarkSet.isRecordingID($0) }
        var marked = invalid
        if !everything {
            let valid = listed.recordings.subtracting(invalid)
            if !valid.isEmpty { marked.formUnion(await marks.privateRecordings(among: valid)) }
        }
        try await todos.removeUndecidedSuggestions(judged: listed.recordings, marked: marked, everything: everything)
    }
}
