import Foundation
import PendantModels

// Phase 4a-2 of the parity plan (docs/keeper-ai-design.md §2.4, §17): what the Reminders tab shows, on the 4a-1
// engine (`TodoBook`, `TodoBoard`). Everything the tab decides is here and pure, tested on Linux: the list
// filter, the Suggested section, the day groups and Done, the tab's badge, the empty states, which actions a
// to-do offers, how a source row shows, where its play button goes, and the phone-day arithmetic. The app's
// views only draw it. Nothing here copies, shares or sends anything (#32 is off).

/// Which to-dos the Reminders tab shows: every list, or one.
public enum RemindersFilter: Hashable, Sendable {
    case all
    case list(String)

    public var listID: String? {
        if case .list(let id) = self { return id }
        return nil
    }
}

/// A page in the Reminders tab's navigation stack.
public enum RemindersRoute: Hashable, Sendable {
    /// `Destination.passage(recordingID:offset:)`, through the same recording view and player as Today, Search and
    /// Ask's citations.
    case passage(recordingID: String, offset: TimeInterval)

    /// The recording opened at `link`'s passage: every play button in the Reminders tab goes here.
    public static func playing(_ link: PassageLink) -> RemindersRoute {
        .passage(recordingID: link.recordingID, offset: link.offset)
    }
}

/// The phone's day, named as due dates name theirs (`yyyy-MM-dd`, Gregorian).
///
/// "Today" is the phone's calendar date in the phone's time zone at the moment the tab reads (its calendar's zone,
/// on a Gregorian calendar so the name matches a stored due day whatever calendar the phone shows). A to-do due on
/// that day is in Today until the phone's clock passes midnight; then it is Overdue. The tab reads again when it
/// appears, when Keeper comes to the foreground, and when iOS reports a significant time change (midnight, a time
/// zone change), so a screen left open across midnight moves its groups without any timer.
public enum RemindersCalendar {
    /// `yyyy-MM-dd` of `date` in `calendar`'s time zone.
    public static func dayName(_ date: Date, in calendar: Calendar) -> String {
        let parts = gregorian(calendar.timeZone).dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// Noon of `day` in `calendar`'s zone (a date to draw or seed a picker with), or nil for a name that is no day.
    public static func date(ofDay day: String, in calendar: Calendar) -> Date? {
        guard TodoDue(day: day).isValid else { return nil }
        let parts = day.split(separator: "-").compactMap { Int($0) }
        return gregorian(calendar.timeZone).date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12))
    }

    /// The moment `due` names in `calendar`'s zone: its time, or 09:00 for a whole day (what the editor's time
    /// picker starts at when the owner adds a time).
    public static func date(of due: TodoDue, in calendar: Calendar) -> Date? {
        guard due.isValid, let noon = date(ofDay: due.day, in: calendar) else { return nil }
        let time = (due.time ?? "09:00").split(separator: ":").compactMap { Int($0) }
        return gregorian(calendar.timeZone).date(bySettingHour: time[0], minute: time[1], second: 0, of: noon)
    }

    /// The due date the editor's pickers say: `date`'s day in `calendar`'s zone, with its time when `withTime`.
    public static func due(from date: Date, withTime: Bool, in calendar: Calendar) -> TodoDue {
        let zone = gregorian(calendar.timeZone)
        guard withTime else { return TodoDue(day: dayName(date, in: calendar)) }
        let parts = zone.dateComponents([.hour, .minute], from: date)
        return TodoDue(day: dayName(date, in: calendar), time: String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0))
    }

    static func gregorian(_ zone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar
    }
}

/// One read of the to-dos for the Reminders tab (`TodoBook.remindersSnapshot()`).
public struct RemindersSnapshot: Sendable, Equatable {
    /// Every list, Keeper's own first, in order.
    public var lists: [TodoList]
    /// Every to-do but the dismissed ones, without the undecided suggestions the Private marks did not allow
    /// when it was read.
    public var todos: [Todo]
    /// Undecided suggestions left out because a source recording is Private now, or its privacy can't be judged.
    public var heldBack: Int
    /// `heldBack` by list ID (review round 2 of PR #63, S9), so a list filter speaks only of its own list.
    public var heldBackByList: [String: Int]
    /// Days the charging run has pulled to-dos from, whole. Zero before the first one.
    public var pulledDays: Int
    /// Whether the Private marks could judge the read (Gemini's review of PR #63, GM2/GM6): false while they could
    /// not (a stale privacy index with a day marked, a locked iPhone), when every suggestion is held back and the
    /// tab says it is waiting for the marks rather than that the recordings are Private.
    public var privacyKnown: Bool

