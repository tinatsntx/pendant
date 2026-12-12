import Foundation
import PendantAssistant
import PendantModels
import PendantTranscripts

// Phase 4b-1: the morning recap and the owner's scheduled prompts, written on a charging wake and caught up when
// Keeper opens (docs/keeper-ai-design.md §18). It reads transcripts only through `TranscriptStore`'s read API, as the
// to-dos do (`TodoDay`: the passages the shared source check allows now, Private ones left out), and writes only
// history entries, through `RecapStore` (`AssistantStore` in Keeper). It never reads the daily notes.

/// What one run made: how it ended, and every entry it added or updated, for the screens to read again (phase 4b-2).
public struct RecapRunResult: Sendable, Equatable {
    public var outcome: ConversationRunOutcome
    /// Entries added or updated, newest run first. IDs and counts only.
    public var ready: [RecapReady]

    public init(outcome: ConversationRunOutcome, ready: [RecapReady]) {
        self.outcome = outcome
        self.ready = ready
    }
}

/// Writes recap and scheduled-prompt entries for every run due in the last `RecapTimes.catchUpDays` days.
///
/// A run is one schedule on one local date (`RecapOccurrence`), so however often it is triggered (a charging wake, a
/// second wake, Keeper opening, a retry) it has one entry: the first run stores it, a later one updates it in place
/// only when what it reads changed (its fingerprint, `RecapFingerprint`: every allowed passage's recording, position,
/// start time and digest, the day's zone and the prompt, so a corrected recording clock that moves a passage's time
/// without changing its words rewrites it too), when the transcript reading it kept for a recording it draws on (the
/// revision, version and covered span in `RecapBody.provenance`) is no longer the one saved now (a re-transcription
/// over fewer pages can leave the passages alike), or when a better writer can now write it (the model where the
/// extractive engine or no model wrote it). So a transcript saved late, within the catch-up window, updates the entry
/// to include it. Any of these rewrites the entry in place and never announces it again.
///
/// Before each entry and again before its commit it checks for a sync batch, that the Private marks give the answer
/// the day was read with and (before the commit) that the transcripts read as they did; the commit also compares the
/// privacy epoch inside its transaction (`TodoPrivacyChanged`). Privacy that cannot be judged now (a locked iPhone)
/// stops the run before anything is read or written (`privacyUnknown`).
///
/// Only a charging wake's newest due run of a schedule, when it is new, is marked to be announced (`notifyPending`);
/// a catch-up when Keeper opens, an older missed run and an update never are.
public struct RecapGenerator: Sendable {
    /// The recaps' own single-run lock: a recap run never waits on, or blocks, the cards' or the to-dos' run, and a
    /// catch-up on open and a charging wake never write at once.
    public static let activity = ConversationActivity()

    let store: TranscriptStore
    let recaps: any RecapStore
    let marks: any PrivacyMarks
    /// Nil: no model in this build or test; recaps are extractive and prompts say why no model answered.
    let model: (any RecapModelSource)?
    /// The phone's calendar: schedules run at local time.
    let calendar: Calendar
    /// The model is asked as for a background task (a charging wake) or the foreground (Keeper open).
    let background: Bool
    let activity: ConversationActivity
    let progress: ConversationProgress
    let isSyncBatchRunning: @Sendable () async -> Bool
    let now: @Sendable () -> Date
    let makeID: @Sendable () -> String
    let privacyEpoch: PrivacyEpoch?

    public init(store: TranscriptStore, recaps: any RecapStore, marks: any PrivacyMarks, model: (any RecapModelSource)?,
                calendar: Calendar, background: Bool, activity: ConversationActivity = RecapGenerator.activity,
                progress: ConversationProgress = ConversationProgress(),
                isSyncBatchRunning: @escaping @Sendable () async -> Bool, now: @escaping @Sendable () -> Date = { Date() },
                makeID: @escaping @Sendable () -> String = { UUID().uuidString }, privacyEpoch: PrivacyEpoch? = nil) {
        self.store = store
        self.recaps = recaps
        self.marks = marks
        self.model = model
        self.calendar = calendar
        self.background = background
        self.activity = activity
        self.progress = progress
        self.isSyncBatchRunning = isSyncBatchRunning
        self.now = now
        self.makeID = makeID
        self.privacyEpoch = privacyEpoch ?? (marks as? StoredPrivacyMarks)?.epoch
    }

