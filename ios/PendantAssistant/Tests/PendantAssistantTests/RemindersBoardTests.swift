import Foundation
@testable import PendantAssistant
import PendantModels
import Testing

// Phase 4a-2: what the Reminders tab shows, on Linux. The board's sections and day groups on the phone's day,
// the list filter, the badge, the empty states, each action's transition through the engine, a New to-do, a
// deleted list, and source rows that never show words for a changed or Private source. Synthetic data only.

private let phoneZone = TimeZone(identifier: "America/Chicago")!

private var phone: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = phoneZone
    return calendar
}

private let home = TodoList(id: "home", name: "Home", position: 1, created: todoDate())
private let lists = [TodoList(id: TodoList.defaultID, name: TodoList.defaultName, position: 0, created: Date(timeIntervalSinceReferenceDate: 0)), home]

private func pulled(_ id: String, _ state: TodoState = .suggested, recording: String = askID(10), day: String = "2026-12-02",
                    due: String? = nil, list: String = TodoList.defaultID, created: Double = 0) -> Todo {
    todoItem(id, state, due: due, day: day, list: list, created: created,
             sources: [todoPassage(0, "I will \(id).", recording: recording).source(quote: id)])
}

// MARK: Grouping

@Test func theBoardSplitsSuggestedDayGroupsAndDone() {
    let todos = [
        pulled("s-old", day: "2026-12-01"), pulled("s-new", day: "2026-12-02"),
        todoItem("late", .accepted, due: "2026-11-30"), todoItem("now", .accepted, due: "2026-12-02"),
        todoItem("next", .accepted, due: "2026-12-03"), todoItem("later", .accepted, due: "2026-12-10"),
        todoItem("later-2", .accepted, due: "2026-12-09"),
        todoItem("undated", .accepted), todoItem("done-1", .done, created: 1), todoItem("done-2", .done, created: 2),
    ]
    let board = RemindersBoard.make(RemindersSnapshot(lists: lists, todos: todos, pulledDays: 2), today: "2026-12-02", filter: .all)
    #expect(board.suggested.map(\.id) == ["s-new", "s-old"])
    #expect(board.groups.map(\.kind) == [.overdue, .today, .tomorrow, .later(day: "2026-12-09"), .later(day: "2026-12-10"), .noDate])
    #expect(board.groups.map { $0.todos.map(\.id) } == [["late"], ["now"], ["next"], ["later-2"], ["later"], ["undated"]])
    #expect(board.done.map(\.id) == ["done-2", "done-1"])
    #expect(board.badge == 2)
    #expect(board.empty == nil)
    #expect(board.todos.map(\.id) == ["s-new", "s-old", "late", "now", "next", "later-2", "later", "undated", "done-2", "done-1"])
    #expect(RemindersWording.groupTitle(.overdue) == "Overdue" && RemindersWording.groupTitle(.noDate) == "No date")
    #expect(RemindersWording.groupTitle(.later(day: "2026-12-09")) == nil)
}

@Test func timedToDosSortWithinTheirDay() {
    let early = Todo(id: "early", text: "Early", state: .accepted, due: TodoDue(day: "2026-12-02", time: "08:00"), origin: .manual,
                     day: "2026-12-01", created: todoDate(20), updated: todoDate(20))
    let late = Todo(id: "late", text: "Late", state: .accepted, due: TodoDue(day: "2026-12-02", time: "17:30"), origin: .manual,
                    day: "2026-12-01", created: todoDate(1), updated: todoDate(1))
    let whole = Todo(id: "whole", text: "Whole day", state: .accepted, due: TodoDue(day: "2026-12-02"), origin: .manual,
                     day: "2026-12-01", created: todoDate(5), updated: todoDate(5))
    let board = RemindersBoard.make(RemindersSnapshot(lists: lists, todos: [late, early, whole]), today: "2026-12-02", filter: .all)
    #expect(board.groups.map(\.kind) == [.today])
    #expect(board.groups[0].todos.map(\.id) == ["whole", "early", "late"])
}

/// "Today" is the phone's date in the phone's zone: 23:30 in Chicago on 1 December is already 2 December in UTC,
/// but a to-do due on the 1st is still Today there, and Overdue once the phone passes midnight.
@Test func todayIsThePhonesDateAroundMidnight() throws {
    var utc = Calendar(identifier: .gregorian)
    utc.timeZone = TimeZone(identifier: "UTC")!
    let lateEvening = try #require(phone.date(from: DateComponents(year: 2026, month: 12, day: 1, hour: 23, minute: 30)))
    #expect(RemindersCalendar.dayName(lateEvening, in: phone) == "2026-12-01")
    #expect(RemindersCalendar.dayName(lateEvening, in: utc) == "2026-12-02")
    let due = todoItem("due", .accepted, due: "2026-12-01")
    let before = RemindersBoard.make(RemindersSnapshot(lists: lists, todos: [due]),
                                     today: RemindersCalendar.dayName(lateEvening, in: phone), filter: .all)
    #expect(before.groups.map(\.kind) == [.today])
    let afterMidnight = lateEvening.addingTimeInterval(31 * 60)
    let after = RemindersBoard.make(RemindersSnapshot(lists: lists, todos: [due]),
                                    today: RemindersCalendar.dayName(afterMidnight, in: phone), filter: .all)
    #expect(after.groups.map(\.kind) == [.overdue])
    // A non-Gregorian phone calendar still names the day as due dates are stored.
    var buddhist = Calendar(identifier: .buddhist)
    buddhist.timeZone = phoneZone
    #expect(RemindersCalendar.dayName(lateEvening, in: buddhist) == "2026-12-01")
}

@Test func theEditorsPickersRoundTripADueDate() throws {
    let timed = TodoDue(day: "2026-12-05", time: "08:15")
    let moment = try #require(RemindersCalendar.date(of: timed, in: phone))
    #expect(RemindersCalendar.due(from: moment, withTime: true, in: phone) == timed)
    #expect(RemindersCalendar.due(from: moment, withTime: false, in: phone) == TodoDue(day: "2026-12-05"))
    // A whole day seeds the time picker at 09:00.
    let whole = try #require(RemindersCalendar.date(of: TodoDue(day: "2026-12-05"), in: phone))
    #expect(phone.component(.hour, from: whole) == 9)
    #expect(RemindersCalendar.date(of: TodoDue(day: "2026-02-30"), in: phone) == nil)
    #expect(RemindersCalendar.date(ofDay: "not a day", in: phone) == nil)
}

// MARK: Lists, the badge and empty states

