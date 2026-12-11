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
    #expect(try await store.todo(before.id)?.edited == false)
    try await book.save(before, text: "Mend the fence", listID: list.id, due: TodoDue(day: "2026-12-04", time: "10:00"))
    let after = try #require(await store.todo(before.id))
    #expect(after.text == "Mend the fence" && after.listID == list.id && after.due == TodoDue(day: "2026-12-04", time: "10:00"))
    // Clearing the due date.
    try await book.save(after, text: after.text, listID: after.listID, due: nil)
    #expect(try await store.todo(before.id)?.due == nil)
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
    #expect(sources.shown(revision: 2)?.map(\.note) == [nil, nil])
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
    #expect(timeOnly.quote == nil && timeOnly.note == nil && !timeOnly.changed)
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
