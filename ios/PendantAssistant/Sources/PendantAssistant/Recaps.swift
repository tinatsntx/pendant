import Foundation
import PendantModels

// Phase 4b-1 of the parity plan (docs/keeper-ai-design.md §2.4, §18): the morning recap and the owner's scheduled
// prompts, kept in history. This file holds the pure types: the schedules, when each one is due (local time,
// daylight saving, missed runs), the history entries with their cited sources, the store protocol and Keeper's
// own wording. Everything here is tested on Linux. The store is `AssistantStore` (schema version 3); the
// charging step and the catch-up when Keeper opens are in PendantConversations (`RecapGenerator`).

/// What a schedule makes.
public enum RecapKind: String, Codable, Sendable, CaseIterable {
    /// The morning recap: a summary, highlights, to-dos, follow-ups and ways to improve, each citing its passages.
    case recap
    /// The owner's own prompt, answered from the covered day's passages with checked citations.
    case prompt
}

/// Which day a run reads.
public enum RecapCoverage: String, Codable, Sendable, CaseIterable {
    /// The day before the run's own date: a morning recap of yesterday.
    case previousDay
    /// The run's own date, up to when it runs: an evening prompt about today.
    case sameDay
}

/// What started a run.
public enum RecapTrigger: String, Codable, Sendable {
    /// A charging wake (`BGProcessingTask`), with Keeper closed or in the background.
    case wake
    /// Keeper came to the foreground and caught up a run it missed. Never announced.
    case open
}

/// One schedule: a morning recap or a prompt, at a local time on chosen weekdays.
public struct RecapSchedule: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var kind: RecapKind
    /// The owner's name for it. A recap's is Keeper's own unless renamed.
    public var title: String
    /// The prompt's text; empty for a recap.
    public var prompt: String
    /// Local time, 24-hour, in the phone's zone when it runs (`Calendar.current`), so 7:00 stays 7:00 across a
    /// daylight-saving change or a trip.
    public var hour: Int
    public var minute: Int
    /// `Calendar` weekdays, 1 (Sunday) to 7 (Saturday). Never empty.
    public var weekdays: Set<Int>
    public var coverage: RecapCoverage
    public var enabled: Bool
    public var created: Date
    public var updated: Date
    /// Runs due before this are never made: set when the schedule is made and whenever its time, days or day read
    /// change, so a schedule saved at 9:00 for 7:00 first runs tomorrow, and never back-fills the week before.
    public var start: Date

    public init(id: String, kind: RecapKind, title: String, prompt: String = "", hour: Int, minute: Int,
                weekdays: Set<Int> = RecapScheduleRules.everyDay, coverage: RecapCoverage = .previousDay, enabled: Bool = true,
                created: Date, updated: Date, start: Date) {
        self.id = id
        self.kind = kind
        self.title = title
        self.prompt = prompt
        self.hour = hour
        self.minute = minute
        self.weekdays = weekdays
        self.coverage = coverage
        self.enabled = enabled
        self.created = created
        self.updated = updated
        self.start = start
    }

    /// When it runs, without its title or prompt: what Keeper keeps outside the store to queue the next charging
    /// request while the store's file can't be opened (a locked iPhone).
    public var timing: RecapTiming {
        RecapTiming(scheduleID: id, hour: hour, minute: minute, weekdays: weekdays, coverage: coverage, start: start, enabled: enabled)
    }
}

/// When a schedule runs, and nothing else: no title and no prompt text.
public struct RecapTiming: Codable, Sendable, Equatable, Hashable {
    public var scheduleID: String
    public var hour: Int
    public var minute: Int
    public var weekdays: Set<Int>
    public var coverage: RecapCoverage
    public var start: Date
    public var enabled: Bool

    public init(scheduleID: String, hour: Int, minute: Int, weekdays: Set<Int>, coverage: RecapCoverage, start: Date, enabled: Bool) {
        self.scheduleID = scheduleID
        self.hour = hour
        self.minute = minute
        self.weekdays = weekdays
        self.coverage = coverage
        self.start = start
        self.enabled = enabled
    }
}

/// What a schedule may hold.
public enum RecapScheduleRules {
    public static let everyDay: Set<Int> = Set(1...7)
    public static let maximumTitle = 60
    public static let maximumPrompt = 1_000
    public static let maximumSchedules = 20

