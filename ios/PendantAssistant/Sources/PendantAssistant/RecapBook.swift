import Foundation
import PendantModels

// Phase 4b-1: the engine the next slice's views draw recaps and scheduled prompts with. Schedules are added,
// changed, turned off and deleted here; history is read here, every line judged against the Private marks as they
// are now, so a recording marked Private after its entry was written never shows its words. Nothing here notifies,
// copies, shares or sends anything.

/// One line of a recap as shown now.
public struct RecapItemListing: Sendable, Equatable {
    public var section: RecapSection
    /// The line is hidden if any input is Private or cannot be judged. Each cited passage
    /// is checked separately, so a public quote can still show when another input is withheld.
    public var text: String?
    public var sources: [TodoSourceListing]
}

/// A checked citation as shown now.
public struct RecapCitationListing: Sendable, Equatable {
    public var number: Int
    public var source: TodoSourceListing
}

/// One history entry as shown now.
public struct RecapEntryListing: Sendable, Equatable, Identifiable {
    public var id: String
    public var scheduleID: String
    public var occurrence: String
    public var kind: RecapKind
    public var title: String
    /// The prompt as the owner wrote it: the owner's own words, never transcript text.
    public var prompt: String
    public var coveredDay: String
    public var due: Date
    public var created: Date
    public var updated: Date
    public var state: RecapEntryState
    public var items: [RecapItemListing]
    /// A prompt's answer, or nil while any recording it was written from is Private now or the marks can't judge.
    public var answer: String?
    public var citations: [RecapCitationListing]
    public var offered: [TodoSourceListing]
    public var notices: [RecapNotice]
    public var noModelReason: String?
    /// The prompt's words for phrase search (`noModel`, `unanswered`).
    public var searchQuery: String?
    /// Something was hidden now because a source is Private or the marks can't judge (`RecapWording.heldBack`).
    public var heldBack: Bool
    /// Why the marks can't judge now (`RecapWording.marksUnknown`), or nil.
    public var marksUnavailable: String?
    public var modelID: String?
}

/// Recaps and scheduled prompts for the next slice's views (design §18).
public struct RecapBook: Sendable {
    public var store: any RecapStore
    public var index: any PassageIndexReading
    public var marks: any PrivacyMarks
    /// The phone's calendar and zone: schedules run at local time.
    public var calendar: Calendar
    public var now: @Sendable () -> Date
    public var makeID: @Sendable () -> String

    public init(store: any RecapStore, index: any PassageIndexReading, marks: any PrivacyMarks, calendar: Calendar,
                now: @escaping @Sendable () -> Date = { Date() }, makeID: @escaping @Sendable () -> String = { UUID().uuidString }) {
        self.store = store
        self.index = index
        self.marks = marks
        self.calendar = calendar
        self.now = now
        self.makeID = makeID
    }

    // MARK: Schedules

    public func schedules() async throws -> [RecapSchedule] { try await store.recapSchedules() }

    public func timings() async throws -> [RecapTiming] { try await schedules().map(\.timing) }

    /// When the next run of any schedule is due, or nil when none is on.
    public func nextDue() async throws -> Date? {
        RecapTimes.nextDue(try await timings(), after: now(), calendar: calendar)
    }

    /// The morning recap, at 7:00 every day unless given, reading the day before. There is at most one.
    @discardableResult
    public func addRecap(hour: Int = 7, minute: Int = 0, weekdays: Set<Int> = RecapScheduleRules.everyDay,
                         title: String = RecapWording.recapTitle) async throws -> RecapSchedule {
        let date = now()
        return try await save(RecapSchedule(id: makeID(), kind: .recap, title: title, hour: hour, minute: minute, weekdays: weekdays,
                                            coverage: .previousDay, created: date, updated: date, start: date))
    }

    /// A scheduled prompt, answered from the covered day's passages.
    @discardableResult
    public func addPrompt(title: String, prompt: String, hour: Int, minute: Int, weekdays: Set<Int> = RecapScheduleRules.everyDay,
                          coverage: RecapCoverage = .sameDay) async throws -> RecapSchedule {
        let date = now()
        return try await save(RecapSchedule(id: makeID(), kind: .prompt, title: title, prompt: prompt, hour: hour, minute: minute,
                                            weekdays: weekdays, coverage: coverage, created: date, updated: date, start: date))
    }

    /// Saves the owner's changes. A new prompt, time, weekday set or coverage start the schedule afresh from now, so a
    /// change never back-fills runs it would have made before; a run already in history stays.
    @discardableResult
    public func update(_ schedule: RecapSchedule) async throws -> RecapSchedule {
        let existing = try await schedules()
        guard let stored = existing.first(where: { $0.id == schedule.id }) else { throw RecapNotFound(id: schedule.id) }
        var changed = schedule
        changed.kind = stored.kind
        changed.created = stored.created
        changed.updated = now()
        let retimed = (changed.hour, changed.minute, changed.weekdays, changed.coverage) != (stored.hour, stored.minute, stored.weekdays, stored.coverage)
        let newPrompt = changed.kind == .prompt && changed.prompt.trimmingCharacters(in: .whitespacesAndNewlines) != stored.prompt
        changed.start = retimed || newPrompt || (changed.enabled && !stored.enabled) ? changed.updated : stored.start
        return try await save(changed, among: existing)
    }

