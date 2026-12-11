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
    /// Days the charging run has pulled to-dos from, whole. Zero before the first one.
    public var pulledDays: Int

    public init(lists: [TodoList], todos: [Todo], heldBack: Int = 0, pulledDays: Int = 0) {
        self.lists = lists
        self.todos = todos
        self.heldBack = heldBack
        self.pulledDays = pulledDays
    }

    /// The snapshot without any suggestion: what may show while the Private marks have moved past the ones it was
    /// read under (a mark asked for since), until a read under the current marks lands.
    public var withoutSuggestions: RemindersSnapshot {
        var copy = self
        copy.todos.removeAll { $0.state == .suggested }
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
        let all = try await todos()
        let undecided = all.filter(\.isUndecided)
        let checked = await SourceCheck.filter(undecided.map { SourcedItem(sources: Set($0.sources.map(\.recordingID)), value: $0.id) },
                                               marks: marks)
        let allowed = Set(checked.allowed.map(\.value))
        let shown = all.filter { !$0.isUndecided || allowed.contains($0.id) }
        let pulled = try await store.todoDays().count
        return RemindersSnapshot(lists: lists, todos: shown, heldBack: undecided.count - allowed.count, pulledDays: pulled)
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
        if snapshot.todos.isEmpty {
            empty = snapshot.pulledDays == 0 ? .waitingForCharge : .nothingYet
        } else if suggested.isEmpty, groups.isEmpty, done.isEmpty {
            empty = .emptyList
        }
        return RemindersBoard(lists: lists, filter: shownFilter, suggested: suggested, groups: groups, done: done, badge: badge, empty: empty)
    }

    /// The badge alone, as the tab bar shows it before the tab is opened.
    public static func badge(_ snapshot: RemindersSnapshot) -> Int {
        snapshot.todos.filter { $0.state == .suggested }.count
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

    public init(_ listing: TodoSourceListing) {
        date = listing.date
        route = .playing(listing.link)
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
        return row
    }

    /// The note under the time, if any.
    public var note: String? { changed ? RemindersWording.sourceChanged : nil }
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
    /// A read already begun still lands: the screen cancels the read it replaces, and setting this aside must never
    /// drop the fresh read that may already have begun when it is called.
    public mutating func invalidate() {
        readRevision = nil
    }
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
}

/// The detail sheet's due-date pickers (review round 1 of PR #63, R5). They start from the stored due date, and the
/// stored one is what they give back until the owner changes them: a due time the phone's calendar can't show as
/// stored (one in the hour a daylight-saving change skips, which the time picker shows as the next hour that exists)
/// is never rewritten by a Save or an action that left the date alone.
public struct RemindersDueEditor: Sendable, Equatable {
    /// The due date the to-do had when the sheet opened.
    public let stored: TodoDue?
    public var hasDue: Bool
    public var hasTime: Bool
    /// What the date and time pickers show.
    public var date: Date
    private let seedHasDue: Bool
    private let seedHasTime: Bool
    private let seedDate: Date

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

    /// Whether the owner changed any picker from where it started.
    public var touched: Bool { hasDue != seedHasDue || hasTime != seedHasTime || date != seedDate }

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
}

/// The Reminders tab's words: Keeper's own.
public enum RemindersWording {
    public static let tabTitle = "Reminders"
    public static let suggestedHeader = "Suggested"
    public static let suggestedFooter = "Found in your recordings on this iPhone. Accept keeps one; Dismiss turns it down for good."
    public static let doneHeader = "Done"
    public static let sourceChanged = "Source changed: this part of the recording was transcribed again, so its words aren't shown."
    public static let privateSource = "From a recording that's Private now. Only its time is shown."
    public static let noSource = "Added by you."
    public static let noLibrary = "Reminders open once Keeper has transcribed a recording."
    public static let couldNotOpen = "Reminders couldn't open just now. Try again in a moment."
    public static let couldNotRead = "Your to-dos couldn't be read just now."
    public static let couldNotSave = "That change couldn't be saved. Try again."

    public static let waitingTitle = "To-Dos Arrive After a Charge"
    public static let waitingMessage = "While your iPhone charges, Keeper reads the day's recordings on this iPhone and lists what sounds like a to-do here for you to accept or dismiss. You can add your own with New."
    public static let nothingTitle = "No To-Dos Yet"
    public static let nothingMessage = "Nothing in your recordings sounded like a to-do so far. Add your own with New."
    public static let emptyListTitle = "Nothing in This List"
    public static let emptyListMessage = "Add a to-do with New, or move one here from its details."
    /// Shown when no on-device model can pull to-dos now.
    public static let simplerExtraction = "Apple's on-device model isn't available on this iPhone, so Keeper uses a simpler method: it picks sentences that sound like a to-do."
    public static let heldBack = "Some suggestions are hidden because their recording is Private."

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
