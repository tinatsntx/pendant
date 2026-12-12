import Foundation
import PendantModels

// Phase 4b-2 of the parity plan (docs/keeper-ai-design.md §2.4, §19): what the Recaps screens show, on the 4b-1
// engine (`RecapBook`). Everything the screens decide is here and pure, tested on Linux: the pages, the history rows,
// an entry as its page shows it (sections, answer and citation numbers, offered passages, notices, why a part is
// hidden), what shows while a read is stale, the schedule list and the schedule editor's draft and checks. The app's
// views only draw it. Nothing here copies, shares, notifies or sends anything (#32 is off).

/// A page the Recaps screens push on Today's navigation stack.
public enum RecapRoute: Hashable, Sendable {
    /// Every entry, newest run first.
    case history
    /// One entry, by its opaque ID.
    case entry(String)
    /// The morning recap, the scheduled prompts and the recap alerts switch.
    case schedules
    /// `Destination.passage(recordingID:offset:)`, through the same recording view and player as Today, Search, Ask's
    /// citations and the Reminders tab's sources.
    case passage(recordingID: String, offset: TimeInterval)
    /// Today's phrase search over transcripts, opened with these words (a prompt no model answered).
    case search(String)

    /// The recording opened at `link`'s passage: every play button in the Recaps screens goes here.
    public static func playing(_ link: PassageLink) -> RecapRoute {
        .passage(recordingID: link.recordingID, offset: link.offset)
    }

    /// The recording opened at a source row's passage, only while the row may play (`RecapEntryContent.plays`): a
    /// row shown with its time only has no play button.
    public static func playing(_ row: RemindersSourceRow) -> RecapRoute? {
        guard RecapEntryContent.plays(row), case let .passage(id, offset) = row.route else { return nil }
        return .passage(recordingID: id, offset: offset)
    }

    /// The pages a tap on a recap alert opens on top of whatever Today shows: the history, then the entry when the
    /// alert names one. Appended, never replacing the pages already open, so an edit in progress is never lost.
    public static func pages(for alert: RecapAlertRoute) -> [RecapRoute] {
        switch alert {
        case .history: [.history]
        case .entry(let id): [.history, .entry(id)]
        }
    }
}

// MARK: History

/// One row of the history list. Only the owner's title (or Keeper's own for the morning recap), the day it covers,
/// when it ran and a status line in Keeper's words: never a line, an answer or a quote.
public struct RecapHistoryRow: Sendable, Equatable, Identifiable {
    public var id: String
    public var kind: RecapKind
    /// The schedule's title when it ran: the owner's own words, never transcript text.
    public var title: String
    public var coveredDay: String
    public var due: Date
    /// What the entry holds, or why not, in Keeper's words.
    public var status: String

    public init(_ listing: RecapEntryListing) {
        id = listing.id
        kind = listing.kind
        title = listing.title
        coveredDay = listing.coveredDay
        due = listing.due
        status = RecapScreenWording.status(of: listing)
    }
}

extension RecapBook {
    /// Every entry, newest run first, judged now (`history()`). While the marks can't judge (a day marked and the
    /// privacy index stale: a cold launch, just after unlocking, after a page synced), `refresh` brings the index up
    /// to date first, as the Reminders tab and Today's cards do, so the marks don't hide every line needlessly.
    public func history(refreshingIndex refresh: @Sendable () async -> Void) async throws -> [RecapEntryListing] {
        if await marks.unavailable() != nil { await refresh() }
        let rows = try await history()
        guard let reason = await marks.unavailable() else { return rows }
        return rows.map { $0.waitingForMarks(reason) }
    }

    /// One entry judged now, the privacy index brought up to date first as for `history(refreshingIndex:)`.
    public func lookUp(_ id: String, refreshingIndex refresh: @Sendable () async -> Void) async throws -> RecapEntryLookup {
        if await marks.unavailable() != nil { await refresh() }
        guard let listing = try await entry(id) else { return .gone }
        if let reason = await marks.unavailable() { return .found(listing.waitingForMarks(reason)) }
        return .found(listing)
    }
}

/// An entry looked up by ID: found and judged now, or not in history (deleted, or an ID it never had).
public enum RecapEntryLookup: Sendable, Equatable {
    case found(RecapEntryListing)
    case gone
}

extension RecapEntryListing {
    /// A sync can invalidate the index between judging two sources. Hide the whole read until it can retry.
    fileprivate func waitingForMarks(_ reason: String) -> Self {
        var copy = withheld
        copy.marksUnavailable = marksUnavailable ?? reason
        return copy
    }

