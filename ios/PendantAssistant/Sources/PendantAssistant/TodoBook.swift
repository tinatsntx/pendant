import Foundation
import PendantModels

/// A to-do's source as shown: its quote when the passage still reads as it did and may be shown, else its
/// time only. Its link opens the audio at the passage's start either way.
public struct TodoSourceListing: Sendable, Equatable {
    public enum Content: Sendable, Equatable {
        /// The quote, from a passage that reads back exactly as it was and that the shared source check allows now.
        case quote(String)
        /// The passage is no longer as it was (re-transcribed, grown, or gone): "Source changed", time only.
        case sourceChanged
        /// The recording or its day is Private now, or its privacy can't be judged: time only, no quote, as a
        /// starred passage shows.
        case timeOnly
    }

    public var source: TodoSource
    public var content: Content

    public init(source: TodoSource, content: Content) {
        self.source = source
        self.content = content
    }

    /// `Destination.passage(recordingID:offset:)`: the audio opens at the passage's start.
    public var link: PassageLink { source.link }
    public var date: Date { source.date }
}

/// One list with its open and done to-dos.
public struct TodoListSection: Sendable, Equatable, Identifiable {
    public var list: TodoList
    /// Accepted (and New) to-dos, by due date, then oldest first; suggestions are not in a list yet.
    public var open: [Todo]
    /// Done, most recently done first.
    public var done: [Todo]

    public var id: String { list.id }
}

/// A day group of the Reminders tab.
public struct TodoGroup: Sendable, Equatable, Identifiable {
    public enum Kind: Sendable, Equatable, Hashable {
        /// Suggestions pulled from a day's recordings, waiting for Accept or Dismiss.
        case suggested(day: String)
        case overdue
        case today
        case tomorrow
        /// Due on a later day.
        case later(day: String)
        case noDate
        case done
    }

    public var kind: Kind
    public var todos: [Todo]
    public var id: Kind { kind }
}

/// How the Reminders tab groups to-dos. Pure.
public enum TodoBoard {
    /// Every list in order with its accepted and done to-dos. Dismissed ones and suggestions are not listed.
    public static func sections(_ todos: [Todo], lists: [TodoList]) -> [TodoListSection] {
        lists.sorted { ($0.position, $0.created, $0.id) < ($1.position, $1.created, $1.id) }.map { list in
            let mine = todos.filter { $0.listID == list.id }
            return TodoListSection(list: list, open: open(mine.filter { $0.state == .accepted }),
                                   done: mine.filter { $0.state == .done }.sorted { ($0.updated, $0.id) > ($1.updated, $1.id) })
        }
    }

    /// Day groups, in order: suggestions by the day they were said (newest first), then accepted to-dos by when
    /// they are due (overdue, today, tomorrow, each later day, no date), then done. `today` is `yyyy-MM-dd` in the
    /// transcript store's zone. With `listID`, only that list's to-dos.
    public static func groups(_ todos: [Todo], today: String, listID: String? = nil) -> [TodoGroup] {
        let shown = todos.filter { listID == nil || $0.listID == listID }
        var groups: [TodoGroup] = []
        let suggested = Dictionary(grouping: shown.filter { $0.state == .suggested }, by: \.day)
        for day in suggested.keys.sorted(by: >) {
            groups.append(TodoGroup(kind: .suggested(day: day), todos: suggested[day]!.sorted { ($0.created, $0.id) < ($1.created, $1.id) }))
        }
        let tomorrow = nextDay(after: today)
        var overdue: [Todo] = [], dueToday: [Todo] = [], dueTomorrow: [Todo] = [], undated: [Todo] = []
        var later: [String: [Todo]] = [:]
        for todo in shown where todo.state == .accepted {
            guard let due = todo.due else { undated.append(todo); continue }
            if due.day < today { overdue.append(todo) }
            else if due.day == today { dueToday.append(todo) }
            else if due.day == tomorrow { dueTomorrow.append(todo) }
            else { later[due.day, default: []].append(todo) }
        }
        func add(_ kind: TodoGroup.Kind, _ items: [Todo]) {
            if !items.isEmpty { groups.append(TodoGroup(kind: kind, todos: open(items))) }
        }
        add(.overdue, overdue)
        add(.today, dueToday)
        add(.tomorrow, dueTomorrow)
        for day in later.keys.sorted() { add(.later(day: day), later[day]!) }
        add(.noDate, undated)
        let done = shown.filter { $0.state == .done }.sorted { ($0.updated, $0.id) > ($1.updated, $1.id) }
        if !done.isEmpty { groups.append(TodoGroup(kind: .done, todos: done)) }
        return groups
    }