    /// One run due in the window, with its schedule and the entry history holds for it, if any.
    struct Job: Sendable {
        var schedule: RecapSchedule
        var occurrence: RecapOccurrence
        var existing: RecapEntry?
        /// The schedule's newest due run: the only one a wake announces.
        var isLatest: Bool
    }

    /// Every run of an enabled schedule due in the last `RecapTimes.catchUpDays` days up to now, newest first.
    func jobs(at date: Date) async throws -> [Job] {
        let schedules = try await recaps.recapSchedules()
        guard schedules.contains(where: \.enabled) else { return [] }
        let entries = try await recaps.recapEntries()
        let deleted = try await recaps.deletedRecapRuns()
        var held: [String: RecapEntry] = [:]
        for entry in entries { held["\(entry.scheduleID)\n\(entry.occurrence)"] = entry }
        let from = calendar.date(byAdding: .day, value: -RecapTimes.catchUpDays, to: date) ?? date
        var jobs: [Job] = []
        for schedule in schedules where schedule.enabled {
            let due = RecapTimes.due(schedule.timing, after: from, through: date, calendar: calendar)
            for occurrence in due where deleted[schedule.id]?.contains(occurrence.key) != true {
                let existing = held["\(schedule.id)\n\(occurrence.key)"]
                // A retime can put a different run on a day already in history.
                if let existing, existing.due < schedule.start || existing.prompt != schedule.prompt { continue }
                jobs.append(Job(schedule: schedule, occurrence: occurrence, existing: existing,
                                isLatest: occurrence == due.last))
            }
        }
        return jobs.sorted { ($0.occurrence.due, $1.schedule.created, $1.schedule.id) > ($1.occurrence.due, $0.schedule.created, $0.schedule.id) }
    }

    /// Writes every due run that is missing or out of date. `trigger` is what started it; only `.wake` announces.
    public func run(until deadline: Date, trigger: RecapTrigger) async throws -> RecapRunResult {
        guard activity.begin() else { return RecapRunResult(outcome: .alreadyRunning, ready: []) }
        defer { activity.end() }
        try Task.checkCancellation()
        if await isSyncBatchRunning() { return RecapRunResult(outcome: .stoppedForSync, ready: []) }
        if await ConversationPrivacy.isUnknown(marks) { return RecapRunResult(outcome: .privacyUnknown, ready: []) }
        let due = try await jobs(at: now())
        guard !due.isEmpty else { return RecapRunResult(outcome: .finished, ready: []) }
        let status = await model?.status() ?? .unavailable(RecapWording.noOnDeviceModel)
        var outcome = ConversationRunOutcome.finished
        var ready: [RecapReady] = []
        for job in due {
            try Task.checkCancellation()
            if now() >= deadline { return RecapRunResult(outcome: .deadlineReached, ready: ready) }
            if await isSyncBatchRunning() { return RecapRunResult(outcome: .stoppedForSync, ready: ready) }
            switch try await write(job, status: status, trigger: trigger) {
            case .unchanged, .skipped: break
            case .retryLater: if outcome == .finished { outcome = .modelBusy }
            case .stored(let made, let busy):
                ready.append(made)
                if busy, outcome == .finished { outcome = .modelBusy }
            case .transcriptsChanged: outcome = .transcriptsChanged
            case .stopped(let reason): return RecapRunResult(outcome: reason, ready: ready)
            }
        }
        return RecapRunResult(outcome: outcome, ready: ready)
    }