@Test func theListFilterShowsOneListAndFallsBackToAll() {
    let todos = [pulled("s"), todoItem("mine", .accepted), todoItem("chores", .accepted, list: "home"),
                 todoItem("chores-done", .done, list: "home")]
    let snapshot = RemindersSnapshot(lists: lists, todos: todos, pulledDays: 1)
    let homeBoard = RemindersBoard.make(snapshot, today: "2026-12-02", filter: .list("home"))
    #expect(homeBoard.filter == .list("home"))
    #expect(homeBoard.suggested.isEmpty)
    #expect(homeBoard.groups.flatMap(\.todos).map(\.id) == ["chores"])
    #expect(homeBoard.done.map(\.id) == ["chores-done"])
    // The badge counts every list's suggestions, whatever the filter.
    #expect(homeBoard.badge == 1)
    #expect(homeBoard.listName("home") == "Home")
    let own = RemindersBoard.make(snapshot, today: "2026-12-02", filter: .list(TodoList.defaultID))
    #expect(own.suggested.map(\.id) == ["s"])
    #expect(own.groups.flatMap(\.todos).map(\.id) == ["mine"])
    // A list deleted since it was chosen shows All.
    let gone = RemindersBoard.make(snapshot, today: "2026-12-02", filter: .list("deleted"))
    #expect(gone.filter == .all)
    #expect(gone.todos.count == 4)
    #expect(gone.defaultList.isDefault)
}

@Test func theBadgeCountsOnlySuggestionsAndHidesAtZero() {
    let todos = [pulled("a"), pulled("b", list: "home"), pulled("kept", .accepted), todoItem("done", .done)]
    #expect(RemindersBoard.badge(RemindersSnapshot(lists: lists, todos: todos)) == 2)
    #expect(RemindersBoard.badge(RemindersSnapshot(lists: lists, todos: [pulled("kept", .accepted)])) == 0)
    #expect(RemindersBoard.make(RemindersSnapshot(lists: lists, todos: todos), today: "2026-12-02", filter: .all).badge == 2)
}

@Test func emptyStatesSayWhyNothingIsListed() {
    let waiting = RemindersBoard.make(RemindersSnapshot(lists: lists, todos: [], pulledDays: 0), today: "2026-12-02", filter: .all)
    #expect(waiting.empty == .waitingForCharge)
    let nothing = RemindersBoard.make(RemindersSnapshot(lists: lists, todos: [], pulledDays: 3), today: "2026-12-02", filter: .all)
    #expect(nothing.empty == .nothingYet)
    let emptyList = RemindersBoard.make(RemindersSnapshot(lists: lists, todos: [todoItem("x", .accepted)], pulledDays: 1),
                                        today: "2026-12-02", filter: .list("home"))
    #expect(emptyList.empty == .emptyList)
    // Keeper's own words, never a transcript's.
    for text in [RemindersWording.waitingMessage, RemindersWording.nothingMessage, RemindersWording.simplerExtraction] {
        #expect(!text.isEmpty)
    }
    #expect(RemindersWording.waitingMessage.contains("charges"))
    #expect(RemindersWording.simplerExtraction.contains("simpler"))
}

// MARK: Transitions through the engine

private func book(_ store: MemoryTodoStore, marks: SwitchableMarks = SwitchableMarks(), index: AskIndex = AskIndex()) -> TodoBook {
    let counter = AskCounter()
    return TodoBook(store: store, index: index, marks: marks, timeZone: todoZone, now: { todoDate(12) }, makeID: { counter.id() })
}

private func board(_ book: TodoBook, filter: RemindersFilter = .all) async throws -> RemindersBoard {
    RemindersBoard.make(try await book.remindersSnapshot(), today: "2026-12-02", filter: filter)
}

@Test func acceptDismissDoneAndUndoMoveAToDoBetweenSections() async throws {
    let store = MemoryTodoStore()
    await store.seed([pulled("call the bank", due: "2026-12-03"), pulled("water the plants")])
    let book = book(store)
    var shown = try await board(book)
    #expect(shown.suggested.count == 2 && shown.groups.isEmpty && shown.badge == 2)
    let bank = try #require(shown.suggested.first { $0.text == "Item call the bank" })
    let plants = try #require(shown.suggested.first { $0.text == "Item water the plants" })
    #expect(RemindersAction.available(for: bank) == [.accept, .dismiss, .delete])

    // Accept: into its day group, and off the badge.
    try await book.apply(.accept, to: bank.id)
    shown = try await board(book)
    #expect(shown.groups.map(\.kind) == [.tomorrow])
    #expect(shown.groups[0].todos.map(\.id) == [bank.id])
    #expect(shown.badge == 1)
    #expect(RemindersAction.available(for: try #require(shown.todo(bank.id))) == [.done, .delete])

    // Dismiss: gone from the board.
    try await book.apply(.dismiss, to: plants.id)
    shown = try await board(book)
    #expect(shown.suggested.isEmpty && shown.badge == 0)
    #expect(shown.todo(plants.id) == nil)

    // Done, then undo.
    try await book.apply(.done, to: bank.id)
    shown = try await board(book)
    #expect(shown.groups.isEmpty && shown.done.map(\.id) == [bank.id])
    #expect(RemindersAction.available(for: shown.done[0]) == [.undo, .delete])
    try await book.apply(.undo, to: bank.id)
    shown = try await board(book)
    #expect(shown.done.isEmpty && shown.groups.flatMap(\.todos).map(\.id) == [bank.id])

    #expect(RemindersAction.accept.resultingState == .accepted && RemindersAction.undo.resultingState == .accepted)
    #expect(RemindersAction.dismiss.resultingState == .dismissed && RemindersAction.done.resultingState == .done)
    #expect(RemindersAction.delete.resultingState == nil)
}

@Test func aNewToDoHasNoSourceAndLandsInItsGroup() async throws {
    let store = MemoryTodoStore()
    let book = book(store)
    let made = try await book.add("Pick up the parcel", listID: TodoList.defaultID, due: TodoDue(day: "2026-12-02", time: "16:00"))
    #expect(made.origin == .manual && made.sources.isEmpty && made.state == .accepted)
    let shown = try await board(book)
    #expect(shown.groups.map(\.kind) == [.today])
    #expect(shown.badge == 0)
    #expect(await book.sources(of: made).isEmpty)
    #expect(RemindersWording.deleteMessage(made) == "Deletes this to-do from Keeper.")
    // Deleting a New to-do removes it.
    try await book.apply(.delete, to: made.id)
    #expect(try await board(book).todos.isEmpty)
}

@Test func theEditorWritesOnlyWhatChanged() async throws {
    let store = MemoryTodoStore()
    await store.seed([pulled("fix the fence")])
    let book = book(store)
    let list = try await book.createList(named: "Garden")
    let before = try #require(await store.todo("fix the fence"))
    // Nothing changed: nothing is written, and the suggestion stays undecided.
    try await book.save(before, text: " Item  fix the fence ", listID: before.listID, due: nil)
    #expect(await store.todo(before.id)?.edited == false)
    try await book.save(before, text: "Mend the fence", listID: list.id, due: TodoDue(day: "2026-12-04", time: "10:00"))
    let after = try #require(await store.todo(before.id))
    #expect(after.text == "Mend the fence" && after.listID == list.id && after.due == TodoDue(day: "2026-12-04", time: "10:00"))
    // Clearing the due date.
    try await book.save(after, text: after.text, listID: after.listID, due: nil)
    #expect(await store.todo(before.id)?.due == nil)
    await #expect(throws: TodoTextInvalid.self) { try await book.save(after, text: "   ", listID: after.listID, due: nil) }
}