    public init(lists: [TodoList], todos: [Todo], heldBack: Int = 0, heldBackByList: [String: Int] = [:], pulledDays: Int = 0,
                privacyKnown: Bool = true) {
        self.lists = lists
        self.todos = todos
        self.heldBack = heldBack
        self.heldBackByList = heldBackByList
        self.pulledDays = pulledDays
        self.privacyKnown = privacyKnown
    }

    /// The snapshot without any suggestion: what may show while the Private marks have moved past the ones it was
    /// read under (a mark asked for since), until a read under the current marks lands. The suggestions it hides
    /// count as held back until the marks are checked.
    public var withoutSuggestions: RemindersSnapshot {
        var copy = self
        let suggestions = copy.todos.filter { $0.state == .suggested }
        copy.todos.removeAll { $0.state == .suggested }
        copy.heldBack += suggestions.count
        for suggestion in suggestions { copy.heldBackByList[suggestion.listID, default: 0] += 1 }
        copy.privacyKnown = false
        return copy
    }
}

extension TodoBook {
    /// The lists and to-dos for the Reminders tab. Undecided suggestions are judged by the shared source check
    /// (`SourceCheck.filter`) as they are read: one drawn from a recording that is Private now, or whose privacy
    /// can't be judged (a locked iPhone, an unreadable marks file), is left out, so a suggestion a Private mark is
    /// about to remove (`TodoPrivacy.removeSuggestionsNowPrivate`) never shows meanwhile. The owner's own to-dos
    /// (accepted, edited, done, New) always show; their sources show their time only (`sources(of:)`).
    public func remindersSnapshot() async throws -> RemindersSnapshot {
        let lists = try await store.todoLists()
        let playback = PlaybackTimes.saved
        let all = try await todos().filter { todo in
            // Apply the same filter to older pending suggestions and the badge. Owner decisions always win.
            !todo.isUndecided || (MeetingSignal.supportedSuggestion(todo.text, quotes: todo.sources.map(\.quote)) &&
                !todo.sources.contains { playback.contains($0.date) })
        }
        let undecided = all.filter(\.isUndecided)
        let checked = await SourceCheck.filter(undecided.map { SourcedItem(sources: Set($0.sources.map(\.recordingID)), value: $0.id) },
                                               marks: marks)
        let allowed = Set(checked.allowed.map(\.value))
        let shown = all.filter { !$0.isUndecided || allowed.contains($0.id) }
        let pulled = try await store.todoDays().count
        var byList: [String: Int] = [:]
        for todo in undecided where !allowed.contains(todo.id) { byList[todo.listID, default: 0] += 1 }
        return RemindersSnapshot(lists: lists, todos: shown, heldBack: undecided.count - allowed.count, heldBackByList: byList,
                                 pulledDays: pulled)
    }

    /// `remindersSnapshot()` as the Reminders tab and its badge read it (Gemini's review of PR #63, GM2): while the
    /// marks can't judge (a day marked and the privacy index stale: a cold launch, just after unlocking, after a
    /// page synced), `refresh` brings the index up to date first, as every other reader of the marks does, so
    /// the marks don't judge every recording Private. Whether they could judge, before and after the read, is
    /// `privacyKnown`.
    public func remindersSnapshot(refreshingIndex refresh: @Sendable () async -> Void) async throws -> RemindersSnapshot {
        let before = await judgedAfterRefreshing(refresh)
        var snapshot = try await remindersSnapshot()
        let after = await marks.unavailable() == nil
        snapshot.privacyKnown = before && after
        return snapshot
    }