    /// The schedule as it may be stored: title and prompt on one line each, trimmed, or why it can't be.
    public static func checked(_ schedule: RecapSchedule, among others: [RecapSchedule]) throws -> RecapSchedule {
        var checked = schedule
        checked.title = TodoExtraction.tidy(schedule.title)
        checked.prompt = schedule.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !checked.title.isEmpty, checked.title.count <= maximumTitle else { throw RecapScheduleInvalid.title }
        switch checked.kind {
        case .recap:
            checked.prompt = ""
            // One morning recap: two would recap the same day twice.
            if others.contains(where: { $0.kind == .recap && $0.id != schedule.id }) { throw RecapScheduleInvalid.secondRecap }
        case .prompt:
            guard !checked.prompt.isEmpty, checked.prompt.count <= maximumPrompt else { throw RecapScheduleInvalid.prompt }
        }
        guard (0...23).contains(checked.hour), (0...59).contains(checked.minute) else { throw RecapScheduleInvalid.time }
        guard !checked.weekdays.isEmpty, checked.weekdays.isSubset(of: everyDay) else { throw RecapScheduleInvalid.days }
        let count = others.filter { $0.id != schedule.id }.count + 1
        guard count <= maximumSchedules else { throw RecapScheduleInvalid.tooMany }
        return checked
    }
}

/// A schedule that can't be saved, and why.
public enum RecapScheduleInvalid: Error, Sendable, Equatable {
    case title, prompt, time, days, tooMany, secondRecap
}

/// No schedule or entry has this ID.
public struct RecapNotFound: Error, Sendable, Equatable {
    public var id: String
    public init(id: String) { self.id = id }
}

// MARK: When runs are due

/// One run of a schedule: its local date (the key that makes it one entry, however often it is triggered), when it
/// is due, and the day it reads.
public struct RecapOccurrence: Sendable, Equatable, Hashable {
    public var scheduleID: String
    /// `yyyy-MM-dd`, the local date it runs on.
    public var key: String
    public var due: Date
    /// `yyyy-MM-dd`, the day it reads.
    public var coveredDay: String

    public init(scheduleID: String, key: String, due: Date, coveredDay: String) {
        self.scheduleID = scheduleID
        self.key = key
        self.due = due
        self.coveredDay = coveredDay
    }
}

/// When schedules are due. Pure: the calendar (with its zone) is passed in, Keeper's is `Calendar.current`.
public enum RecapTimes {
    /// How far back a missed run is caught up, and how long a late transcript still updates an entry.
    public static let catchUpDays = 7

    /// Transcript keys use the Gregorian day in the phone's time zone, whatever calendar the phone displays.
    public static func localDay(_ date: Date, calendar: Calendar) -> String {
        RemindersCalendar.dayName(date, in: calendar)
    }

    /// The run of `timing` on the local day that starts at `dayStart`, or nil when that weekday isn't chosen. The
    /// time is built from the day's date and the schedule's hour and minute in the calendar's zone: on the day
    /// clocks go forward, a time the day skips runs at the next time it has; on the day they go back, a time it has
    /// twice runs once. The key is the day's date either way.
    public static func occurrence(of timing: RecapTiming, onDayStarting dayStart: Date, calendar: Calendar) -> RecapOccurrence? {
        guard timing.weekdays.contains(calendar.component(.weekday, from: dayStart)) else { return nil }
        let key = localDay(dayStart, calendar: calendar)
        let wanted = DateComponents(hour: timing.hour, minute: timing.minute, second: 0)
        guard var due = calendar.nextDate(after: dayStart.addingTimeInterval(-1), matching: wanted,
                                          matchingPolicy: .nextTime, repeatedTimePolicy: .first) else { return nil }
        // A time that lands on another date (a zone whose day starts late) runs at the day's first instant.
        if localDay(due, calendar: calendar) != key { due = dayStart }
        return RecapOccurrence(scheduleID: timing.scheduleID, key: key, due: due, coveredDay: coveredDay(key: key, coverage: timing.coverage))
    }

    /// Every run of `timing` due after `after` and up to `through`, oldest first, none before its `start`.
    public static func due(_ timing: RecapTiming, after: Date, through: Date, calendar: Calendar) -> [RecapOccurrence] {
        guard timing.enabled, through > after else { return [] }
        var found: [RecapOccurrence] = []
        var day = calendar.startOfDay(for: after)
        let last = calendar.startOfDay(for: through)
        // Bounded: a window longer than catch-up would read is never asked for, but a bad clock must not spin.
        var steps = 0
        while day <= last, steps <= catchUpDays + 2 {
            if let run = occurrence(of: timing, onDayStarting: day, calendar: calendar),
               run.due > after, run.due <= through, run.due >= timing.start {
                found.append(run)
            }
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = calendar.startOfDay(for: next)
            steps += 1
        }
        return found
    }