@Test func deletingAListMovesItsToDosToKeepersOwnList() async throws {
    let store = MemoryTodoStore()
    let book = book(store)
    let garden = try await book.createList(named: "Garden")
    let made = try await book.add("Prune the roses", listID: garden.id)
    var shown = try await board(book, filter: .list(garden.id))
    #expect(shown.groups.flatMap(\.todos).map(\.id) == [made.id])
    #expect(RemindersWording.deleteListMessage(garden, defaultList: shown.defaultList)
        == "Deletes the list \u{201C}Garden\u{201D}. Its to-dos aren't deleted: they move to \u{201C}To-dos\u{201D}.")
    try await book.deleteList(garden.id)
    shown = try await board(book, filter: .list(garden.id))
    #expect(shown.filter == .all)
    #expect(shown.todo(made.id)?.listID == TodoList.defaultID)
    await #expect(throws: TodoDefaultListKept.self) { try await book.deleteList(TodoList.defaultID) }
}

// MARK: Private sources

@Test func filterPreviouslySavedFragmentsWithoutDiscardingTheOwnersChoices() async throws {
    let store = MemoryTodoStore()
    var fragment = pulled("fragment")
    fragment.text = "I need to be able to use this"
    var negated = pulled("negated")
    negated.text = "Call the office"
    negated.sources = [todoPassage(0, "We don't need to call the office.").source(quote: "We don't need to call the office")]
    var accepted = pulled("accepted", .accepted)
    accepted.text = fragment.text
    var edited = pulled("edited")
    edited.edited = true
    edited.text = fragment.text
    var actionable = pulled("specific")
    actionable.text = "You need to call Morgan"
    let rows = [fragment, negated, accepted, edited, actionable]
    await store.seed(rows)
    let snapshot = try await book(store).remindersSnapshot()
    #expect(Set(snapshot.todos.map(\.id)) == ["accepted", "edited", "specific"])
    #expect(RemindersBoard.badge(snapshot) == 2)
    #expect(snapshot.heldBack == 0)
    #expect(try await store.todos().count == rows.count)
}

@Test func aSuggestionFromAPrivateRecordingNeverShows() async throws {
    let store = MemoryTodoStore()
    let open = askID(10), marked = askID(20)
    await store.seed([pulled("open one", recording: open), pulled("hidden one", recording: marked),
                      pulled("kept one", .accepted, recording: marked)])
    let marks = SwitchableMarks()
    let book = book(store, marks: marks)
    #expect(try await book.remindersSnapshot().todos.count == 3)
    marks.set([marked])
    let snapshot = try await book.remindersSnapshot()
    // The undecided suggestion goes; the owner's accepted to-do stays.
    #expect(snapshot.todos.map(\.id).sorted() == ["kept one", "open one"])
    #expect(snapshot.heldBack == 1)
    #expect(RemindersBoard.make(snapshot, today: "2026-12-02", filter: .all).badge == 1)
}

@Test func aStaleReadShowsNoSuggestionsAndSourcesTimeOnly() {
    var read = RemindersRead<RemindersSnapshot>()
    #expect(read.shown(revision: 0) == nil)
    let token = read.beginRead()
    let snapshot = RemindersSnapshot(lists: lists, todos: [pulled("s"), todoItem("mine", .accepted)])
    let landed = read.loaded(snapshot, token: token, revision: 4)
    #expect(landed)
    #expect(read.shown(revision: 4)?.todos.count == 2)
    // A Private mark asked for since: no suggestion until a read under the new marks lands.
    #expect(read.shown(revision: 5)?.todos.map(\.id) == ["mine"])
    // A superseded read is dropped.
    let older = read.beginRead()
    let newer = read.beginRead()
    let dropped = !read.loaded(snapshot, token: older, revision: 5)
    #expect(dropped)
    #expect(read.isCurrent(newer) && !read.isCurrent(older))

    var sources = RemindersRead<[RemindersSourceRow]>()
    let source = todoPassage(3, "Call the bank.").source(quote: "Call the bank")
    let rows = [RemindersSourceRow(TodoSourceListing(source: source, content: .quote("Call the bank"))),
                RemindersSourceRow(TodoSourceListing(source: source, content: .sourceChanged))]
    let sourceToken = sources.beginRead()
    sources.loaded(rows, token: sourceToken, revision: 1)
    #expect(sources.shown(revision: 1)?.map(\.quote) == ["Call the bank", nil])
    #expect(sources.shown(revision: 2)?.map(\.quote) == [nil, nil])
    // GM6: while stale they say they wait for the marks, not that the recording is Private.
    #expect(sources.shown(revision: 2)?.map(\.note) == [RemindersWording.checkingSource, RemindersWording.checkingSource])
}