    /// The to-do's sources as its detail sheet shows them (`sources(of:)`), the privacy index brought up to date
    /// first as for `remindersSnapshot(refreshingIndex:)`. A source shown with its time only says why only as far
    /// as the marks could tell.
    public func remindersSources(of todo: Todo, refreshingIndex refresh: @Sendable () async -> Void) async -> [RemindersSourceRow] {
        let before = await judgedAfterRefreshing(refresh)
        let listings = await sources(of: todo)
        let after = await marks.unavailable() == nil
        let known = before && after
        return listings.map { RemindersSourceRow($0, privacyKnown: known) }
    }

    private func judgedAfterRefreshing(_ refresh: @Sendable () async -> Void) async -> Bool {
        guard await marks.unavailable() != nil else { return true }
        await refresh()
        return await marks.unavailable() == nil
    }
}

/// What the Reminders tab draws for one filter and one day. Pure.
public struct RemindersBoard: Sendable, Equatable {
    /// Why the tab has nothing to list.
    public enum Empty: Sendable, Equatable {
        /// No to-do at all and no day pulled yet: they appear after the iPhone charges.
        case waitingForCharge
        /// No to-do at all, though days have been read.
        case nothingYet
        /// The chosen list has nothing in it.
        case emptyList
    }

    /// Every list, in order (the picker: All, then each).
    public var lists: [TodoList]
    /// The filter as shown: a list deleted since it was chosen falls back to All.
    public var filter: RemindersFilter
    /// Pulled suggestions waiting for Accept or Dismiss, newest day first, then oldest first within a day.
    public var suggested: [Todo]
    /// Accepted (and New) to-dos by when they are due: Overdue, Today, Tomorrow, each later day, No date.
    public var groups: [TodoGroup]
    /// Done, most recently done first (a collapsed section with undo).
    public var done: [Todo]
    /// The tab's badge: suggestions still waiting for a decision, in every list. Zero hides it.
    public var badge: Int
    public var empty: Empty?
    /// Why some suggestions aren't listed, when some aren't: Private now or not judged, or waiting for the marks.
    public var heldBackNote: String?

    /// The board for `filter` on the phone's day `today` (`RemindersCalendar.dayName`).
    public static func make(_ snapshot: RemindersSnapshot, today: String, filter: RemindersFilter) -> RemindersBoard {
        let lists = snapshot.lists
        var shownFilter = filter
        if let id = filter.listID, !lists.contains(where: { $0.id == id }) { shownFilter = .all }
        var suggested: [Todo] = []
        var groups: [TodoGroup] = []
        var done: [Todo] = []
        for group in TodoBoard.groups(snapshot.todos, today: today, listID: shownFilter.listID) {
            switch group.kind {
            case .suggested: suggested += group.todos
            case .done: done = group.todos
            default: groups.append(group)
            }
        }
        let badge = snapshot.todos.filter { $0.state == .suggested }.count
        var empty: Empty?
        // Suggestions held back are there, only not listed: the held-back note says so, not "no to-dos yet".
        // Held back in the list shown: under All every list's, under one list only its own (S9).
        let held = shownFilter.listID.map { snapshot.heldBackByList[$0] ?? 0 } ?? snapshot.heldBack
        if held > 0 {
            empty = nil
        } else if snapshot.todos.isEmpty {
            empty = snapshot.pulledDays == 0 ? .waitingForCharge : .nothingYet
        } else if suggested.isEmpty, groups.isEmpty, done.isEmpty {
            empty = .emptyList
        }
        let note = held > 0 ? RemindersWording.heldBackNote(known: snapshot.privacyKnown) : nil
        return RemindersBoard(lists: lists, filter: shownFilter, suggested: suggested, groups: groups, done: done, badge: badge,
                              empty: empty, heldBackNote: note)
    }

    /// The badge alone, as the tab bar shows it before the tab is opened.
    public static func badge(_ snapshot: RemindersSnapshot) -> Int {
        snapshot.todos.filter { $0.state == .suggested }.count
    }

    /// The badge as a read found it (review round 2 of PR #63, S2/S4/S7): a count, or, when the marks couldn't
    /// judge the read (which then leaves every suggestion out), no count at all, to read again, never a real zero.
    public static func badgeRead(_ snapshot: RemindersSnapshot) -> RemindersBadge {
        snapshot.privacyKnown ? .count(badge(snapshot)) : .waitingForMarks
    }