    /// The first run of `timing` after `after` (and not before its `start`), or nil when it is off.
    public static func next(_ timing: RecapTiming, after: Date, calendar: Calendar) -> RecapOccurrence? {
        guard timing.enabled else { return nil }
        var day = calendar.startOfDay(for: max(after, timing.start))
        for _ in 0...8 {
            if let run = occurrence(of: timing, onDayStarting: day, calendar: calendar), run.due > after, run.due >= timing.start {
                return run
            }
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { return nil }
            day = calendar.startOfDay(for: next)
        }
        return nil
    }

    /// The earliest next run of any schedule: when the next charging request may start.
    public static func nextDue(_ timings: [RecapTiming], after: Date, calendar: Calendar) -> Date? {
        timings.compactMap { next($0, after: after, calendar: calendar)?.due }.min()
    }

    /// The day a run on local date `key` reads.
    public static func coveredDay(key: String, coverage: RecapCoverage) -> String {
        switch coverage {
        case .sameDay: key
        case .previousDay: previousDay(before: key)
        }
    }

    /// The `yyyy-MM-dd` day before `day`.
    public static func previousDay(before day: String) -> String {
        guard let date = TodoDue.dayFormatter.date(from: day),
              let previous = Calendar.utc.date(byAdding: .day, value: -1, to: date) else { return day }
        return TodoDue.dayFormatter.string(from: previous)
    }
}

// MARK: History

/// The parts of a recap.
public enum RecapSection: String, Codable, Sendable, CaseIterable {
    case summary, highlights, todos, followUps, improvements
}

/// One line of a recap, with the passages it came from. Its text shows only while every source may be shown
/// (`RecapBook`).
public struct RecapItem: Codable, Sendable, Equatable {
    public var section: RecapSection
    public var text: String
    /// Never empty: an item no passage backs is never kept.
    public var sources: [TodoSource]
    /// A summary can draw on more recordings than it quotes. Keep these IDs for privacy checks and removal.
    var inputRecordings: Set<String> = []
    var recordings: Set<String> { inputRecordings.union(sources.map(\.recordingID)) }

    public init(section: RecapSection, text: String, sources: [TodoSource]) {
        self.section = section
        self.text = text
        self.sources = sources
    }
}

/// A checked citation in a prompt's answer, as "[n]" shows it.
public struct RecapCitation: Codable, Sendable, Equatable {
    public var number: Int
    public var source: TodoSource

    public init(number: Int, source: TodoSource) {
        self.number = number
        self.source = source
    }
}

/// A line shown under an entry.
public enum RecapNotice: String, Codable, Sendable, Equatable {
    /// More of the day was recorded than the on-device model can read at once: some passages weren't read.
    case partOfDay
    /// The answer has no citation Keeper could check.
    case notGrounded
    /// Parts drawn from a recording marked Private since were removed.
    case privateRemoved
    /// No on-device model could write this recap now, so Keeper picked lines from the transcript instead.
    case simplerMethod
}

/// What an entry holds. A recap has items; a prompt has an answer with citations, or passages offered instead.
public struct RecapBody: Codable, Sendable, Equatable {
    /// One transcript snapshot per input, including recordings the model did not quote.
    /// Older bodies without snapshots can still be read, but their text is withheld.
    public var provenance: [String: AskSourceProvenance]?
    public var items: [RecapItem]
    /// A prompt's answer as shown, checked citations as "[n]" and every other marker removed.
    public var answer: String?
    public var citations: [RecapCitation]
    /// Every recording whose text went to the model for `answer`: the answer shows only while all are allowed.
    public var answerSources: [String]
    /// Passages that hold the prompt's words, offered when the model couldn't answer.
    public var offered: [TodoSource]
    public var notices: [RecapNotice]
    /// Why no on-device model could answer (a prompt on iOS before 26, Apple Intelligence off).
    public var noModelReason: String?
    /// The prompt's words, for phrase search when no model could answer.
    public var searchQuery: String?