    /// The entry as it may show while the Private marks have moved past the read, Keeper has left the foreground or
    /// recaps changed since: no line, answer, citation or quote, every source its time only, until a read under the
    /// current marks lands. The owner's title and prompt, the dates and the notices stay.
    public var withheld: RecapEntryListing {
        var copy = self
        copy.items = items.map { item in
            RecapItemListing(section: item.section, text: nil, sources: item.sources.map(\.timeOnly))
        }
        let hadAnswer = answer != nil
        copy.answer = nil
        copy.citations = []
        copy.offered = offered.map(\.timeOnly)
        copy.heldBack = heldBack || hadAnswer || !items.isEmpty || !offered.isEmpty
        return copy
    }
}

extension TodoSourceListing {
    /// Its time only, as a Private recording's source shows.
    var timeOnly: TodoSourceListing {
        var source = source
        source.quote = ""
        return TodoSourceListing(source: source, content: .timeOnly)
    }
}

extension RemindersRead where Value == [RecapEntryListing] {
    /// The history as it may show under privacy revision `current`: every entry withheld while the read is stale.
    public func shown(revision current: Int) -> [RecapEntryListing]? {
        guard let value else { return nil }
        return isStale(revision: current) ? value.map(\.withheld) : value
    }
}

/// What an entry's page shows now.
public enum RecapEntryScreen: Sendable, Equatable {
    /// Nothing read yet under any marks: a spinner, never an older entry's words.
    case loading
    /// A read under the current marks found no such entry: deleted, or an alert for an entry that is gone.
    case gone
    case shown(RecapEntryContent)
}

extension RemindersRead where Value == RecapEntryLookup {
    /// The entry's page under privacy revision `current`. A stale read shows the entry withheld (its words wait for a
    /// read under the current marks); only a read under the current marks may say it is gone.
    public func screen(revision current: Int) -> RecapEntryScreen {
        guard let value else { return .loading }
        let stale = isStale(revision: current)
        switch value {
        case .gone: return stale ? .loading : .gone
        case .found(let listing): return .shown(RecapEntryContent(stale ? listing.withheld : listing, privacyKnown: !stale))
        }
    }
}

// MARK: An entry's page

/// An entry as its page draws it: the parts of a recap with their sources, or a prompt's answer with its numbered
/// citations, the passages offered instead, the notices and why anything is hidden, each in Keeper's words.
public struct RecapEntryContent: Sendable, Equatable {
    /// One part of a recap: summary, highlights, to-dos, follow-ups or ways to improve, in that order.
    public struct Part: Sendable, Equatable, Identifiable {
        public var section: RecapSection
        public var title: String
        public var lines: [Line]
        public var id: RecapSection { section }
    }

    /// One line of a recap. `text` is nil while it is hidden; its sources show as `RemindersSourceRow`s.
    public struct Line: Sendable, Equatable {
        public var text: String?
        public var sources: [RemindersSourceRow]
    }

    /// A checked citation: "[n]" and its source.
    public struct Citation: Sendable, Equatable {
        public var number: Int
        public var source: RemindersSourceRow
    }

    public var kind: RecapKind
    public var title: String
    /// The owner's own words: shown for a prompt, never transcript text.
    public var prompt: String
    public var coveredDay: String
    /// The day it read was the day it ran, up to when it ran (an evening prompt about today).
    public var coversUpToRun: Bool
    public var due: Date
    /// When it was first written, and when last rewritten (a late transcript, the model replacing the simpler method).
    public var created: Date
    public var updated: Date
    public var parts: [Part]
    /// A prompt's answer as stored, citation numbers as "[n]"; nil while hidden or when there is none.
    public var answer: String?
    public var citations: [Citation]
    /// Passages holding the prompt's words, offered when no model answered.
    public var offered: [RemindersSourceRow]
    /// Why the entry has no recap or answer, or what happened instead, in Keeper's words.
    public var stateMessage: String?
    /// Who wrote it: Apple's on-device model, or nil (the simpler method says so in `notices`).
    public var origin: String?
    public var notices: [String]
    /// The prompt's words for phrase search, when no model answered.
    public var searchQuery: String?
    /// Something is hidden now, and why, as far as the marks could tell.
    public var heldBackNote: String?
    /// The marks can't judge now: no line, answer or quote shows.
    public var marksNote: String?