    /// Whether any due run is missing or out of date. It writes and generates nothing: the charging step asks it
    /// when the deadline passed before recap work could start. Privacy that cannot be judged counts as work.
    public func needsWork() async throws -> Bool {
        if await ConversationPrivacy.isUnknown(marks) { return true }
        let due = try await jobs(at: now())
        guard !due.isEmpty else { return false }
        let status = await model?.status() ?? .unavailable(RecapWording.noOnDeviceModel)
        for job in due {
            try Task.checkCancellation()
            guard let existing = job.existing else { return true }
            guard let day = try? await read(job) else { continue }
            if !isCurrent(existing, job: job, day: day, status: status) { return true }
        }
        return false
    }

    private enum JobResult {
        case stored(RecapReady, busy: Bool)
        case unchanged, skipped, transcriptsChanged, retryLater
        case stopped(ConversationRunOutcome)
    }

    /// A day as one run reads it: the allowed passages said before the run was due, and their fingerprint.
    struct ReadDay: Sendable {
        var day: TodoDay
        var passages: [TodoPassage]
        var fingerprint: String
    }

    private func read(_ job: Job) async throws -> ReadDay {
        let day = try await TodoDay.read(job.occurrence.coveredDay, store: store, marks: marks, in: calendar.timeZone)
        // A same-day prompt caught up later still reads the day only up to when it was due.
        let passages = day.passages.filter { $0.date < job.occurrence.due }
        let fingerprint = RecapFingerprint.entry(kind: job.schedule.kind, prompt: job.schedule.prompt, day: job.occurrence.coveredDay,
                                                 timeZone: day.timeZone, passages: passages, digest: TodoDay.sha256)
        return ReadDay(day: day, passages: passages, fingerprint: fingerprint)
    }

    static func writer(kind: RecapKind, status: AskModelStatus) -> String {
        if case .ready(let destination) = status { return RecapWriterKey.model(destination.model, kind: kind) }
        return RecapWriterKey.extractive(kind)
    }

    private func isCurrent(_ existing: RecapEntry, job: Job, day: ReadDay, status: AskModelStatus) -> Bool {
        guard existing.fingerprint == day.fingerprint, existing.kind == job.schedule.kind else { return false }
        // A shorter recording can have identical passages. Rebuild from the public reading
        // even if cleanup never cleared the fingerprint of the old, withheld entry.
        for id in existing.body.recordings {
            guard let original = existing.body.provenance?[id]?.snapshot(of: id),
                  original == day.day.sources[id] else { return false }
        }
        if day.passages.isEmpty { return existing.state == .nothingToRecap }
        let hasModel: Bool
        if case .ready = status { hasModel = true } else { hasModel = false }
        return RecapWriterKey.isReusable(existing.writer, by: Self.writer(kind: job.schedule.kind, status: status),
                                         kind: job.schedule.kind, hasModel: hasModel)
    }