    public init(items: [RecapItem] = [], answer: String? = nil, citations: [RecapCitation] = [], answerSources: [String] = [],
                offered: [TodoSource] = [], notices: [RecapNotice] = [], noModelReason: String? = nil, searchQuery: String? = nil) {
        self.items = items
        self.answer = answer
        self.citations = citations
        self.answerSources = answerSources
        self.offered = offered
        self.notices = notices
        self.noModelReason = noModelReason
        self.searchQuery = searchQuery
    }

    /// Every recording the body draws on.
    public var recordings: Set<String> {
        var ids = Set(answerSources)
        for item in items { ids.formUnion(item.recordings) }
        ids.formUnion(citations.map(\.source.recordingID))
        ids.formUnion(offered.map(\.recordingID))
        return ids
    }

    /// Judge the original pages and time span independently of the transcript now saved under the ID.
    public func privateOriginals(using marks: any PrivacyMarks) async -> Set<String> {
        let ids = recordings
        var snapshots: [String: TranscriptSource] = [:]
        for id in ids { snapshots[id] = provenance?[id]?.snapshot(of: id) }
        let checked = await SourceCheck.filter([SourcedItem(sources: ids, value: 0)], marks: marks, snapshots: snapshots)
        return checked.privateRecordings.union(ids.subtracting(snapshots.keys))
    }

    /// The body without anything drawn from `marked`: items using one go, an answer any of whose recordings is
    /// one goes with its citations, and offered passages from one go. Marked `privateRemoved` when anything went.
    public func removing(_ marked: Set<String>) -> RecapBody {
        var body = self
        body.items = items.filter { $0.recordings.isDisjoint(with: marked) }
        if !Set(answerSources).union(citations.map(\.source.recordingID)).isDisjoint(with: marked) {
            body.answer = nil
            body.citations = []
            body.answerSources = []
            body.notices.removeAll { $0 == .notGrounded || $0 == .partOfDay }
        }
        body.offered = offered.filter { !marked.contains($0.recordingID) }
        let remaining = body.recordings
        body.provenance = provenance?.filter { remaining.contains($0.key) }
        if body != self, !body.notices.contains(.privateRemoved) { body.notices.append(.privateRemoved) }
        return body
    }
}

/// A currently Private recording affects every entry. An older reading affects only bodies
/// that used that reading, even if an entry was replaced while the marks were being checked.
public struct RecapRemoval: Sendable {
    private let current: Set<String>
    private var historical: [String: [AskSourceProvenance?]] = [:]

    public init(current: Set<String>) { self.current = current }

    public mutating func include(_ body: RecapBody, using marks: any PrivacyMarks) async {
        let blocked = await body.privateOriginals(using: marks)
        for id in blocked.subtracting(current) {
            let reading = body.provenance?[id]
            if historical[id]?.contains(reading) != true { historical[id, default: []].append(reading) }
        }
    }

    public var recordings: Set<String> { current.union(historical.keys) }

    public func applying(to body: RecapBody) -> RecapBody {
        body.removing(body.recordings.filter { id in
            current.contains(id) || historical[id]?.contains(body.provenance?[id]) == true
        })
    }
}

/// How an entry ended.
public enum RecapEntryState: String, Codable, Sendable, CaseIterable {
    /// A recap's items, or a prompt's answer.
    case ready
    /// The day has no passage that may be read: no recordings, or only Private ones. Which is never said.
    case nothingToRecap
    /// A prompt with no on-device model here: the reason, passages holding its words, and its words for phrase search.
    case noModel
    /// A prompt the on-device model declined or couldn't finish: passages holding its words, and its words for
    /// phrase search.
    case unanswered
}