    /// Every to-do on the board, in drawing order.
    public var todos: [Todo] { suggested + groups.flatMap(\.todos) + done }

    public func todo(_ id: String) -> Todo? { todos.first { $0.id == id } }

    /// The list's name, shown on a row under All.
    public func listName(_ id: String) -> String? { lists.first { $0.id == id }?.name }

    /// Keeper's own list, where suggestions land and a deleted list's to-dos go.
    public var defaultList: TodoList {
        lists.first(where: \.isDefault) ?? TodoList(id: TodoList.defaultID, name: TodoList.defaultName, position: 0,
                                                    created: Date(timeIntervalSinceReferenceDate: 0))
    }
}

/// The tab's badge as last read.
public enum RemindersBadge: Sendable, Equatable {
    case count(Int)
    /// The marks couldn't judge: hidden, and read again when the archive opens or changes.
    case waitingForMarks
}

extension RemindersRead where Value == RemindersBadge {
    /// The number on the tab under privacy revision `current`: zero (hidden) while stale, after a failed read, or
    /// while waiting for the marks.
    public func badge(revision current: Int) -> Int {
        if case .count(let count)? = self.current(revision: current) { return count }
        return 0
    }

    /// Whether the last read couldn't judge, so the badge reads again when the archive opens or changes.
    public var waitsForMarks: Bool { value == .waitingForMarks }
}

/// What the owner can do with a to-do, by its state.
public enum RemindersAction: String, Sendable, Equatable, CaseIterable {
    case accept, dismiss, done, undo, delete

    /// Suggested: Accept or Dismiss. Accepted: Done. Done: Undo (back to open). Any shown to-do can be deleted.
    public static func available(for todo: Todo) -> [RemindersAction] {
        switch todo.state {
        case .suggested: [.accept, .dismiss, .delete]
        case .accepted: [.done, .delete]
        case .done: [.undo, .delete]
        case .dismissed: []
        }
    }

    /// Whether the detail sheet saves its edits before the action (Gemini's review of PR #63, GM8): not before
    /// Dismiss, which turns the suggestion down as it is, so text it could not save never blocks it.
    public var savesEditsFirst: Bool { self != .dismiss && self != .delete }

    /// The state the action leaves the to-do in (nil: delete, which removes it or leaves a dismissed marker).
    public var resultingState: TodoState? {
        switch self {
        case .accept, .undo: .accepted
        case .dismiss: .dismissed
        case .done: .done
        case .delete: nil
        }
    }
}

extension TodoBook {
    /// Applies `action` to the to-do with `id`, in one write.
    public func apply(_ action: RemindersAction, to id: String) async throws {
        switch action {
        case .accept: try await accept(id)
        case .dismiss: try await dismiss(id)
        case .done: try await markDone(id)
        case .undo: try await markDone(id, false)
        case .delete: try await delete(id)
        }
    }

    /// Saves the detail sheet's `draft` onto `latest`, the to-do as last read (Gemini's review of PR #63, GM3): only
    /// the fields the owner changed are written, so a field a charging run updated while the sheet was open keeps
    /// the run's value.
    public func save(_ draft: RemindersDraft, onto latest: Todo, in calendar: Calendar) async throws {
        let edits = draft.edits(onto: latest, in: calendar)
        try await save(latest, text: edits.text, listID: edits.listID, due: edits.due)
    }

    /// Saves the editor's changes to the to-do `before`, writing only what changed. Text, list and due date are
    /// separate writes in the store, each its own transaction, in that order.
    public func save(_ before: Todo, text: String, listID: String, due: TodoDue?) async throws {
        if TodoExtraction.tidy(text) != before.text { try await editText(before.id, to: text) }
        if listID != before.listID { try await move(before.id, toList: listID) }
        if due != before.due { try await setDue(before.id, to: due) }
    }
}