    static func open(_ todos: [Todo]) -> [Todo] {
        todos.sorted { ($0.due ?? TodoDue(day: "9999-12-31"), $0.created, $0.id) < ($1.due ?? TodoDue(day: "9999-12-31"), $1.created, $1.id) }
    }

    /// The `yyyy-MM-dd` day after `day`.
    public static func nextDay(after day: String) -> String {
        guard let date = TodoDue.dayFormatter.date(from: day),
              let next = Calendar.utc.date(byAdding: .day, value: 1, to: date) else { return day }
        return TodoDue.dayFormatter.string(from: next)
    }
}

extension Calendar {
    static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }
}

/// A to-do's text that can't be kept: empty, or longer than `TodoExtraction.maximumText`.
public struct TodoTextInvalid: Error, Sendable, Equatable {
    public init() {}
}

/// A due date that is not a real day and time.
public struct TodoDueInvalid: Error, Sendable, Equatable {
    public init() {}
}

/// The Reminders tab's engine (phase 4a-2 draws it): lists, day groups, the owner's actions and each
/// to-do's sources. Every action is one write to the store. Nothing here sends anything or offers copy or
/// share (#32 is off).
public struct TodoBook: Sendable {
    public var store: any TodoStore
    public var index: any PassageIndexReading
    public var marks: any PrivacyMarks
    /// The zone days are named in (the transcript store's).
    public var timeZone: TimeZone
    public var now: @Sendable () -> Date
    public var makeID: @Sendable () -> String

    public init(store: any TodoStore, index: any PassageIndexReading, marks: any PrivacyMarks, timeZone: TimeZone,
                now: @escaping @Sendable () -> Date = { Date() }, makeID: @escaping @Sendable () -> String = { UUID().uuidString }) {
        self.store = store
        self.index = index
        self.marks = marks
        self.timeZone = timeZone
        self.now = now
        self.makeID = makeID
    }