/// One run's result, in history. One per schedule and local date: a late transcript or another trigger updates it
/// in place, never adds a second.
public struct RecapEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var scheduleID: String
    /// `RecapOccurrence.key`.
    public var occurrence: String
    public var kind: RecapKind
    /// The schedule's title and prompt when it ran, so history reads the same after the schedule changes or goes.
    public var title: String
    public var prompt: String
    public var coveredDay: String
    public var due: Date
    public var created: Date
    public var updated: Date
    /// What made it first. An update keeps it.
    public var trigger: RecapTrigger
    public var state: RecapEntryState
    /// `RecapWriterKey`: who wrote it, so a run with the model rewrites what the extractive engine wrote.
    public var writer: String
    /// The model that wrote it (`provider/model`), or nil.
    public var modelID: String?
    /// The fingerprint of the passages it read (`RecapFingerprint`); empty once Private text was removed, so it is
    /// written again.
    public var fingerprint: String
    /// A charging wake made it and the next slice's notification hasn't said so yet. Never set for a catch-up when
    /// Keeper opens, nor for an update.
    public var notifyPending: Bool
    public var body: RecapBody

    public init(id: String, scheduleID: String, occurrence: String, kind: RecapKind, title: String, prompt: String,
                coveredDay: String, due: Date, created: Date, updated: Date, trigger: RecapTrigger, state: RecapEntryState,
                writer: String, modelID: String? = nil, fingerprint: String, notifyPending: Bool = false, body: RecapBody) {
        self.id = id
        self.scheduleID = scheduleID
        self.occurrence = occurrence
        self.kind = kind
        self.title = title
        self.prompt = prompt
        self.coveredDay = coveredDay
        self.due = due
        self.created = created
        self.updated = updated
        self.trigger = trigger
        self.state = state
        self.writer = writer
        self.modelID = modelID
        self.fingerprint = fingerprint
        self.notifyPending = notifyPending
        self.body = body
    }
}

/// What storing an entry did.
public struct RecapStored: Sendable, Equatable {
    /// The entry's ID: its own when new, the stored one's when it updated a run already in history.
    public var id: String
    public var added: Bool

    public init(id: String, added: Bool) {
        self.id = id
        self.added = added
    }
}

/// A run that finished, for the next slice's notification (opt-in, delivery and tap routing are not in this slice).
/// It holds IDs and counts only, never transcript text.
public struct RecapReady: Sendable, Equatable, Codable {
    public var entryID: String
    public var scheduleID: String
    public var occurrence: String
    public var kind: RecapKind
    /// A new entry; false for an update (a late transcript, the model replacing the extractive engine).
    public var added: Bool
    /// A charging wake made today's run: the next slice may announce it. A catch-up when Keeper opens never is.
    public var notify: Bool

    public init(entryID: String, scheduleID: String, occurrence: String, kind: RecapKind, added: Bool, notify: Bool) {
        self.entryID = entryID
        self.scheduleID = scheduleID
        self.occurrence = occurrence
        self.kind = kind
        self.added = added
        self.notify = notify
    }
}

/// Who wrote an entry, as to-dos keep theirs (`TodoWriterKey`).
public enum RecapWriterKey {
    public static func model(_ ref: ModelRef, kind: RecapKind) -> String {
        "\(ref)#\(kind == .recap ? RecapExtraction.promptVersion : RecapPromptRun.promptVersion)"
    }

    /// The extractive recap's key, also stored when the model could not take part of the day now; for a prompt, the
    /// key of an entry no model answered.
    public static func extractive(_ kind: RecapKind) -> String {
        kind == .recap ? "extractive#\(RecapExtraction.extractiveVersion)" : "none#\(RecapPromptRun.promptVersion)"
    }

    /// Whether an entry stored under `stored` may stay with this run's writer: the same writer, or a model's while no
    /// model is available now.
    public static func isReusable(_ stored: String, by current: String, kind: RecapKind, hasModel: Bool) -> Bool {
        stored == current || (!hasModel && stored != extractive(kind))
    }
}

/// The passage digest covers audio offsets and words. A clock correction also changes the
/// time sent to the model and shown in citations, even when the audio offsets stay the same.
public enum RecapFingerprint {
    public static func entry(kind: RecapKind, prompt: String, day: String, timeZone: TimeZone, passages: [TodoPassage],
                             digest: (String) -> String) -> String {
        let lines = passages.map {
            "\($0.recordingID)\n\($0.ordinal)\n\($0.date.timeIntervalSinceReferenceDate.bitPattern)\n\($0.hash)"
        }
        return digest("recap-entry-2\n\(kind.rawValue)\n\(prompt)\n\(day)\n\(timeZone.identifier)\n" + lines.joined(separator: "\n"))
    }
}

/// The owner deleted this occurrence while a writer was preparing it.
public struct RecapRunDeleted: Error, Sendable {
    public init() {}
}