/// One source of a to-do as its detail sheet shows it: its time always, its quote only when the passage reads back
/// as it was and the Private marks allow it now, "Source changed" when it no longer reads so, and nothing else for a
/// recording that is Private now or can't be judged. The play button opens `route` either way.
public struct RemindersSourceRow: Sendable, Equatable {
    public var date: Date
    /// The words it was found in; nil unless `TodoSourceListing.Content.quote`.
    public var quote: String?
    /// The passage changed since (re-transcribed, grown or gone): no quote, and a note saying so.
    public var changed: Bool
    public var route: RemindersRoute
    /// Why it shows its time only, when it does (Gemini's review of PR #63, GM6).
    public var timeOnlyReason: TimeOnlyReason

    /// Why a source shows its time only.
    public enum TimeOnlyReason: Sendable, Equatable {
        /// The marks judged it: its recording is Private now, or its privacy can't be told (no known source).
        case marks
        /// The marks couldn't judge, or have changed since it was read: it waits for them.
        case checking
    }

    /// A row read while the marks could judge.
    public init(_ listing: TodoSourceListing) { self.init(listing, privacyKnown: true) }

    /// `privacyKnown`: whether the marks could judge when it was read (`TodoBook.remindersSources`).
    public init(_ listing: TodoSourceListing, privacyKnown: Bool) {
        date = listing.date
        route = .playing(listing.link)
        timeOnlyReason = privacyKnown ? .marks : .checking
        switch listing.content {
        case .quote(let text):
            quote = text
            changed = false
        case .sourceChanged:
            quote = nil
            changed = true
        case .timeOnly:
            quote = nil
            changed = false
        }
    }

    /// The row with its time only, as a Private recording's shows: what may show while the Private marks have
    /// moved past the ones it was read under.
    public var timeOnly: RemindersSourceRow {
        var row = self
        row.quote = nil
        row.changed = false
        row.timeOnlyReason = .checking
        return row
    }

    /// The note under the time: none beside a quote; "Source changed"; or why only its time shows, saying Private
    /// only as far as the marks could tell (as Ask's starred passages never label a time-only row Private).
    public var note: String? {
        if quote != nil { return nil }
        if changed { return RemindersWording.sourceChanged }
        return timeOnlyReason == .marks ? RemindersWording.timeOnlySource : RemindersWording.checkingSource
    }
}

/// A read tagged with the privacy revision it was made under (as `AskStarredList` tags the Starred list): only
/// the latest read lands, and the screen asks `isStale(revision:)` before showing what may be Private.
public struct RemindersRead<Value: Sendable & Equatable>: Sendable, Equatable {
    public private(set) var value: Value?
    /// The privacy revision `value` was read under.
    public private(set) var readRevision: Int?
    private var reads = 0

    public init() {}

    /// A read starts: its token, to hand back with what it read.
    public mutating func beginRead() -> Int {
        reads += 1
        return reads
    }

    /// Whether read `token` is still the latest one: only it may say the read failed.
    public func isCurrent(_ token: Int) -> Bool { token == reads }

    /// What read `token` found under privacy revision `revision`. False, and dropped, when a later read began.
    @discardableResult
    public mutating func loaded(_ value: Value, token: Int, revision: Int) -> Bool {
        guard token == reads else { return false }
        self.value = value
        readRevision = revision
        return true
    }

    /// Whether a Private mark has been asked for since the value was read, or the value was set aside
    /// (`invalidate()`).
    public func isStale(revision current: Int) -> Bool { readRevision != current }

    /// Sets the value aside until the next read lands: what it holds may no longer be so (a charging run changed
    /// the to-dos, or Keeper left the foreground), so it shows as stale meanwhile (review round 1 of PR #63, R4).
    /// By default a replacement read may already be in flight and must still land. When the screen leaves
    /// the foreground it can also retire outstanding manual refreshes that SwiftUI won't cancel.
    public mutating func invalidate(discardPending: Bool = false) {
        if discardPending { reads += 1 }
        readRevision = nil
    }

    /// The value, only while it was read under privacy revision `current` (Gemini's review of PR #63, GM5: the
    /// tab's badge hides while its count is stale).
    public func current(revision current: Int) -> Value? {
        isStale(revision: current) ? nil : value
    }
}