    public init(_ listing: RecapEntryListing, privacyKnown: Bool) {
        let known = privacyKnown && listing.marksUnavailable == nil
        func rows(_ sources: [TodoSourceListing]) -> [RemindersSourceRow] {
            sources.map { RemindersSourceRow($0, privacyKnown: known) }
        }
        kind = listing.kind
        title = listing.title
        prompt = listing.kind == .prompt ? listing.prompt : ""
        coveredDay = listing.coveredDay
        coversUpToRun = listing.coveredDay == listing.occurrence
        due = listing.due
        created = listing.created
        updated = listing.updated
        parts = RecapSection.allCases.compactMap { section in
            let lines = listing.items.filter { $0.section == section }.map { Line(text: $0.text, sources: rows($0.sources)) }
            return lines.isEmpty ? nil : Part(section: section, title: RecapWording.section(section), lines: lines)
        }
        answer = listing.answer
        citations = listing.citations.map { Citation(number: $0.number, source: RemindersSourceRow($0.source, privacyKnown: known)) }
        offered = rows(listing.offered)
        notices = listing.notices.map(RecapWording.notice)
        searchQuery = listing.state == .noModel || listing.state == .unanswered ? listing.searchQuery : nil
        origin = listing.modelID.map(RecapScreenWording.origin)
        marksNote = known ? nil : (listing.marksUnavailable == nil ? RecapScreenWording.checkingMarks : RecapWording.marksUnknown)
        heldBackNote = listing.heldBack ? (known ? RecapScreenWording.heldBack : RecapScreenWording.waitingForMarks) : nil
        stateMessage = RecapScreenWording.stateMessage(of: listing, offered: !listing.offered.isEmpty,
                                                       searchable: searchQuery != nil, known: known)
    }

    /// A source row plays its recording only while it is public: its quote shows, or it changed since. A row shown
    /// with its time only (Private now, or waiting for the marks) has no play button.
    public static func plays(_ row: RemindersSourceRow) -> Bool { row.quote != nil || row.changed }
}

// MARK: Schedules

/// The schedule list: the one morning recap, the scheduled prompts, and what can still be added.
public struct RecapScheduleBoard: Sendable, Equatable {
    public var recap: RecapSchedule?
    public var prompts: [RecapSchedule]
    public var canAddRecap: Bool
    public var canAddPrompt: Bool

    public init(_ schedules: [RecapSchedule]) {
        recap = schedules.first { $0.kind == .recap }
        prompts = schedules.filter { $0.kind == .prompt }
        let room = schedules.count < RecapScheduleRules.maximumSchedules
        canAddRecap = recap == nil && room
        canAddPrompt = room
    }

    public var isEmpty: Bool { recap == nil && prompts.isEmpty }
    public var all: [RecapSchedule] { (recap.map { [$0] } ?? []) + prompts }
    public func schedule(_ id: String) -> RecapSchedule? { all.first { $0.id == id } }
}

/// The schedule editor's fields as the owner changes them. A field the owner left alone follows the schedule as it is
/// read again and is never written back over it; the time is saved back as stored until its picker is changed, so a
/// time the picker can't show as stored is never rewritten.
public struct RecapScheduleDraft: Sendable, Equatable {
    /// The schedule edited, or nil for a new one.
    public let id: String?
    public let kind: RecapKind
    public var title: String
    public var prompt: String
    /// What the time picker shows: the stored hour and minute on a fixed reference day in the phone's zone.
    public var time: Date
    public var weekdays: Set<Int>
    public var coverage: RecapCoverage
    public var enabled: Bool
    private var seedTitle: String
    private var seedPrompt: String
    private var seedTime: Date
    private var seedWeekdays: Set<Int>
    private var seedCoverage: RecapCoverage
    private var seedEnabled: Bool
    private var storedHour: Int
    private var storedMinute: Int

    /// A new schedule: the morning recap at 7:00 every day, reading the day before; a prompt at 21:00 every day,
    /// reading the same day.
    public init(new kind: RecapKind, in calendar: Calendar) {
        let hour = kind == .recap ? 7 : 21
        self.init(id: nil, kind: kind, title: kind == .recap ? RecapWording.recapTitle : "", prompt: "", hour: hour, minute: 0,
                  weekdays: RecapScheduleRules.everyDay, coverage: kind == .recap ? .previousDay : .sameDay, enabled: true,
                  calendar: calendar)
    }