    /// Turns a schedule off or on. Turned on, it starts from now: runs missed while it was off are not made.
    public func setEnabled(_ id: String, _ enabled: Bool) async throws {
        guard var schedule = try await schedules().first(where: { $0.id == id }) else { throw RecapNotFound(id: id) }
        schedule.enabled = enabled
        try await update(schedule)
    }

    /// Removes the schedule. Its entries stay in history until deleted.
    public func deleteSchedule(_ id: String) async throws { try await store.deleteRecapSchedule(id) }

    @discardableResult
    func save(_ schedule: RecapSchedule, among existing: [RecapSchedule]? = nil) async throws -> RecapSchedule {
        let others: [RecapSchedule]
        if let existing { others = existing } else { others = try await schedules() }
        let checked = try RecapScheduleRules.checked(schedule, among: others)
        try await store.saveRecapSchedule(checked)
        return checked
    }

    // MARK: History

    /// Every entry, newest run first, judged now.
    public func history() async throws -> [RecapEntryListing] {
        let entries = try await store.recapEntries()
        var listings: [RecapEntryListing] = []
        for entry in entries { listings.append(await listing(entry)) }
        return listings
    }

    /// One entry judged now, or nil when it is gone.
    public func entry(_ id: String) async throws -> RecapEntryListing? {
        guard let entry = try await store.recapEntry(id) else { return nil }
        return await listing(entry)
    }

    public func deleteEntry(_ id: String) async throws { try await store.deleteRecapEntry(id) }

    /// Entries a charging wake made that the next slice's notification hasn't announced: IDs and counts only.
    public func pendingAnnouncements() async throws -> [RecapReady] {
        try await store.recapEntries().filter(\.notifyPending).map {
            RecapReady(entryID: $0.id, scheduleID: $0.scheduleID, occurrence: $0.occurrence, kind: $0.kind, added: true, notify: true)
        }
    }

    public func markAnnounced(_ ids: Set<String>) async throws { try await store.markRecapsAnnounced(ids) }

    /// `entry` as shown now. With marks that can't judge, no line, answer or quote of it shows.
    public func listing(_ entry: RecapEntry) async -> RecapEntryListing {
        let cantJudge = await marks.unavailable()
        var heldBack = false
        var items: [RecapItemListing] = []
        let ids = entry.body.recordings
        let original = await entry.body.privateOriginals(using: marks)
        let current = await SourceCheck.filter([SourcedItem(sources: ids, value: 0)], marks: marks)
        let blocked = cantJudge == nil ? original.union(current.privateRecordings) : ids
        func sourcesForDisplay(_ sources: [TodoSource]) async -> [TodoSourceListing] {
            let rows = await TodoBook.listings(sources, index: index, marks: marks)
            return rows.map { row in
                guard blocked.contains(row.source.recordingID) || row.content == .timeOnly else { return row }
                var source = row.source
                source.quote = ""
                return TodoSourceListing(source: source, content: .timeOnly)
            }
        }
        for item in entry.body.items {
            let sources = await sourcesForDisplay(item.sources)
            let allowed = item.recordings.isDisjoint(with: blocked) && !item.sources.isEmpty
                && sources.allSatisfy { $0.content != .timeOnly }
            if !allowed { heldBack = true }
            items.append(RecapItemListing(section: item.section, text: allowed ? item.text : nil, sources: sources))
        }
        var answer: String?
        var citations: [RecapCitationListing] = []
        if let text = entry.body.answer {
            let used = Set(entry.body.answerSources).union(entry.body.citations.map(\.source.recordingID))
            if !used.isEmpty, used.isDisjoint(with: blocked) {
                let judged = await TodoBook.listings(entry.body.citations.map(\.source), index: index, marks: marks)
                // The passage snapshots can disagree even when their recording IDs passed the first check.
                if judged.allSatisfy({ $0.content != .timeOnly }) {
                    answer = text
                    citations = zip(entry.body.citations, judged).map { RecapCitationListing(number: $0.number, source: $1) }
                }
            }
            if answer == nil { heldBack = true }
        }
        let offered = await sourcesForDisplay(entry.body.offered)
        if offered.contains(where: { $0.content == .timeOnly }) { heldBack = true }
        return RecapEntryListing(id: entry.id, scheduleID: entry.scheduleID, occurrence: entry.occurrence, kind: entry.kind,
                                 title: entry.title, prompt: entry.prompt, coveredDay: entry.coveredDay, due: entry.due,
                                 created: entry.created, updated: entry.updated, state: entry.state, items: items, answer: answer,
                                 citations: citations, offered: offered, notices: entry.body.notices,
                                 noModelReason: entry.body.noModelReason, searchQuery: entry.body.searchQuery, heldBack: heldBack,
                                 marksUnavailable: cantJudge, modelID: entry.modelID)
    }
}