/// What an open detail sheet shows (Gemini's review of PR #63, GM3). The to-do is looked up in the whole read, not
/// the filtered board, and the sheet closes only when a read under the current marks no longer has it.
public enum RemindersSheetContent: Sendable, Equatable {
    /// The to-do as last read. `hidden`: a suggestion while the marks have moved past the read, whose words wait
    /// for a read under the current marks; the sheet stays open and keeps its edits meanwhile.
    case todo(Todo, hidden: Bool)
    /// Nothing read yet, or a stale read or one whose marks couldn't judge without it: wait for the next.
    case waiting
    /// A read under the current marks no longer lists it (dismissed, deleted, replaced, or Private now): close.
    case gone
}

extension RemindersRead where Value == RemindersSnapshot {
    public func sheet(for id: String, revision current: Int) -> RemindersSheetContent {
        guard let value else { return .waiting }
        let stale = isStale(revision: current)
        if let todo = value.todos.first(where: { $0.id == id && $0.state != .dismissed }) {
            return .todo(todo, hidden: stale && todo.state == .suggested)
        }
        // A stale read, or one whose marks couldn't judge (which leaves out every suggestion), can't say it's gone.
        return stale || !value.privacyKnown ? .waiting : .gone
    }
}

/// The to-do an open detail sheet last showed, kept by the tab (Codex's review of 0518cf5, P2): while a read can't
/// say whether it is still there (`RemindersSheetContent.waiting`: its marks couldn't judge, so they left the
/// suggestion out), the sheet stays mounted with it, words hidden, so the owner's draft survives until a read
/// shows the to-do again or a read under the current marks says it is gone.
public struct RemindersSheetMemory: Sendable, Equatable {
    public private(set) var last: Todo?

    public init() {}

    /// Notes what the open sheet's read says now (nil: no sheet is open).
    public mutating func remember(_ content: RemindersSheetContent?) {
        switch content {
        case .todo(let todo, _)?: last = todo
        case .waiting?: break
        case .gone?, nil: last = nil
        }
    }

    /// What the sheet for `id` shows: the read's answer, or while it waits, the to-do it last showed, hidden.
    public func content(for id: String, in read: RemindersRead<RemindersSnapshot>, revision: Int) -> RemindersSheetContent {
        let now = read.sheet(for: id, revision: revision)
        if now == .waiting, let last, last.id == id { return .todo(last, hidden: true) }
        return now
    }
}

/// The detail sheet's edits (Gemini's review of PR #63, GM3): the text, the list and the due date as the owner
/// changes them. A field the owner left alone follows the to-do as it is read again (a charging run may update a
/// suggestion's text, due date or sources while its sheet is open), and is never written back over it.
public struct RemindersDraft: Sendable, Equatable {
    public var text: String
    public var listID: String
    public var due: RemindersDueEditor
    private var seedText: String
    private var seedList: String

    public init(_ todo: Todo, in calendar: Calendar, now: Date = Date()) {
        text = todo.text
        listID = todo.listID
        due = RemindersDueEditor(todo.due, in: calendar, now: now)
        seedText = todo.text
        seedList = todo.listID
    }

    public var textTouched: Bool { text != seedText }
    public var listTouched: Bool { listID != seedList }

    /// Keep unsaved edits, but compare retries with what the reload says was saved.
    /// A later write can fail after an earlier field has already changed in the store.
    public mutating func follow(_ latest: Todo, in calendar: Calendar, now: Date = Date()) {
        if !textTouched { text = latest.text }
        if !listTouched { listID = latest.listID }
        seedText = latest.text
        seedList = latest.listID
        if !due.touched || due.stored != latest.due {
            // Compare future edits with the reloaded date, even when the owner
            // is still choosing a different date in the open sheet.
            var updated = RemindersDueEditor(latest.due, in: calendar, now: now)
            if due.touched && due.due(in: calendar) != latest.due {
                updated.keepSelection(from: due, in: calendar)
            }
            due = updated
        }
    }

    /// What to save onto `latest`: the owner's changes, and `latest`'s own values for every other field.
    public func edits(onto latest: Todo, in calendar: Calendar) -> RemindersEdits {
        RemindersEdits(text: textTouched ? text : latest.text,
                       listID: listTouched ? listID : latest.listID,
                       due: due.touched ? due.due(in: calendar) : latest.due)
    }
}