    /// The draft of a stored schedule.
    public init(_ schedule: RecapSchedule, in calendar: Calendar) {
        self.init(id: schedule.id, kind: schedule.kind, title: schedule.title, prompt: schedule.prompt, hour: schedule.hour,
                  minute: schedule.minute, weekdays: schedule.weekdays, coverage: schedule.coverage, enabled: schedule.enabled,
                  calendar: calendar)
    }

    private init(id: String?, kind: RecapKind, title: String, prompt: String, hour: Int, minute: Int, weekdays: Set<Int>,
                 coverage: RecapCoverage, enabled: Bool, calendar: Calendar) {
        self.id = id
        self.kind = kind
        self.title = title
        self.prompt = prompt
        time = Self.pickerDate(hour: hour, minute: minute, in: calendar)
        self.weekdays = weekdays
        self.coverage = coverage
        self.enabled = enabled
        seedTitle = title
        seedPrompt = prompt
        seedTime = time
        seedWeekdays = weekdays
        seedCoverage = coverage
        seedEnabled = enabled
        storedHour = hour
        storedMinute = minute
    }

    /// The hour and minute on 2 January 2001, a day with no daylight-saving change in the zones Keeper is used in, in
    /// `calendar`'s zone.
    public static func pickerDate(hour: Int, minute: Int, in calendar: Calendar) -> Date {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        return gregorian.date(from: DateComponents(year: 2001, month: 1, day: 2, hour: hour, minute: minute))
            ?? Date(timeIntervalSinceReferenceDate: Double(hour * 3600 + minute * 60))
    }

    public var titleTouched: Bool { title != seedTitle }
    public var promptTouched: Bool { prompt != seedPrompt }
    public var timeTouched: Bool { time != seedTime }
    public var weekdaysTouched: Bool { weekdays != seedWeekdays }
    public var coverageTouched: Bool { coverage != seedCoverage }
    public var enabledTouched: Bool { enabled != seedEnabled }
    /// Whether anything differs from the schedule as last read: Cancel then asks before throwing it away.
    public var hasEdits: Bool {
        titleTouched || promptTouched || timeTouched || weekdaysTouched || coverageTouched || enabledTouched
    }

    /// The hour and minute to save: the stored ones while the picker is untouched, else what it shows.
    public func hourAndMinute(in calendar: Calendar) -> (hour: Int, minute: Int) {
        guard timeTouched else { return (storedHour, storedMinute) }
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        let parts = gregorian.dateComponents([.hour, .minute], from: time)
        return (parts.hour ?? storedHour, parts.minute ?? storedMinute)
    }

    /// Turns a weekday (1 Sunday ... 7 Saturday) on or off.
    public mutating func toggle(weekday: Int) {
        guard RecapScheduleRules.everyDay.contains(weekday) else { return }
        if weekdays.contains(weekday) { weekdays.remove(weekday) } else { weekdays.insert(weekday) }
    }

    /// Follows the schedule as read again: every field the owner left alone takes its stored value; an edited field
    /// keeps the owner's edit, compared from now on with what was read.
    public mutating func follow(_ latest: RecapSchedule, in calendar: Calendar) {
        guard latest.id == id else { return }
        if !titleTouched { title = latest.title }
        if !promptTouched { prompt = latest.prompt }
        if !weekdaysTouched { weekdays = latest.weekdays }
        if !coverageTouched { coverage = latest.coverage }
        if !enabledTouched { enabled = latest.enabled }
        let latestTime = Self.pickerDate(hour: latest.hour, minute: latest.minute, in: calendar)
        if !timeTouched { time = latestTime }
        seedTitle = latest.title
        seedPrompt = latest.prompt
        seedTime = latestTime
        seedWeekdays = latest.weekdays
        seedCoverage = latest.coverage
        seedEnabled = latest.enabled
        storedHour = latest.hour
        storedMinute = latest.minute
    }

    /// The schedule to save onto `latest` (the stored one, or nil for a new one): the owner's edits, and `latest`'s
    /// own values for every field left alone. Its dates are the book's to set.
    public func schedule(onto latest: RecapSchedule?, in calendar: Calendar, now: Date) -> RecapSchedule {
        let (hour, minute) = hourAndMinute(in: calendar)
        guard var schedule = latest else {
            return RecapSchedule(id: id ?? "", kind: kind, title: title, prompt: prompt, hour: hour, minute: minute, weekdays: weekdays,
                                 coverage: kind == .recap ? .previousDay : coverage, enabled: enabled, created: now, updated: now, start: now)
        }
        if titleTouched { schedule.title = title }
        if promptTouched { schedule.prompt = prompt }
        if timeTouched {
            schedule.hour = hour
            schedule.minute = minute
        }
        if weekdaysTouched { schedule.weekdays = weekdays }
        if coverageTouched, schedule.kind == .prompt { schedule.coverage = coverage }
        if enabledTouched { schedule.enabled = enabled }
        return schedule
    }

