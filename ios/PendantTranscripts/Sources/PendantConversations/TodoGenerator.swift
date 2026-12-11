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
    /// is judged by the shared rule (`SourceCheck`) on the transcript read with its text: a recording that is
    /// Private, that Keeper could not mark, or that has no readable transcript in the same read is left out.
    static func read(_ day: String, store: TranscriptStore, marks: any PrivacyMarks) async throws -> TodoDay {
        let snapshot = try await store.daySnapshot(day)
        let ids = Set(snapshot.day.passages.map(\.recordingID)).union(snapshot.transcripts.keys)
        let sources = ConversationDay.sources(in: snapshot, among: ids)
        let storeZone = await store.timeZone
        let zone = TimeZone(identifier: snapshot.day.timeZoneIdentifier) ?? storeZone
        // Each recording's passages as the passage index numbers them (`PassageIndex.passageRows`): segments
        // with words, from 0, with their end and words.
        var rows: [String: [TimeInterval: (ordinal: Int, end: TimeInterval, text: String)]] = [:]
        for (id, read) in snapshot.transcripts {
            var byStart: [TimeInterval: (ordinal: Int, end: TimeInterval, text: String)] = [:]
            var ordinal = 0
            for segment in read.transcript.segments {
                let text = TodoExtraction.tidy(segment.text)
                guard !text.isEmpty else { continue }
                if byStart[segment.startOffset] == nil { byStart[segment.startOffset] = (ordinal, segment.endOffset, text) }
                ordinal += 1
            }
            rows[id] = byStart
        }
        var candidates: [TodoPassage] = []
        for passage in snapshot.day.passages {
            let id = passage.recordingID
            guard let read = snapshot.transcripts[id], let row = rows[id]?[passage.offset] else { continue }
            candidates.append(TodoPassage(recordingID: id, ordinal: row.ordinal, startOffset: passage.offset, endOffset: row.end,
                                          date: passage.date, text: row.text,
                                          hash: Self.passageHash(id, passage.offset, row.end, row.text),
                                          recordingRevision: read.transcript.sourceRevision?.revision, sourceVersion: read.version))
        }
        let checked = await SourceCheck.filter(candidates.map { SourcedItem(sources: [$0.recordingID], value: $0) },
                                               marks: marks, snapshots: sources)
        // A recording with no transcript source read with its text is not vouched for: left out too.
        let allowed = checked.allowed.map(\.value).filter { sources[$0.recordingID] != nil }
        // The answer the checks before each commit compare with, by the same rule over every recording read.
        let privateIDs = await ConversationDay.privateRecordings(among: ids, sources: sources, marks: marks)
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
/// extractive engine the daily notes use for action items (`ExtractiveActionItems`). Each chunk's suggestions are
/// stored in their own transaction, so a long day goes on across runs; once every chunk is pulled the day is
/// marked with its fingerprint.
///
/// A day whose allowed passages changed (a re-transcription, a recording that grew, a Private mark) first loses
/// the undecided suggestions of chunks that no longer exist, in one transaction; then only changed chunks are
/// pulled again. The owner's decisions (accepted, dismissed, done, edited, deleted) are never touched, and the
/// store leaves out any candidate the owner already decided (`TodoDedupe`).
///
/// A model that refuses, answers something unusable, or fails for good is replaced by the extractive engine for
/// that chunk, stored under the model's writer so it is not asked again. A model that could not take a chunk
/// now (busy, assets not ready) is replaced too, but stored under the extractive writer, so a later run asks the
/// model again; that run ends `modelBusy` and is not counted as progress.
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

    public func run(until deadline: Date) async throws -> ConversationRunOutcome {
        guard activity.begin() else { return .alreadyRunning }
        defer { activity.end() }
        try Task.checkCancellation()
        if await isSyncBatchRunning() { return .stoppedForSync }
        if await ConversationPrivacy.isUnknown(marks) { return .privacyUnknown }
        let ref = await model?.model()
        let writer = ref.map(TodoWriterKey.model) ?? TodoWriterKey.extractive
        let days = Set(try await store.daysWithSummaries()).union(try await store.daysNeedingSummary())
        var outcome = ConversationRunOutcome.finished
        for day in days.sorted(by: >) {
            try Task.checkCancellation()
            if now() >= deadline { return .deadlineReached }
            if await isSyncBatchRunning() { return .stoppedForSync }
            switch try await pull(day, model: ref, writer: writer, deadline: deadline) {
            case .written, .unchanged, .skipped: break
            case .writtenModelBusy: if outcome == .finished { outcome = .modelBusy }
            case .transcriptsChanged: outcome = .transcriptsChanged
            case .stopped(let reason): return reason
            }
        }
        return outcome
    }

    /// Whether any day still needs pulling, newest first. It writes and generates nothing: the charging step asks
    /// it when the deadline passed before to-do work could start. Privacy that cannot be judged counts as work.
    public func needsWork() async throws -> Bool {
        if await ConversationPrivacy.isUnknown(marks) { return true }
        let ref = await model?.model()
        let writer = ref.map(TodoWriterKey.model) ?? TodoWriterKey.extractive
        let records = Dictionary(try await todos.todoDays().map { ($0.day, $0) }, uniquingKeysWith: { first, _ in first })
        let days = Set(try await store.daysWithSummaries()).union(try await store.daysNeedingSummary())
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
        let keep = Set(chunks.map(\.fingerprint).filter { stored[$0].map { TodoWriterKey.isReusable($0, by: writer, hasModel: hasModel) } ?? false })
        let started = now()

        // First: the undecided suggestions of every chunk that changed or went go, in one transaction, so a day
        // whose passages changed never keeps them while the rest is pulled.
        if record != nil || !Set(stored.keys).isSubset(of: keep) {
            let seen = privacyEpoch?.value
            if let stop = await check(day, recordings: nil) { return stop }
            do {
                try await todos.beginTodoDay(key, keeping: keep, stillCurrent: unchanged(since: seen))
            } catch is TodoPrivacyChanged {
                return .stopped(.privacyChanged)
            }
            progress.recordCommit()
        }

        var modelBusy = false
        for chunk in chunks where !keep.contains(chunk.fingerprint) {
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

    /// The extractive engine's to-dos for a chunk: every action-item sentence of each entry
    /// (`ExtractiveActionItems`), each citing the passage it is in.
    static func extractive(_ chunk: TodoChunk, passages: [TodoPassage], timeZone: TimeZone) -> [TodoCandidate] {
        var found: [TodoCandidate] = []
        for entry in chunk.entries {
            let passage = passages[entry.passage]
            for sentence in ExtractiveActionItems.sentences(in: entry.text) {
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