@Test func changedAndPrivateSourceRowsNeverShowWords() {
    let source = todoPassage(2, "I have to renew the passport.").source(quote: "renew the passport")
    let quoted = RemindersSourceRow(TodoSourceListing(source: source, content: .quote("renew the passport")))
    #expect(quoted.quote == "renew the passport" && quoted.note == nil && !quoted.changed)
    let changed = RemindersSourceRow(TodoSourceListing(source: source, content: .sourceChanged))
    #expect(changed.quote == nil && changed.changed)
    #expect(changed.note == RemindersWording.sourceChanged)
    #expect(!changed.note!.contains("passport"))
    let timeOnly = RemindersSourceRow(TodoSourceListing(source: source, content: .timeOnly))
    #expect(timeOnly.quote == nil && !timeOnly.changed)
    // GM6: why only its time shows, as far as the marks could tell, and never its words.
    #expect(timeOnly.note == RemindersWording.timeOnlySource)
    #expect(RemindersSourceRow(TodoSourceListing(source: source, content: .timeOnly), privacyKnown: false).note == RemindersWording.checkingSource)
    for row in [changed, timeOnly] { #expect(!(row.note ?? "").contains("passport")) }
    #expect(timeOnly.date == source.date)
    // Each still plays from its passage.
    for row in [quoted, changed, timeOnly] { #expect(row.route == .passage(recordingID: source.recordingID, offset: source.startOffset)) }
}

@Test func thePlayButtonOpensTheSourcesRecordingAtItsOffset() async throws {
    let index = AskIndex()
    let id = askID(30)
    index.add(id, day: "2026-12-02", ["Opening words.", "I must post the forms today."])
    let passage = try #require(try await index.passages(ofRecording: id, ordinals: 1...1).passages.first)
    let source = TodoSource(recordingID: id, ordinal: 1, startOffset: passage.startOffset, endOffset: passage.endOffset, date: passage.date,
                            quote: "post the forms", passageHash: passage.hash, recordingRevision: passage.sourceRevision,
                            sourceVersion: passage.version)
    let todo = todoItem("forms", .accepted, sources: [source])
    let rows = await book(MemoryTodoStore(), index: index).sources(of: todo).map(RemindersSourceRow.init)
    #expect(rows.map(\.quote) == ["post the forms"])
    #expect(rows.map(\.route) == [.passage(recordingID: id, offset: passage.startOffset)])
    #expect(RemindersRoute.playing(source.link) == .passage(recordingID: id, offset: passage.startOffset))
    #expect(RemindersRoute.playing(PassageLink(recordingID: "dev:1:e1:7:0", offset: 42.5))
        == .passage(recordingID: "dev:1:e1:7:0", offset: 42.5))
}

// MARK: Review round 1 of PR #63

/// R5: a due time in the hour a spring-forward change skips (02:30 on 14 March 2027 in Chicago) is kept by the
/// editor unless the owner changes the date: Save, Accept, Dismiss and Done never rewrite it or mark it edited.
@Test func aDueTimeInTheSkippedHourSurvivesTheEditor() async throws {
    let gap = TodoDue(day: "2027-03-14", time: "02:30")
    let todo = Todo(id: "cat", text: "Feed the cat", state: .suggested, due: gap, origin: .extracted, day: "2027-03-13",
                    created: todoDate(), updated: todoDate(), sources: [todoPassage(0, "Feed the cat at 2:30.").source(quote: "Feed the cat")])
    let store = MemoryTodoStore()
    await store.seed([todo])
    // The detail sheet seeds its pickers from the stored due date and saves what they say (`RemindersDueEditor`).
    // The time picker can only show 03:00 there; untouched, the stored 02:30 is what is saved.
    let editor = RemindersDueEditor(gap, in: phone)
    #expect(RemindersCalendar.due(from: editor.date, withTime: true, in: phone) == TodoDue(day: "2027-03-14", time: "03:00"))
    #expect(!editor.touched)
    try await book(store).save(todo, text: todo.text, listID: todo.listID, due: editor.due(in: phone))
    let after = try #require(await store.todo("cat"))
    #expect(after.due == gap)
    #expect(!after.edited)
    // Changing a picker saves what it says.
    var later = editor
    later.date = try #require(phone.date(from: DateComponents(year: 2027, month: 3, day: 14, hour: 4, minute: 15)))
    #expect(later.touched && later.due(in: phone) == TodoDue(day: "2027-03-14", time: "04:15"))
    var wholeDay = editor
    wholeDay.hasTime = false
    #expect(wholeDay.due(in: phone) == TodoDue(day: "2027-03-14"))
    var cleared = editor
    cleared.hasDue = false
    #expect(cleared.due(in: phone) == nil)
    // Switching the time off and on again, the date untouched, keeps the stored time.
    var back = wholeDay
    back.hasTime = true
    #expect(!back.touched && back.due(in: phone) == gap)
    // No due date: nothing until the owner adds one, which starts at 09:00 that day.
    let noon = try #require(phone.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 12)))
    var none = RemindersDueEditor(nil, in: phone, now: noon)
    #expect(none.due(in: phone) == nil)
    none.hasDue = true
    #expect(none.due(in: phone) == TodoDue(day: "2026-12-02"))
    none.hasTime = true
    #expect(none.due(in: phone) == TodoDue(day: "2026-12-02", time: "09:00"))
}

/// R3: an action's failure stays shown through the reads it triggers; only the next action that succeeds clears it.
@Test func anActionsFailureOutlivesTheReadsItTriggers() {
    var problems = RemindersProblems()
    #expect(problems.shown == nil)
    problems.actionFailed(RemindersWording.couldNotSave)
    problems.readSucceeded()
    #expect(problems.shown == RemindersWording.couldNotSave)
    problems.readFailed(RemindersWording.couldNotRead)
    #expect(problems.shown == RemindersWording.couldNotSave)
    problems.actionSucceeded()
    #expect(problems.shown == RemindersWording.couldNotRead)
    problems.readSucceeded()
    #expect(problems.shown == nil)
}

/// R4: a value set aside shows as stale (sources time only) until the next read lands; a read begun before it was
/// set aside still lands, so a fresh read the screen started first is never lost.
@Test func aSetAsideReadShowsTimeOnlyUntilTheNextLands() {
    var sources = RemindersRead<[RemindersSourceRow]>()
    let source = todoPassage(3, "Call the bank.").source(quote: "Call the bank")
    let rows = [RemindersSourceRow(TodoSourceListing(source: source, content: .quote("Call the bank")))]
    let first = sources.beginRead()
    sources.loaded(rows, token: first, revision: 1)
    #expect(sources.shown(revision: 1)?.map(\.quote) == ["Call the bank"])
    sources.invalidate()
    #expect(sources.isStale(revision: 1))
    #expect(sources.shown(revision: 1)?.map(\.quote) == [nil])
    #expect(sources.value == rows)
    let next = sources.beginRead()
    sources.invalidate()
    let changed = [RemindersSourceRow(TodoSourceListing(source: source, content: .sourceChanged))]
    let landed = sources.loaded(changed, token: next, revision: 1)
    #expect(landed)
    #expect(!sources.isStale(revision: 1))
    #expect(sources.shown(revision: 1)?.map(\.changed) == [true])
}

/// A store whose days have been pulled: `MemoryTodoStore` with `todoDays()` answering `days`.
private actor PulledDaysStore: TodoStore {
    let base = MemoryTodoStore()
    let days: [TodoDayRecord]

    init(days: [TodoDayRecord]) { self.days = days }

    func todoLists() async throws -> [TodoList] { await base.todoLists() }
    func todos() async throws -> [Todo] { await base.todos() }
    func todo(_ id: String) async throws -> Todo? { await base.todo(id) }
    func todoDays() async throws -> [TodoDayRecord] { days }
    func todoChunks(onDay day: String) async throws -> [String: String] { await base.todoChunks(onDay: day) }
    func beginTodoDay(_ day: String, keeping chunks: Set<String>, stillCurrent: @escaping @Sendable () -> Bool) async throws -> TodoDayStart {
        await base.beginTodoDay(day, keeping: chunks, stillCurrent: stillCurrent)
    }
    func storeTodoChunk(_ suggestions: TodoChunkSuggestions, makeID: @escaping @Sendable () -> String,
                        stillCurrent: @escaping @Sendable () -> Bool) async throws -> Int {
        await base.storeTodoChunk(suggestions, makeID: makeID, stillCurrent: stillCurrent)
    }
    func finishTodoDay(_ record: TodoDayRecord, stillCurrent: @escaping @Sendable () -> Bool) async throws {
        await base.finishTodoDay(record, stillCurrent: stillCurrent)
    }
    func undecidedSuggestionRecordings() async throws -> (recordings: Set<String>, unsourced: Bool) {
        await base.undecidedSuggestionRecordings()
    }
    func removeUndecidedSuggestions(judged: Set<String>, marked: Set<String>, everything: Bool) async throws -> Int {
        await base.removeUndecidedSuggestions(judged: judged, marked: marked, everything: everything)
    }
    func addTodo(_ todo: Todo) async throws { try await base.addTodo(todo) }
    func setTodoState(_ id: String, to state: TodoState, at date: Date) async throws { try await base.setTodoState(id, to: state, at: date) }
    func editTodoText(_ id: String, to text: String, at date: Date) async throws { try await base.editTodoText(id, to: text, at: date) }
    func setTodoDue(_ id: String, to due: TodoDue?, at date: Date) async throws { try await base.setTodoDue(id, to: due, at: date) }
    func moveTodo(_ id: String, toList listID: String, at date: Date) async throws { try await base.moveTodo(id, toList: listID, at: date) }
    func deleteTodo(_ id: String, at date: Date) async throws { try await base.deleteTodo(id, at: date) }
    func createTodoList(_ list: TodoList) async throws { await base.createTodoList(list) }
    func renameTodoList(_ id: String, to name: String) async throws { try await base.renameTodoList(id, to: name) }
    func deleteTodoList(_ id: String) async throws { try await base.deleteTodoList(id) }
}

/// R8: the snapshot counts the days the charging run has pulled, so the tab tells "to-dos arrive after a charge"
/// (none pulled) from "no to-dos yet" (pulled, nothing found).
@Test func theSnapshotCountsPulledDaysForTheEmptyState() async throws {
    let none = TodoBook(store: PulledDaysStore(days: []), index: AskIndex(), marks: SwitchableMarks(), timeZone: todoZone)
    let waiting = try await none.remindersSnapshot()
    #expect(waiting.pulledDays == 0)
    #expect(RemindersBoard.make(waiting, today: "2026-12-02", filter: .all).empty == .waitingForCharge)
    let days = ["2026-11-30", "2026-12-01"].map { TodoDayRecord(day: $0, fingerprint: "f-\($0)", writer: TodoWriterKey.extractive, updated: todoDate()) }
    let read = TodoBook(store: PulledDaysStore(days: days), index: AskIndex(), marks: SwitchableMarks(), timeZone: todoZone)
    let nothing = try await read.remindersSnapshot()
    #expect(nothing.pulledDays == 2)
    #expect(RemindersBoard.make(nothing, today: "2026-12-02", filter: .all).empty == .nothingYet)
}

// MARK: Gemini's review of PR #63

/// Nit: suggestions held back by the Private marks are there, only not listed, so the board says so with its
/// held-back note and shows no "no to-dos yet" or "arrive after a charge" state.
@Test func heldBackSuggestionsAreNotCalledNothingYet() {
    let lists = [TodoList(id: TodoList.defaultID, name: TodoList.defaultName, position: 0, created: Date(timeIntervalSinceReferenceDate: 0))]
    let held = RemindersBoard.make(RemindersSnapshot(lists: lists, todos: [], heldBack: 2, pulledDays: 3), today: "2026-12-02", filter: .all)
    #expect(held.empty == nil)
    let first = RemindersBoard.make(RemindersSnapshot(lists: lists, todos: [], heldBack: 1, pulledDays: 0), today: "2026-12-02", filter: .all)
    #expect(first.empty == nil)
    let none = RemindersBoard.make(RemindersSnapshot(lists: lists, todos: [], heldBack: 0, pulledDays: 3), today: "2026-12-02", filter: .all)
    #expect(none.empty == .nothingYet)
}

/// Nit (with R5): the phone-day arithmetic around daylight-saving changes and on names that are no day or time.
@Test func theCalendarHandlesDaylightSavingAndInvalidNames() throws {
    // Spring forward (02:00 to 03:00 on 2027-03-14 in Chicago): the skipped 02:30 can only be drawn as 03:00, on
    // the same day, which is why the editor saves the stored value back untouched (R5).
    let gap = try #require(RemindersCalendar.date(of: TodoDue(day: "2027-03-14", time: "02:30"), in: phone))
    #expect(RemindersCalendar.dayName(gap, in: phone) == "2027-03-14")
    #expect(RemindersCalendar.due(from: gap, withTime: true, in: phone) == TodoDue(day: "2027-03-14", time: "03:00"))
    // Times either side of the gap round-trip.
    for time in ["01:59", "03:00", "23:59", "00:00"] {
        let due = TodoDue(day: "2027-03-14", time: time)
        let date = try #require(RemindersCalendar.date(of: due, in: phone))
        #expect(RemindersCalendar.due(from: date, withTime: true, in: phone) == due)
    }
    // Fall back (01:00 to 01:59 happens twice on 2026-11-01): the repeated time round-trips.
    let twice = TodoDue(day: "2026-11-01", time: "01:30")
    let repeated = try #require(RemindersCalendar.date(of: twice, in: phone))
    #expect(RemindersCalendar.due(from: repeated, withTime: true, in: phone) == twice)
    // Each changeover day is one day: noon names it, and a whole-day due date keeps no time.
    for day in ["2027-03-14", "2026-11-01"] {
        let noon = try #require(RemindersCalendar.date(ofDay: day, in: phone))
        #expect(RemindersCalendar.dayName(noon, in: phone) == day)
        #expect(RemindersCalendar.due(from: noon, withTime: false, in: phone) == TodoDue(day: day))
    }
    // Names that are no day or no time give no date.
    for day in ["2026-02-30", "2026-13-01", "2026-1-01", "26-01-01", ""] {
        #expect(RemindersCalendar.date(ofDay: day, in: phone) == nil, "\(day)")
        #expect(RemindersCalendar.date(of: TodoDue(day: day), in: phone) == nil, "\(day)")
    }
    for time in ["24:00", "09:60", "9:00", "ab:cd", "09:00:00", ""] {
        #expect(RemindersCalendar.date(of: TodoDue(day: "2026-12-02", time: time), in: phone) == nil, "\(time)")
    }
}

/// GM2: while the marks can't judge (a day marked and the privacy index stale), the tab's read brings the index up to
/// date first, so a suggestion from a recording that isn't Private shows and its sources show their quotes; with the
/// marks able to judge, nothing is refreshed; and a refresh that can't help leaves the read saying the marks
/// couldn't judge rather than that the recordings are Private.
@Test func theTabsReadsBringThePrivacyIndexUpToDateFirst() async throws {
    let index = AskIndex()
    let id = askID(40)
    index.add(id, day: "2026-12-02", ["I must post the forms today."])
    let passage = try #require(try await index.passages(ofRecording: id, ordinals: 0...0).passages.first)
    let source = TodoSource(recordingID: id, ordinal: 0, startOffset: passage.startOffset, endOffset: passage.endOffset, date: passage.date,
                            quote: "post the forms", passageHash: passage.hash, recordingRevision: passage.sourceRevision,
                            sourceVersion: passage.version)
    let todo = todoItem("forms", .suggested, sources: [source])
    let store = MemoryTodoStore()
    await store.seed([todo])
    // A stale index with a day marked: the marks judge every recording Private and say they can't judge.
    let marks = SwitchableMarks([id])
    marks.setUnavailable("still checking")
    let refreshes = RefreshCounter()
    let current: @Sendable () async -> Void = {
        await refreshes.add()
        marks.set([])
        marks.setUnavailable(nil)
    }
    let book = book(store, marks: marks, index: index)
    let snapshot = try await book.remindersSnapshot(refreshingIndex: current)
    #expect(await refreshes.count == 1)
    #expect(snapshot.todos.map(\.id) == ["forms"] && snapshot.heldBack == 0 && snapshot.privacyKnown)
    #expect(RemindersBoard.badge(snapshot) == 1)
    // The sheet's sources, likewise.
    marks.set([id])
    marks.setUnavailable("still checking")
    let rows = await book.remindersSources(of: todo, refreshingIndex: current)
    #expect(await refreshes.count == 2)
    #expect(rows.map(\.quote) == ["post the forms"])
    // Marks that can judge: no refresh.
    _ = try await book.remindersSnapshot(refreshingIndex: current)
    _ = await book.remindersSources(of: todo, refreshingIndex: current)
    #expect(await refreshes.count == 2)
    // A refresh that can't bring the index up to date (a locked iPhone): held back, waiting for the marks.
    marks.set([id])
    marks.setUnavailable("still checking")
    let stuck = try await book.remindersSnapshot(refreshingIndex: { await refreshes.add() })
    #expect(stuck.todos.isEmpty && stuck.heldBack == 1 && !stuck.privacyKnown)
    let waiting = RemindersBoard.make(stuck, today: "2026-12-02", filter: .all)
    #expect(waiting.heldBackNote == RemindersWording.heldBackNote(known: false))
    #expect(waiting.empty == nil)
    let stuckRows = await book.remindersSources(of: todo, refreshingIndex: { await refreshes.add() })
    #expect(stuckRows.map(\.quote) == [nil])
    #expect(stuckRows.map(\.note) == [RemindersWording.checkingSource])
}

private actor RefreshCounter {
    private(set) var count = 0
    func add() { count += 1 }
}

/// GM6: the held-back note says Private only as far as the marks could tell, and a stale read's hidden suggestions
/// count as waiting for the marks.
@Test func theHeldBackNoteSaysPrivateOnlyWhenTheMarksJudged() {
    let judged = RemindersBoard.make(RemindersSnapshot(lists: lists, todos: [todoItem("mine", .accepted)], heldBack: 1), today: "2026-12-02", filter: .all)
    #expect(judged.heldBackNote == RemindersWording.heldBackNote(known: true))
    let none = RemindersBoard.make(RemindersSnapshot(lists: lists, todos: [todoItem("mine", .accepted)]), today: "2026-12-02", filter: .all)
    #expect(none.heldBackNote == nil)
    let stale = RemindersSnapshot(lists: lists, todos: [pulled("s"), todoItem("mine", .accepted)]).withoutSuggestions
    #expect(stale.heldBack == 1 && !stale.privacyKnown)
    #expect(RemindersBoard.make(stale, today: "2026-12-02", filter: .all).heldBackNote == RemindersWording.heldBackNote(known: false))
    #expect(RemindersWording.heldBackNote(known: false) != RemindersWording.heldBackNote(known: true))
    #expect(!RemindersWording.heldBackNote(known: false).contains("Private now"))
    #expect(!RemindersWording.checkingSource.contains("Private now"))
}

/// GM3: an open sheet finds its to-do in the whole read, whatever the list filter; a stale read hides a
/// suggestion's words but keeps the sheet; only a read under the current marks that no longer lists the to-do
/// closes it.
@Test func theDetailSheetClosesOnlyWhenACurrentReadLacksItsToDo() {
    var read = RemindersRead<RemindersSnapshot>()
    #expect(read.sheet(for: "s", revision: 1) == .waiting)
    let suggestion = pulled("s", list: "home")
    let mine = todoItem("mine", .accepted)
    read.loaded(RemindersSnapshot(lists: lists, todos: [suggestion, mine]), token: read.beginRead(), revision: 1)
    // Under a filter that doesn't list it, it is still found (a failed partial save that moved it, GM3 c).
    #expect(RemindersBoard.make(read.value!, today: "2026-12-02", filter: .list(TodoList.defaultID)).todo("s") == nil)
    #expect(read.sheet(for: "s", revision: 1) == .todo(suggestion, hidden: false))
    // A mark asked for since (GM3 a): its words wait, the sheet stays.
    #expect(read.sheet(for: "s", revision: 2) == .todo(suggestion, hidden: true))
    #expect(read.sheet(for: "mine", revision: 2) == .todo(mine, hidden: false))
    // A read under the new marks without it: gone. One with it: shown again.
    read.loaded(RemindersSnapshot(lists: lists, todos: [mine], heldBack: 1), token: read.beginRead(), revision: 2)
    #expect(read.sheet(for: "s", revision: 2) == .gone)
    // A stale read without it never closes it.
    #expect(read.sheet(for: "s", revision: 3) == .waiting)
    // Nor does a read whose marks couldn't judge, which leaves every suggestion out.
    read.loaded(RemindersSnapshot(lists: lists, todos: [mine], heldBack: 1, privacyKnown: false), token: read.beginRead(), revision: 2)
    #expect(read.sheet(for: "s", revision: 2) == .waiting)
    // A dismissed to-do is gone.
    var dismissed = mine
    dismissed.state = .dismissed
    read.loaded(RemindersSnapshot(lists: lists, todos: [dismissed]), token: read.beginRead(), revision: 3)
    #expect(read.sheet(for: "mine", revision: 3) == .gone)
}

/// GM3 b: a charging run updates an open suggestion's text and due date. Fields the owner left alone follow the
/// update and are never written back over it, so Accept keeps the run's words and doesn't mark the to-do edited;
/// a field the owner changed is saved as they left it.
@Test func untouchedFieldsFollowAChargingRunAndAreNeverWrittenBack() async throws {
    let store = MemoryTodoStore()
    let opened = pulled("forms", due: "2026-12-03")
    await store.seed([opened])
    let book = book(store)
    var draft = RemindersDraft(opened, in: phone)
    // The charging run rewrites the suggestion while the sheet is open.
    var latest = opened
    latest.text = "Post the forms before noon"
    latest.due = TodoDue(day: "2026-12-04", time: "11:00")
    await store.seed([latest])
    // Untouched: nothing is written, whether or not the sheet saw the update yet.
    #expect(draft.edits(onto: latest, in: phone) == RemindersEdits(text: latest.text, listID: latest.listID, due: latest.due))
    try await book.save(draft, onto: latest, in: phone)
    try await book.apply(.accept, to: latest.id)
    let accepted = try #require(await store.todo("forms"))
    #expect(accepted.text == "Post the forms before noon" && accepted.due == latest.due && !accepted.edited)
    #expect(accepted.state == .accepted)
    // The sheet follows the update for every untouched field.
    draft.follow(latest, in: phone)
    #expect(draft.text == latest.text && draft.due.due(in: phone) == latest.due && !draft.due.touched)
    // A field the owner changed is kept through an update and saved; the others still follow.
    draft.listID = "home"
    var again = accepted
    again.text = "Post the forms by noon"
    draft.follow(again, in: phone)
    #expect(draft.listID == "home" && draft.text == "Post the forms by noon")
    #expect(draft.edits(onto: again, in: phone) == RemindersEdits(text: again.text, listID: "home", due: again.due))
    draft.text = "Post the forms"
    #expect(draft.edits(onto: again, in: phone).text == "Post the forms")
}

/// GM5: a count shows only while it was read under the current Private marks, and not after it was set aside.
@Test func theBadgeShowsOnlyACountReadUnderTheCurrentMarks() {
    var badge = RemindersRead<Int>()
    #expect(badge.current(revision: 0) == nil)
    badge.loaded(3, token: badge.beginRead(), revision: 4)
    #expect(badge.current(revision: 4) == 3)
    #expect(badge.current(revision: 5) == nil)
    badge.invalidate()
    #expect(badge.current(revision: 4) == nil)
    badge.loaded(2, token: badge.beginRead(), revision: 5)
    #expect(badge.current(revision: 5) == 2)
}

/// GM8: Dismiss (and Delete) save no edit first; Accept, Done and Undo save the edits, then act.
@Test func dismissSavesNoEditFirst() async throws {
    #expect(RemindersAction.allCases.filter(\.savesEditsFirst) == [.accept, .done, .undo])
    // Text too long to save never blocks turning the suggestion down.
    let store = MemoryTodoStore()
    let suggestion = pulled("forms")
    await store.seed([suggestion])
    let book = book(store)
    var draft = RemindersDraft(suggestion, in: phone)
    draft.text = String(repeating: "x", count: TodoExtraction.maximumText + 1)
    await #expect(throws: TodoTextInvalid.self) { try await book.save(draft, onto: suggestion, in: phone) }
    try await book.apply(.dismiss, to: suggestion.id)
    #expect(await store.todo("forms")?.state == .dismissed)
}

// MARK: Codex's review of 0518cf5

/// P2 (r4892752235): an edited suggestion's sheet is open across a foreground read whose marks couldn't judge, so
/// the read leaves the suggestion out. The sheet keeps the to-do it last showed, words and quotes hidden, instead
/// of a progress view that would unmount it and drop the draft; when the suggestion reads again it shows again,
/// and only a read under the current marks without it closes the sheet.
@Test func theSheetKeepsItsToDoWhileAReadCantJudgeIt() {
    let suggestion = pulled("s")
    let mine = todoItem("mine", .accepted)
    var read = RemindersRead<RemindersSnapshot>()
    var memory = RemindersSheetMemory()
    read.loaded(RemindersSnapshot(lists: lists, todos: [suggestion, mine]), token: read.beginRead(), revision: 1)
    memory.remember(read.sheet(for: "s", revision: 1))
    #expect(memory.content(for: "s", in: read, revision: 1) == .todo(suggestion, hidden: false))
    // The foreground read can't judge: the suggestion is left out.
    read.loaded(RemindersSnapshot(lists: lists, todos: [mine], heldBack: 1, privacyKnown: false), token: read.beginRead(), revision: 1)
    #expect(read.sheet(for: "s", revision: 1) == .waiting)
    memory.remember(read.sheet(for: "s", revision: 1))
    #expect(memory.content(for: "s", in: read, revision: 1) == .todo(suggestion, hidden: true))
    // Its sources show their time only meanwhile.
    var sources = RemindersRead<[RemindersSourceRow]>()
    let quoted = RemindersSourceRow(TodoSourceListing(source: suggestion.sources[0], content: .quote("s")))
    sources.loaded([quoted], token: sources.beginRead(), revision: 1)
    #expect(sources.shown(revision: 1, hidden: false)?.map(\.quote) == ["s"])
    #expect(sources.shown(revision: 1, hidden: true)?.map(\.quote) == [nil])
    // Another to-do's sheet never borrows it.
    #expect(memory.content(for: "other", in: read, revision: 1) == .waiting)
    // It reads again: shown again.
    read.loaded(RemindersSnapshot(lists: lists, todos: [suggestion, mine]), token: read.beginRead(), revision: 1)
    memory.remember(read.sheet(for: "s", revision: 1))
    #expect(memory.content(for: "s", in: read, revision: 1) == .todo(suggestion, hidden: false))
    // A read under the current marks without it: gone, and forgotten.
    read.loaded(RemindersSnapshot(lists: lists, todos: [mine], heldBack: 1), token: read.beginRead(), revision: 1)
    #expect(memory.content(for: "s", in: read, revision: 1) == .gone)
    memory.remember(read.sheet(for: "s", revision: 1))
    #expect(memory.last == nil)
    // Closing the sheet forgets it too.
    memory.remember(.todo(mine, hidden: false))
    memory.remember(nil)
    #expect(memory.last == nil)
}

// MARK: Review round 2 of PR #63

/// S9: suggestions held back elsewhere never hide another list's empty state, nor put the held-back note on it.
@Test func aListFilterSpeaksOnlyOfItsOwnHeldBackSuggestions() {
    // Keeper's own list has a to-do, Home has none, and one suggestion is held back (not in Home).
    let snapshot = RemindersSnapshot(lists: lists, todos: [todoItem("mine", .accepted)], heldBack: 1, pulledDays: 3)
    let home = RemindersBoard.make(snapshot, today: "2026-12-02", filter: .list("home"))
    #expect(home.empty == .emptyList)
    #expect(home.heldBackNote == nil)
    let all = RemindersBoard.make(snapshot, today: "2026-12-02", filter: .all)
    #expect(all.empty == nil && all.heldBackNote != nil)
}

/// S9: held back by list. A list holding a held-back suggestion says so; the others show their own empty state;
/// a read counts them by list, and so does a stale read's hiding.
@Test func heldBackSuggestionsAreCountedByList() async throws {
    let work = TodoList(id: "work", name: "Work", position: 2, created: todoDate())
    let snapshot = RemindersSnapshot(lists: lists + [work], todos: [todoItem("mine", .accepted)], heldBack: 1,
                                     heldBackByList: ["home": 1], pulledDays: 3)
    let home = RemindersBoard.make(snapshot, today: "2026-12-02", filter: .list("home"))
    #expect(home.empty == nil && home.heldBackNote != nil)
    let other = RemindersBoard.make(snapshot, today: "2026-12-02", filter: .list("work"))
    #expect(other.empty == .emptyList && other.heldBackNote == nil)
    // A read counts them by list.
    let store = MemoryTodoStore()
    let marked = askID(20)
    await store.seed([pulled("a", recording: marked, list: "home"), pulled("b", recording: marked), pulled("c", recording: askID(10))])
    let marks = SwitchableMarks([marked])
    let read = try await book(store, marks: marks).remindersSnapshot()
    #expect(read.heldBack == 2 && read.heldBackByList == ["home": 1, TodoList.defaultID: 1])
    // A stale read hides its suggestions by list too.
    let stale = RemindersSnapshot(lists: lists, todos: [pulled("s", list: "home"), todoItem("mine", .accepted)]).withoutSuggestions
    #expect(stale.heldBackByList == ["home": 1])
}

/// S2/S4/S7: a badge read whose marks couldn't judge is no count, hidden and waiting to read again, never a real
/// zero; a count read under the current marks shows.
@Test func aBadgeReadThatCouldntJudgeWaitsForTheMarks() {
    let waiting = RemindersSnapshot(lists: lists, todos: [], heldBack: 2, privacyKnown: false)
    #expect(RemindersBoard.badgeRead(waiting) == .waitingForMarks)
    #expect(RemindersBoard.badgeRead(RemindersSnapshot(lists: lists, todos: [pulled("s")])) == .count(1))
    #expect(RemindersBoard.badgeRead(RemindersSnapshot(lists: lists, todos: [])) == .count(0))
    var badge = RemindersRead<RemindersBadge>()
    #expect(badge.badge(revision: 0) == 0 && !badge.waitsForMarks)
    badge.loaded(.waitingForMarks, token: badge.beginRead(), revision: 1)
    #expect(badge.badge(revision: 1) == 0 && badge.waitsForMarks)
    badge.loaded(.count(3), token: badge.beginRead(), revision: 1)
    #expect(badge.badge(revision: 1) == 3 && !badge.waitsForMarks)
    #expect(badge.badge(revision: 2) == 0)
}

/// S1/S3/S5/S6: rows read while the marks couldn't judge say they wait for the marks, so the sheet reads them again
/// when the archive opens or changes; rows read once the marks can judge don't.
@Test func sourceRowsReadBeforeTheMarksCouldJudgeWaitForThem() {
    let source = todoPassage(3, "Call the bank.").source(quote: "Call the bank")
    var sources = RemindersRead<[RemindersSourceRow]>()
    #expect(!sources.waitsForMarks)
    sources.loaded([RemindersSourceRow(TodoSourceListing(source: source, content: .timeOnly), privacyKnown: false)],
                   token: sources.beginRead(), revision: 1)
    #expect(sources.waitsForMarks)
    sources.loaded([RemindersSourceRow(TodoSourceListing(source: source, content: .quote("Call the bank")))], token: sources.beginRead(), revision: 1)
    #expect(!sources.waitsForMarks)
    sources.loaded([RemindersSourceRow(TodoSourceListing(source: source, content: .timeOnly))], token: sources.beginRead(), revision: 1)
    #expect(!sources.waitsForMarks)
}

/// S8: the owner can close an action's failure line; a read's problem stays until a read succeeds.
@Test func anActionsFailureLineCanBeDismissed() {
    var problems = RemindersProblems()
    problems.readFailed(RemindersWording.couldNotRead)
    problems.actionFailed(RemindersWording.couldNotSave)
    #expect(problems.shown == RemindersWording.couldNotSave)
    problems.dismissAction()
    #expect(problems.action == nil && problems.shown == RemindersWording.couldNotRead)
}

@Test func retryingAPartialSaveCanRestoreTheOriginalText() async throws {
    let store = MemoryTodoStore()
    let book = book(store)
    let opened = try await book.add("Post the forms")
    var draft = RemindersDraft(opened, in: phone)
    draft.text = "Post the forms by noon"
    draft.listID = "missing"
    // The text is saved before the move fails. The sheet stays open and follows the reload.
    await #expect(throws: TodoNotFound.self) { try await book.save(draft, onto: opened, in: phone) }
    let partial = try #require(await store.todo(opened.id))
    #expect(partial.text == draft.text && partial.listID == opened.listID)
    draft.follow(partial, in: phone)
    #expect(draft.listID == "missing")
    draft.text = opened.text
    draft.listID = opened.listID
    try await book.save(draft, onto: partial, in: phone)
    #expect(await store.todo(opened.id)?.text == opened.text)
}

@Test func aReloadAfterSavingLetsTheOwnerRestoreTheListAndDate() {
    let opened = todoItem("forms", .accepted, due: "2026-12-03")
    var draft = RemindersDraft(opened, in: phone)
    let originalDate = draft.due.date
    draft.listID = home.id
    draft.due.hasDue = false
    // The save succeeded but the following action failed, so the sheet remains open.
    var saved = opened
    saved.listID = home.id
    saved.due = nil
    draft.follow(saved, in: phone)
    draft.listID = opened.listID
    draft.due.date = originalDate
    draft.due.hasDue = true
    let edits = draft.edits(onto: saved, in: phone)
    #expect(edits.listID == opened.listID)
    #expect(edits.due == opened.due)
}

@Test func aDueDateEditedDuringReloadCanReturnToItsOriginalValue() async throws {
    let now = todoDate(15, day: 5)
    for original in [nil, "2026-12-03"] {
        let store = MemoryTodoStore()
        let opened = pulled("forms", due: original)
        var draft = RemindersDraft(opened, in: phone, now: now)
        let originalDate = draft.due.date
        draft.due.hasDue = true
        draft.due.date = now

        // A charging run supplies a third value while the owner is editing.
        var latest = opened
        latest.due = TodoDue(day: "2026-12-04")
        await store.seed([latest])
        draft.follow(latest, in: phone, now: now)
        #expect(draft.edits(onto: latest, in: phone).due == TodoDue(day: "2026-12-05"))

        // Restoring the opening value is now a change relative to the store.
        draft.due.date = originalDate
        draft.due.hasDue = original != nil
        let book = book(store)
        try await book.save(draft, onto: latest, in: phone)
        let saved = try #require(await store.todo(latest.id))
        #expect(saved.due == opened.due)
    }
}

@Test func aReloadPreservesAnUntouchedDueTimeInTheSkippedHour() {
    var latest = pulled("forms")
    var draft = RemindersDraft(latest, in: phone)
    latest.due = TodoDue(day: "2027-03-14", time: "02:30")
    draft.follow(latest, in: phone)
    #expect(!draft.due.touched)
    #expect(draft.edits(onto: latest, in: phone).due == latest.due)
}

@Test func aReloadWithASkippedHourKeepsAnExplicitTimeEdit() async throws {
    let selected = TodoDue(day: "2027-03-14", time: "03:00")
    let selectedDate = try #require(RemindersCalendar.date(of: selected, in: phone))
    for first in ["03:00", "04:00"] {
        var latest = pulled("forms")
        var draft = RemindersDraft(latest, in: phone)
        draft.due.hasDue = true
        draft.due.hasTime = true
        let initial = TodoDue(day: selected.day, time: first)
        draft.due.date = try #require(RemindersCalendar.date(of: initial, in: phone))

        // The reloaded time and the owner's 03:00 look identical on the picker.
        latest.due = TodoDue(day: selected.day, time: "02:30")
        draft.follow(latest, in: phone)
        #expect(draft.edits(onto: latest, in: phone).due == initial)
        draft.due.date = selectedDate
        #expect(draft.due.touched)

        let store = MemoryTodoStore()
        await store.seed([latest])
        try await book(store).save(draft, onto: latest, in: phone)
        let saved = try #require(await store.todo(latest.id))
        #expect(saved.due == selected)
        draft.follow(saved, in: phone)
        #expect(!draft.due.touched)
    }
}