    /// Why it can't be saved as it stands among `others`, checked as the store will check it; nil when it can.
    public func problem(among others: [RecapSchedule], in calendar: Calendar) -> RecapScheduleInvalid? {
        let latest = id.flatMap { id in others.first { $0.id == id } }
        let candidate = schedule(onto: latest, in: calendar, now: Date(timeIntervalSinceReferenceDate: 0))
        do {
            _ = try RecapScheduleRules.checked(candidate, among: others)
            return nil
        } catch let invalid as RecapScheduleInvalid {
            return invalid
        } catch {
            return nil
        }
    }

    /// How many characters the title and prompt hold, as the store counts them, for the counters under each field.
    public var titleCount: Int { TodoExtraction.tidy(title).count }
    public var promptCount: Int { prompt.trimmingCharacters(in: .whitespacesAndNewlines).count }
}

// MARK: Wording

/// The Recaps screens' words: Keeper's own, never another product's.
public enum RecapScreenWording {
    public static let screenTitle = "Recaps"
    public static let historyTitle = "Recaps"
    public static let schedulesTitle = "Schedules"
    public static let todayButton = "Recaps"

    public static let loading = "Opening Recaps"
    public static let couldNotRead = "Your recaps couldn't be read just now."
    public static let couldNotSave = "That change couldn't be saved. Try again."
    public static let locked = "Unlock your iPhone to read your recaps."
    public static let goneTitle = "Not in Your History"
    public static let goneMessage = "This entry was deleted, or it is no longer in your recap history."

    public static let emptyHistoryTitle = "No Recaps Yet"
    public static let emptyHistoryWithSchedules = "Entries appear here after their scheduled time, once your iPhone has charged or the next time you open Keeper."
    public static let emptyHistoryNoSchedules = "Turn on the morning recap or add a scheduled prompt in Schedules. Their entries are kept here."
    public static let noSchedulesTitle = "No Schedules"
    public static let noSchedulesMessage = "The morning recap reads the day before: a summary, highlights, to-dos, follow-ups and ways to improve. A scheduled prompt asks your own question about the day. Both run on this iPhone."

    public static let timingNote = "Keeper writes each entry while your iPhone is charging, as close to its time as iOS allows, so it can come later than scheduled. A run missed while Keeper wasn't woken appears quietly the next time you open Keeper. Everything is written on this iPhone."
    public static let recapNote = "One morning recap reads the whole day before. It is written by Apple's on-device model when it can run here, or picked from the transcript."
    public static let promptNote = "Answered on this iPhone from the day's recordings, with the passages it cites. Recordings marked Private are left out."

    public static let checkingMarks = "Recap text is hidden until Keeper has checked your Private marks."
    public static let heldBack = "Some parts are hidden: a recording they came from is Private now, or Keeper can't check it."
    public static let waitingForMarks = "Some parts are hidden until Keeper has checked your Private marks."
    public static let hiddenLine = "Hidden for now."
    public static let hiddenAnswer = "The answer is hidden: a recording it was written from is Private now, or Keeper can't check it."
    public static let searchButton = "Search your transcripts"
    public static let offeredHeader = "Passages with the prompt's words"
    public static let answerHeader = "Answer"
    public static let citationsHeader = "Cited passages"
    public static let promptHeader = "Prompt"

    public static let deleteEntryTitle = "Delete this entry?"
    public static let deleteEntryMessage = "Deletes this entry from your recap history. Keeper won't write this run again. Your recordings aren't touched."
    public static let deleteScheduleTitle = "Delete this schedule?"
    public static let deleteScheduleMessage = "Deletes this schedule. Entries it already wrote stay in your history until you delete them."
    public static let discardTitle = "Discard your changes?"
    public static let scheduleGone = "This schedule was deleted, so these changes can't be saved."
    public static let timeFooter = "Local time on this iPhone: when you travel, it follows the iPhone's time zone."
    public static let reenableNote = "Turned back on, it starts from now: runs missed while it was off aren't written."