/// The fields a detail sheet saves.
public struct RemindersEdits: Sendable, Equatable {
    public var text: String
    public var listID: String
    public var due: TodoDue?
}

/// What the Reminders tab says went wrong, kept apart (review round 1 of PR #63, R3): a read's problem, which the
/// next read that succeeds clears, and an action's, which only the next action that succeeds clears, so the read an
/// action triggers never hides that the action failed.
public struct RemindersProblems: Sendable, Equatable {
    public private(set) var read: String?
    public private(set) var action: String?

    public init() {}

    /// The line shown: the action's failure first.
    public var shown: String? { action ?? read }

    public mutating func readFailed(_ message: String) { read = message }
    public mutating func readSucceeded() { read = nil }
    public mutating func actionFailed(_ message: String) { action = message }
    public mutating func actionSucceeded() { action = nil }
    /// The owner closed the action's failure line (review round 2 of PR #63, S8).
    public mutating func dismissAction() { action = nil }
}

/// The detail sheet's due-date pickers (review round 1 of PR #63, R5). They start from the stored due date, and the
/// stored one is what they give back until the owner changes them: a due time the phone's calendar can't show as
/// stored (one in the hour a daylight-saving change skips, which the time picker shows as the next hour that exists)
/// is never rewritten by a Save or an action that left the date alone.
public struct RemindersDueEditor: Sendable, Equatable {
    /// The stored due date at the last read, before any unsaved picker edits.
    public let stored: TodoDue?
    public var hasDue: Bool
    public var hasTime: Bool
    /// What the date and time pickers show.
    public var date: Date
    private let seedHasDue: Bool
    private let seedHasTime: Bool
    private let seedDate: Date
    private var overridesStoredTime = false

    /// Seeded from `due` in `calendar`'s zone; with no due date, the pickers start at 09:00 on `now`'s day.
    public init(_ due: TodoDue?, in calendar: Calendar, now: Date = Date()) {
        stored = due
        hasDue = due != nil
        hasTime = due?.time != nil
        let zone = RemindersCalendar.gregorian(calendar.timeZone)
        date = due.flatMap { RemindersCalendar.date(of: $0, in: calendar) }
            ?? zone.date(bySettingHour: 9, minute: 0, second: 0, of: now) ?? now
        seedHasDue = hasDue
        seedHasTime = hasTime
        seedDate = date
    }

    fileprivate mutating func keepSelection(from previous: Self, in calendar: Calendar) {
        // A skipped 02:30 can seed the picker at 03:00. An explicit edit to
        // 03:00 must still win, even if the owner returns to it after reload.
        if let stored {
            overridesStoredTime = RemindersCalendar.due(from: seedDate, withTime: seedHasTime, in: calendar) != stored
        }
        hasDue = previous.hasDue
        hasTime = previous.hasTime
        date = previous.date
    }

    /// Whether the pickers hold an unsaved edit relative to the last read.
    public var touched: Bool {
        overridesStoredTime || hasDue != seedHasDue || hasTime != seedHasTime || date != seedDate
    }

    /// The due date to save: the stored one while untouched, else what the pickers say (nil when cleared).
    public func due(in calendar: Calendar) -> TodoDue? {
        guard touched else { return stored }
        return hasDue ? RemindersCalendar.due(from: date, withTime: hasTime, in: calendar) : nil
    }
}

extension RemindersRead where Value == RemindersSnapshot {
    /// The snapshot as it may show under privacy revision `current`: without suggestions while it is stale.
    public func shown(revision current: Int) -> RemindersSnapshot? {
        guard let value else { return nil }
        return isStale(revision: current) ? value.withoutSuggestions : value
    }
}

extension RemindersRead where Value == [RemindersSourceRow] {
    /// The source rows as they may show under privacy revision `current`: time only while they are stale.
    public func shown(revision current: Int) -> [RemindersSourceRow]? {
        guard let value else { return nil }
        return isStale(revision: current) ? value.map(\.timeOnly) : value
    }

    /// Whether the last read's marks couldn't judge (review round 2 of PR #63, S1/S3/S5/S6): its rows wait for the
    /// marks, so the sheet reads again when the archive opens or changes.
    public var waitsForMarks: Bool { value?.contains { $0.timeOnlyReason == .checking } ?? false }