    private func write(_ job: Job, status: AskModelStatus, trigger: RecapTrigger) async throws -> JobResult {
        let read: ReadDay
        do {
            read = try await self.read(job)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            AILog.notice(.recaps, "recap day skipped", .error(AILog.ErrorKind(error)))
            return .skipped
        }
        if let stop = await check(read.day, recordings: nil) { return stop }
        if let existing = job.existing, isCurrent(existing, job: job, day: read, status: status) { return .unchanged }

        let written: RecapWritten
        let source = model ?? NoRecapModel()
        switch job.schedule.kind {
        case .recap:
            written = try await RecapWriter.recap(read.passages, status: status, source: source, background: background,
                                                  isAction: { ExtractiveActionItems.isAction($0) }, digest: TodoDay.sha256)
        case .prompt:
            written = try await RecapWriter.prompt(job.schedule.prompt, passages: read.passages, day: job.occurrence.coveredDay,
                                                   timeZone: read.day.timeZone, status: status, source: source, background: background)
        }
        try Task.checkCancellation()
        // Wait for an answer before creating a prompt entry or consuming its announcement.
        if written.retryLater && job.schedule.kind == .prompt { return .retryLater }
        // Nothing the entry holds may come from a recording the day was not read with: a model answer naming one is a
        // bug, and is never stored.
        var body = written.body
        let used = body.recordings
        var originals: [String: AskSourceProvenance] = [:]
        for passage in read.passages where used.contains(passage.recordingID) {
            let id = passage.recordingID
            guard originals[id] == nil, let source = read.day.sources[id] else { continue }
            originals[id] = AskSourceProvenance(revision: passage.recordingRevision, version: passage.sourceVersion,
                                                span: source.span, untrusted: source.untrusted)
        }
        guard originals.count == used.count else {
            AILog.notice(.recaps, "recap entry refused", .count(used.count - originals.count))
            return .skipped
        }
        body.provenance = originals
        let seen = privacyEpoch?.value
        if let stop = await check(read.day, recordings: Set(read.day.versions.keys)) { return stop }
        let date = now()
        let notify = trigger == .wake && job.existing == nil && job.isLatest
        let entry = RecapEntry(id: makeID(), scheduleID: job.schedule.id, occurrence: job.occurrence.key, kind: job.schedule.kind,
                               title: job.existing?.title ?? job.schedule.title, prompt: job.schedule.prompt, coveredDay: job.occurrence.coveredDay,
                               due: job.occurrence.due, created: date, updated: date, trigger: trigger, state: written.state,
                               writer: written.writer, modelID: written.modelID, fingerprint: read.fingerprint,
                               notifyPending: notify, body: body)
        let stored: RecapStored
        do {
            stored = try await recaps.storeRecapEntry(entry, stillCurrent: unchanged(since: seen))
        } catch is RecapRunDeleted {
            return .skipped
        } catch is TodoPrivacyChanged {
            return .stopped(.privacyChanged)
        }
        if !written.retryLater { progress.recordCommit() }
        let made = RecapReady(entryID: stored.id, scheduleID: job.schedule.id, occurrence: job.occurrence.key, kind: job.schedule.kind,
                              added: stored.added, notify: notify && stored.added)
        return .stored(made, busy: written.retryLater)
    }

    /// Whether anything stops the run before an entry is written or stored (as the to-dos' check).
    private func check(_ day: TodoDay, recordings: Set<String>?) async -> JobResult? {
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

/// The model source when there is none: never asked, as the status it reports says.
struct NoRecapModel: RecapModelSource {
    func status() async -> AskModelStatus { .unavailable(RecapWording.noOnDeviceModel) }
    func stream(_ request: ModelRequest) -> AsyncThrowingStream<RoutedEvent, Error> {
        AsyncThrowingStream { $0.finish(throwing: ModelError.notConfigured) }
    }
}

/// Removes the text of history entries drawn from a recording that is now Private, as Keeper saves the mark (as
/// `TodoPrivacy` does for undecided suggestions). Marks that cannot judge now count every recording as Private, so
/// every entry's text drawn from a recording goes; the next run writes the runs still in the catch-up window again
/// from what is still allowed.
public enum RecapPrivacy {
    public static func removeTextNowPrivate(from recaps: any RecapStore, marks: any PrivacyMarks) async throws {
        let listed = try await recaps.recapEntryRecordings()
        guard !listed.isEmpty else { return }
        var marked: Set<String>
        if await ConversationPrivacy.isUnknown(marks) {
            marked = listed
        } else {
            marked = listed.filter { !PrivateMarkSet.isRecordingID($0) }
            let valid = listed.subtracting(marked)
            if !valid.isEmpty { marked.formUnion(await marks.privateRecordings(among: valid)) }
        }
        var removal = RecapRemoval(current: marked)
        if marked != listed {
            for entry in try await recaps.recapEntries() {
                await removal.include(entry.body, using: marks)
            }
        }
        guard !removal.recordings.isEmpty else { return }
        try await recaps.removeRecapText(removal)
    }
}