    public static let alertsTitle = "Tell me when a recap is ready"
    public static let alertsFooter = "A notification says only that an entry is ready, never its words. It comes only from a run while your iPhone charges, never when you open Keeper. It's separate from sync alerts."
    public static let alertsDenied = "Notifications for Keeper are off in Settings, so Keeper can't tell you. Turn them on in Settings, then try again."
    public static let alertsAsk = "iOS asks whether Keeper may send notifications the first time you turn this on."

    /// Who wrote an entry, for a model ID such as `apple/system`.
    public static func origin(_ modelID: String) -> String {
        modelID.hasPrefix("apple/") ? "Written on this iPhone by Apple's on-device model." : "Written on this iPhone by an on-device model."
    }

    /// A history row's status line.
    public static func status(of listing: RecapEntryListing) -> String {
        switch listing.state {
        case .ready:
            if listing.marksUnavailable != nil { return "Hidden until Keeper has checked your Private marks" }
            if listing.kind == .prompt {
                if listing.answer != nil { return "Answered" }
                return listing.heldBack ? "Answer hidden" : "Answer removed"
            }
            return listing.heldBack ? "Ready, some parts hidden" : "Ready"
        case .nothingToRecap: return listing.kind == .recap ? "Nothing came up" : "Nothing to answer from"
        case .noModel: return "No on-device model"
        case .unanswered: return "Not answered"
        }
    }

    public static let nothingForRecap = "Nothing came up for this day: there were no recordings Keeper may read (none, or only Private ones), or nothing in them stood out."

    /// Why an entry has no recap or answer, or what was done instead. Never claims there were no recordings when the
    /// engine can't tell.
    static func stateMessage(of listing: RecapEntryListing, offered: Bool, searchable: Bool, known: Bool) -> String? {
        let instead = [offered ? "These passages hold its words." : "No passage Keeper may read holds its words.",
                       searchable ? "You can also search your transcripts for them." : nil].compactMap { $0 }.joined(separator: " ")
        switch listing.state {
        case .ready:
            guard listing.kind == .prompt, listing.answer == nil else { return nil }
            // An answer removed after a Private mark says so in its notice; one only hidden now says why.
            return listing.heldBack ? (known ? hiddenAnswer : checkingMarks) : nil
        case .nothingToRecap:
            return listing.kind == .recap ? nothingForRecap : RecapWording.nothingToRecap
        case .noModel:
            let reason = listing.noModelReason ?? RecapWording.noOnDeviceModel
            return "Scheduled prompts are answered with Apple's on-device model, which can't run here: \(reason). " + instead
        case .unanswered:
            return "The on-device model couldn't answer this prompt. " + instead
        }
    }

    /// Why a schedule can't be saved.
    public static func problem(_ invalid: RecapScheduleInvalid) -> String {
        switch invalid {
        case .title: "Give it a name of at most \(RecapScheduleRules.maximumTitle) characters."
        case .prompt: "Write what to ask, at most \(RecapScheduleRules.maximumPrompt) characters."
        case .time: "Choose a time."
        case .days: "Choose at least one day."
        case .tooMany: "Keeper keeps at most \(RecapScheduleRules.maximumSchedules) schedules. Delete one to add another."
        case .secondRecap: "There is already a morning recap. Change its time instead."
        }
    }

    /// The days a schedule runs on, in the phone's order (`firstWeekday`), with `symbols` the calendar's short weekday
    /// names, Sunday first.
    public static func days(_ weekdays: Set<Int>, symbols: [String], firstWeekday: Int) -> String {
        if weekdays == RecapScheduleRules.everyDay { return "Every day" }
        if weekdays == Set(2...6) { return "Weekdays" }
        if weekdays == [1, 7] { return "Weekends" }
        guard symbols.count == 7 else { return "\(weekdays.count) days a week" }
        return orderedWeekdays(firstWeekday: firstWeekday).filter(weekdays.contains).map { symbols[$0 - 1] }.joined(separator: ", ")
    }

    /// The seven weekdays (1 Sunday ... 7 Saturday) starting from `firstWeekday`.
    public static func orderedWeekdays(firstWeekday: Int) -> [Int] {
        let first = (1...7).contains(firstWeekday) ? firstWeekday : 1
        return (0..<7).map { (first - 1 + $0) % 7 + 1 }
    }

    /// What day a schedule reads.
    public static func coverage(_ coverage: RecapCoverage) -> String {
        switch coverage {
        case .previousDay: "Reads the day before"
        case .sameDay: "Reads the same day, up to its time"
        }
    }
}