    /// Today, `yyyy-MM-dd`, in the store's zone.
    public func today() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: now())
    }

    // MARK: Reading

    public func lists() async throws -> [TodoList] { try await store.todoLists() }

    /// Every to-do but the dismissed ones.
    public func todos() async throws -> [Todo] { try await store.todos().filter { $0.state != .dismissed } }

    /// Each list with its open and done to-dos.
    public func sections() async throws -> [TodoListSection] {
        TodoBoard.sections(try await todos(), lists: try await lists())
    }

    /// The day groups, Done included, for every list or one.
    public func groups(inList listID: String? = nil) async throws -> [TodoGroup] {
        TodoBoard.groups(try await todos(), today: today(), listID: listID)
    }

    /// The to-do's sources, each with its quote, "source changed" or its time only (`AskStars.list` rules): the
    /// quote shows only when the passage reads back exactly as it was from the saved transcript's version and the
    /// shared source check allows it now, judged with the provenance the index stored with it.
    public func sources(of todo: Todo) async -> [TodoSourceListing] {
        await Self.listings(todo.sources, index: index, marks: marks)
    }

    /// `sources` judged now, by the rules `sources(of:)` describes. Recaps judge their items' and citations' sources
    /// with it too (`RecapBook`).
    public static func listings(_ sources: [TodoSource], index: any PassageIndexReading,
                                marks: any PrivacyMarks) async -> [TodoSourceListing] {
        guard !sources.isEmpty else { return [] }
        let saved = await index.versions(of: Set(sources.map(\.recordingID)))
        var read: [Int: IndexedPassage] = [:]
        for (position, source) in sources.enumerated() {
            guard let found = try? await index.passages(ofRecording: source.recordingID, ordinals: source.ordinal...source.ordinal),
                  let passage = found.passages.first(where: { $0.ordinal == source.ordinal }),
                  passage.hash == source.passageHash, saved[source.recordingID] == passage.version else { continue }
            read[position] = passage
        }
        var snapshots: [String: TranscriptSource] = [:]
        for (id, group) in Dictionary(grouping: read.values, by: \.recordingID) {
            let first = group[0]
            let agrees = group.allSatisfy {
                $0.version == first.version && $0.sourceRevision == first.sourceRevision && $0.span == first.span
            }
            if let source = TranscriptSource.checked(recordingID: id, audio: nil, revision: first.sourceRevision,
                                                     span: first.span, version: first.version, untrusted: !agrees) {
                snapshots[id] = source
            }
        }
        let withQuote = await SourceCheck.filter(read.keys.sorted().map { SourcedItem(sources: [sources[$0].recordingID], value: $0) },
                                                 marks: marks, snapshots: snapshots)
        let shown = Set(withQuote.allowed.map(\.value))
        let unread = sources.indices.filter { read[$0] == nil }
        let checkedUnread = await SourceCheck.filter(unread.map { SourcedItem(sources: [sources[$0].recordingID], value: $0) },
                                                     marks: marks)
        let changed = Set(checkedUnread.allowed.map(\.value))
        return sources.enumerated().map { position, source in
            if shown.contains(position) { return TodoSourceListing(source: source, content: .quote(source.quote)) }
            if changed.contains(position) { return TodoSourceListing(source: source, content: .sourceChanged) }
            return TodoSourceListing(source: source, content: .timeOnly)
        }
    }

    // MARK: The owner's actions

    public func accept(_ id: String) async throws { try await store.setTodoState(id, to: .accepted, at: now()) }
    public func dismiss(_ id: String) async throws { try await store.setTodoState(id, to: .dismissed, at: now()) }
    /// Done, or back to open (accepted).
    public func markDone(_ id: String, _ done: Bool = true) async throws {
        try await store.setTodoState(id, to: done ? .done : .accepted, at: now())
    }

    public func editText(_ id: String, to text: String) async throws {
        try await store.editTodoText(id, to: try Self.checked(text), at: now())
    }

    /// Sets or clears the due date.
    public func setDue(_ id: String, to due: TodoDue?) async throws {
        if let due, !due.isValid { throw TodoDueInvalid() }
        try await store.setTodoDue(id, to: due, at: now())
    }

    public func move(_ id: String, toList listID: String) async throws {
        try await store.moveTodo(id, toList: listID, at: now())
    }

    /// New: an accepted to-do of the owner's, with no sources, on today's date.
    @discardableResult
    public func add(_ text: String, listID: String = TodoList.defaultID, due: TodoDue? = nil) async throws -> Todo {
        if let due, !due.isValid { throw TodoDueInvalid() }
        let line = try Self.checked(text)
        let date = now()
        let todo = Todo(id: makeID(), listID: listID, text: line, state: .accepted, due: due, origin: .manual,
                        day: today(), created: date, updated: date)
        try await store.addTodo(todo)
        return todo
    }

    /// A New to-do is removed; a pulled one leaves a dismissed marker without text, so it never comes back.
    public func delete(_ id: String) async throws { try await store.deleteTodo(id, at: now()) }

    @discardableResult
    public func createList(named name: String) async throws -> TodoList {
        let checked = try Self.checkedName(name)
        let existing = try await store.todoLists()
        let list = TodoList(id: makeID(), name: checked, position: (existing.map(\.position).max() ?? 0) + 1, created: now())
        try await store.createTodoList(list)
        return list
    }

    public func renameList(_ id: String, to name: String) async throws {
        try await store.renameTodoList(id, to: try Self.checkedName(name))
    }

    /// Its to-dos move to Keeper's own list, which can't be deleted.
    public func deleteList(_ id: String) async throws { try await store.deleteTodoList(id) }

    static func checked(_ text: String) throws -> String {
        let line = TodoExtraction.tidy(text)
        guard !line.isEmpty, line.count <= TodoExtraction.maximumText else { throw TodoTextInvalid() }
        return line
    }

    static func checkedName(_ name: String) throws -> String {
        let line = TodoExtraction.tidy(name)
        guard !line.isEmpty, line.count <= TodoList.maximumName else { throw TodoTextInvalid() }
        return line
    }
}