/// Where schedules and history are kept (`AssistantStore`; tests use an in-memory one). Every write is one
/// transaction.
public protocol RecapStore: Sendable {
    /// Every schedule, oldest first.
    func recapSchedules() async throws -> [RecapSchedule]
    /// Adds the schedule, or replaces the one with its ID.
    func saveRecapSchedule(_ schedule: RecapSchedule) async throws
    /// Removes the schedule. Its history stays.
    func deleteRecapSchedule(_ id: String) async throws
    /// Every entry, newest run first.
    func recapEntries() async throws -> [RecapEntry]
    func recapEntry(_ id: String) async throws -> RecapEntry?
    /// Adds the entry, or, when history holds one for the same schedule and occurrence, replaces that one's contents
    /// keeping its ID, when it was made, its trigger and whether it waits to be announced. `stillCurrent` is asked
    /// right before the commit; no means `TodoPrivacyChanged`, rolled back.
    @discardableResult
    func storeRecapEntry(_ entry: RecapEntry, stillCurrent: @escaping @Sendable () -> Bool) async throws -> RecapStored
    /// Deleting an entry retains only its schedule ID and local day to prevent regeneration.
    func deleteRecapEntry(_ id: String) async throws
    func deletedRecapRuns() async throws -> [String: Set<String>]
    /// The next slice's notification said so: these entries no longer wait to be announced.
    func markRecapsAnnounced(_ ids: Set<String>) async throws
    /// Every recording an entry draws on.
    func recapEntryRecordings() async throws -> Set<String>
    /// After a Private mark: removes from every entry what it draws from the affected readings,
    /// clearing its fingerprint so it is written again. The rows are read again inside the write. Returns how many
    /// entries changed.
    @discardableResult
    func removeRecapText(_ removal: RecapRemoval) async throws -> Int
}

extension RecapStore {
    @discardableResult
    public func removeRecapText(marked: Set<String>) async throws -> Int {
        try await removeRecapText(RecapRemoval(current: marked))
    }
}

// MARK: Wording

/// Keeper's own wording for recaps and scheduled prompts. None of it is taken from another product.
public enum RecapWording {
    public static let recapTitle = "Morning recap"
    public static let nothingToRecap = "Nothing from this day can be recapped: there were no recordings, or only Private ones."
    public static let noOnDeviceModel = "No on-device model is set up for scheduled prompts"
    public static let unanswered = "The on-device model couldn't answer this prompt. These passages hold its words, or search for them."
    public static let partOfDay = "Only part of the day fit, so some passages weren't read."
    public static let privateRemoved = "Parts drawn from recordings marked Private since were removed."
    public static let simplerMethod = "Picked from the transcript: no on-device model could write this recap."
    public static let heldBack = "Hidden while it can't be checked against your Private marks."
    public static let marksUnknown = "Private marks can't be checked right now, so recap text is hidden."
    public static let noLibrary = "Recaps start once Keeper has transcribed a recording."
    public static let couldNotOpen = "Recaps couldn't open just now. Try again in a moment."

    public static func noModel(_ reason: String) -> String {
        "Scheduled prompts are answered with Apple's on-device model, which can't run here: \(reason). These passages hold the prompt's words, or search for them."
    }

    public static func section(_ section: RecapSection) -> String {
        switch section {
        case .summary: "Summary"
        case .highlights: "Highlights"
        case .todos: "To-dos"
        case .followUps: "Follow-ups"
        case .improvements: "Ways to improve"
        }
    }

    public static func topics(_ words: [String]) -> String { "Talked about: " + words.joined(separator: ", ") }

    public static func notice(_ notice: RecapNotice) -> String {
        switch notice {
        case .partOfDay: partOfDay
        case .notGrounded: AskWording.notGrounded
        case .privateRemoved: privateRemoved
        case .simplerMethod: simplerMethod
        }
    }

    /// A notification's text for the runs a charging wake made, or nil when none should be announced. Counts only:
    /// no title, no prompt and no transcript-derived text (parity plan §1).
    public static func notification(for ready: [RecapReady]) -> String? {
        let announced = ready.filter(\.notify)
        guard !announced.isEmpty else { return nil }
        let recap = announced.contains { $0.kind == .recap }
        let prompts = Set(announced.filter { $0.kind == .prompt }.map(\.entryID)).count
        let promptText = prompts == 1 ? "1 scheduled prompt" : "\(prompts) scheduled prompts"
        switch (recap, prompts) {
        case (true, 0): return "Your morning recap is ready."
        case (true, _): return "Your morning recap and \(promptText) are ready."
        default: return prompts == 1 ? "1 scheduled prompt is ready." : "\(promptText) are ready."
        }
    }
}