    /// As `shown(revision:)`, and time only too while the sheet's to-do is `hidden` (its words wait for the marks).
    public func shown(revision current: Int, hidden: Bool) -> [RemindersSourceRow]? {
        hidden ? value?.map(\.timeOnly) : shown(revision: current)
    }
}

/// The Reminders tab's words: Keeper's own.
public enum RemindersWording {
    public static let tabTitle = "Reminders"
    public static let suggestedHeader = "Suggested"
    public static let suggestedFooter = "Found in your recordings on this iPhone. Accept keeps one; Dismiss turns it down for good."
    public static let doneHeader = "Done"
    public static let sourceChanged = "Source changed: this part of the recording was transcribed again, so its words aren't shown."
    /// A source shown with its time only, as the marks judged it: Private now, or no source Keeper can check.
    public static let timeOnlySource = "Only its time is shown: its recording is Private now, or Keeper can't check it."
    /// A source shown with its time only while the marks can't judge or have changed since it was read.
    public static let checkingSource = "Only its time is shown until Keeper has checked your Private marks."
    /// A suggestion's words while the marks have changed since it was read.
    public static let checkingSuggestion = "This suggestion's words show again once Keeper has checked your Private marks."
    public static let noSource = "Added by you."
    public static let noLibrary = "Reminders open once Keeper has transcribed a recording."
    public static let couldNotOpen = "Reminders couldn't open just now. Try again in a moment."
    public static let couldNotRead = "Your to-dos couldn't be read just now."
    public static let couldNotSave = "That change couldn't be saved. Try again."

    public static let waitingTitle = "Waiting for a Charge"
    public static let waitingMessage = "While your iPhone charges, Keeper reads the day's recordings on this iPhone and lists what sounds like a to-do here for you to accept or dismiss. You can add your own with New."
    public static let nothingTitle = "No To-Dos Yet"
    public static let nothingMessage = "Nothing in your recordings sounded like a to-do so far. Add your own with New."
    public static let emptyListTitle = "Nothing in This List"
    public static let emptyListMessage = "Add a to-do with New, or move one here from its details."
    /// Shown when no on-device model can pull to-dos now.
    public static let simplerExtraction = "Apple's on-device model isn't available on this iPhone, so Keeper uses a simpler method: it picks sentences that sound like a to-do."
    /// Why some suggestions aren't listed: as the marks judged (Private now, or not checkable), or waiting for them.
    public static func heldBackNote(known: Bool) -> String {
        known
            ? "Some suggestions are hidden: their recording is Private now, or Keeper can't check it."
            : "Some suggestions are hidden until Keeper has checked your Private marks."
    }

    public static func groupTitle(_ kind: TodoGroup.Kind) -> String? {
        switch kind {
        case .overdue: "Overdue"
        case .today: "Today"
        case .tomorrow: "Tomorrow"
        case .noDate: "No date"
        case .done: doneHeader
        case .suggested: suggestedHeader
        case .later: nil
        }
    }

    public static func action(_ action: RemindersAction) -> String {
        switch action {
        case .accept: "Accept"
        case .dismiss: "Dismiss"
        case .done: "Mark Done"
        case .undo: "Mark Not Done"
        case .delete: "Delete"
        }
    }

    /// What deleting `todo` does, said before it happens.
    public static func deleteMessage(_ todo: Todo) -> String {
        todo.origin == .manual
            ? "Deletes this to-do from Keeper."
            : "Deletes this to-do from Keeper. Keeper remembers it was turned down, so it won't be suggested again. Your recordings aren't touched."
    }

    /// What deleting a list does to its to-dos (4a-1: they move to Keeper's own list), said before it happens.
    public static func deleteListMessage(_ list: TodoList, defaultList: TodoList) -> String {
        "Deletes the list \u{201C}\(list.name)\u{201D}. Its to-dos aren't deleted: they move to \u{201C}\(defaultList.name)\u{201D}."
    }

    public static let defaultListNote = "Keeper's own list, where suggestions land. It can be renamed but not deleted."
}
