import Foundation
import Observation
import PendantAssistant
import PendantModels
import SwiftUI
import UIKit

// Phase 4a-2 of the parity plan (docs/keeper-ai-design.md §2.4, §17): the Reminders tab on the 4a-1 to-do engine
// (`KeeperTodos`, `TodoBook`). The views only draw `RemindersBoard` and `RemindersSourceRow` (PendantAssistant,
// tested on Linux) and hand taps to `TodoBook`.
//
// To-do text and source excerpts are never selectable and have no copy, share, drag or link path (#32 is off):
// they are drawn with `Text(verbatim:)`, and the one editable field, the detail sheet's text, is a text view with
// no edit menu, no copy or cut, no drag and no Writing Tools (`RemindersTextEditor`). A source test
// (`RemindersSourceGuardTests`) keeps it so. Nothing here reaches the network, Apple Reminders or notifications.

/// The to-dos, opened once per app run the first time a screen needs them (`KeeperTodos.open`), and the tab's badge.
@MainActor
@Observable
final class KeeperRemindersService {
    /// One per app run: the charging run's to-do step moves its revision when it has finished, as the tab is drawn.
    static let shared = KeeperRemindersService()

    private(set) var todos: KeeperTodos?
    /// Why the to-dos aren't open; nil while they are, or before anything asked for them.
    private(set) var problem: String?
    /// Moves after a to-do or list changes here or in a charging run, so the tab and its badge read again.
    private(set) var revision = 0
    /// Suggestions waiting for a decision (`RemindersBoard.badge`), tagged with the privacy revision they were read
    /// under (Gemini's review of PR #63, GM5).
    private(set) var badgeRead = RemindersRead<RemindersBadge>()
    /// Whether no on-device model can pull to-dos now, so the extractive engine does. Nil until read.
    private(set) var simplerExtraction: Bool?
    @ObservationIgnored private var opening: Task<KeeperTodos?, Never>?

    private init() {}

    /// The to-dos, opened off the main actor the first time. Nil before Keeper has a transcript library.
    func open() async -> KeeperTodos? {
        if let todos { return todos }
        if let opening { return await opening.value }
        let started = Task<KeeperTodos?, Never> {
            let result = await Task.detached(priority: .userInitiated) { () -> Result<KeeperTodos?, any Error> in
                do { return .success(try await KeeperTodos.open()) } catch { return .failure(error) }
            }.value
            opening = nil
            switch result {
            case .success(let opened?):
                todos = opened
                problem = nil
                return opened
            case .success(nil):
                problem = RemindersWording.noLibrary
                return nil
            case .failure:
                problem = RemindersWording.couldNotOpen
                return nil
            }
        }
        opening = started
        return await started.value
    }

    func changed() { revision += 1 }

    /// The tab's badge: shown only while it was read under the current Private marks, so it hides as soon as a
    /// mark is asked for, and after a read that failed, until a read under the current marks lands. Zero hides it.
    var badge: Int { badgeRead.badge(revision: KeeperAIState.shared.privacyRevision) }

    /// Whether the last badge read's marks couldn't judge: the badge reads again when the archive opens or changes.
    var badgeWaitsForMarks: Bool { badgeRead.waitsForMarks }

    /// The badge from a read the tab just made, under privacy revision `revision`.
    func showBadge(_ read: RemindersBadge, readUnder revision: Int) {
        let token = badgeRead.beginRead()
        badgeRead.loaded(read, token: token, revision: revision)
    }

    /// Reads the badge, only once the to-dos' file exists (drawing the tab bar never creates it). A read that a
    /// later one overtook, or whose task was cancelled, is dropped; one that failed hides the badge.
    func refreshBadge() async {
        let token = badgeRead.beginRead()
        let revision = KeeperAIState.shared.privacyRevision
        let exists = await Task.detached(priority: .utility) { KeeperTodos.storeExists() }.value
        guard exists, let todos = await open() else {
            if !Task.isCancelled { badgeRead.loaded(.count(0), token: token, revision: revision) }
            return
        }
        do {
            let snapshot = try await todos.book.remindersSnapshot(refreshingIndex: KeeperTodos.refreshPrivacyIndex)
            guard !Task.isCancelled else { return }
            badgeRead.loaded(RemindersBoard.badgeRead(snapshot), token: token, revision: revision)
        } catch {
            if !Task.isCancelled, badgeRead.isCurrent(token) { badgeRead.invalidate() }
        }
    }

    /// Whether Apple's on-device model can pull to-dos now (the same router the charging run uses).
    func readModel() async {
        simplerExtraction = await Task.detached(priority: .utility) { () async -> Bool in
            guard let privacy = KeeperPrivacy.shared, let model = KeeperTodos.model(library: privacy.library) else { return true }
            return await model.model() == nil
        }.value
    }
}

// MARK: Reminders tab

/// The Reminders tab: the list picker, Suggested, the day groups, Done, New, list management, a to-do's details,
/// and the recording a source opens.
struct RemindersTab: View {
    @Environment(KeeperRemindersService.self) private var service
    @Environment(KeeperAutomation.self) private var automation
    @Environment(\.scenePhase) private var scenePhase
    @State private var aiState = KeeperAIState.shared
    /// The pages shown (`RemindersRoute`; a passage's page is built only by `RemindersRoute.playing`).
    @State private var path: [RemindersRoute] = []
    /// The to-dos as last read, with the privacy revision they were read under.
    @State private var read = RemindersRead<RemindersSnapshot>()
    /// What went wrong: a read's problem, cleared by the next read that succeeds, kept apart from a row action's,
    /// cleared only by the next action that succeeds, so the reload an action triggers never hides its failure.
    @State private var problems = RemindersProblems()
    @State private var filter: RemindersFilter = .all
    /// The phone's day (`RemindersCalendar.dayName`), named again on every read and at a significant time change.
    @State private var today = RemindersCalendar.dayName(Date(), in: .current)
    @State private var selected: RemindersSelection?
    /// The to-do the open sheet last showed, so a read that can't say whether it is still there never unmounts the
    /// sheet and its draft (`RemindersSheetMemory`).
    @State private var sheetMemory = RemindersSheetMemory()
    @State private var adding = false
    @State private var managingLists = false
    @State private var showsDone = false
    /// A source's recording to open once the detail sheet has closed.
    @State private var pendingRoute: RemindersRoute?

    /// Suggestions show only from a read under the current Private marks.
    private var board: RemindersBoard? {
        read.shown(revision: aiState.privacyRevision).map { RemindersBoard.make($0, today: today, filter: filter) }
    }

    var body: some View {
        NavigationStack(path: $path) {
            content
                .navigationTitle(RemindersWording.tabTitle)
                .navigationDestination(for: RemindersRoute.self) { route in
                    switch route {
                    case let .passage(id, offset):
                        KeeperPassageDestination(recordingID: id, offset: offset)
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { managingLists = true } label: { Label("Lists", systemImage: "list.bullet.rectangle") }
                            .disabled(board == nil)
                    }
                    ToolbarItem(placement: .primaryAction) {
                        Button { adding = true } label: { Label("New", systemImage: "plus") }
                            .disabled(board == nil)
                    }
                }
        }
        // The to-do is looked up in the whole read, not the filtered board, so a list filter or a mark asked for
        // never closes its sheet or loses its edits; while a read can't say whether it is still there, the sheet
        // keeps the to-do it last showed, its words hidden.
        .sheet(item: $selected, onDismiss: openPendingRoute) { selection in
            switch sheetMemory.content(for: selection.id, in: read, revision: aiState.privacyRevision) {
            case let .todo(todo, hidden):
                RemindersDetailSheet(todo: todo, hidden: hidden, lists: read.value?.lists ?? [], privacyRevision: aiState.privacyRevision,
                                     play: { pendingRoute = $0 }, changed: changed)
            case .waiting:
                ProgressView()
            case .gone:
                ContentUnavailableView("To-Do Not Listed", systemImage: "checklist")
            }
        }
        .sheet(isPresented: $adding) {
            if let board {
                RemindersNewSheet(lists: board.lists, list: board.filter.listID ?? TodoList.defaultID, changed: changed)
            }
        }
        .sheet(isPresented: $managingLists) {
            if let board {
                RemindersListsSheet(lists: board.lists, defaultList: board.defaultList, changed: changed)
            }
        }
        // A to-do that a read under the current marks no longer lists (dismissed, deleted, replaced by a charging
        // run, or Private now) closes its sheet.
        .onChange(of: selectionGone) { _, gone in
            if gone { selected = nil }
        }
        .onChange(of: sheetNow, initial: true) { _, now in
            sheetMemory.remember(now)
        }
        // A list deleted while it was chosen: the picker follows the board back to All.
        .onChange(of: board?.filter) { _, shown in
            if let shown, shown != filter { filter = shown }
        }
        // Read again when the tab appears, when Keeper comes to the foreground, after a change here or in a
        // charging run, and as soon as a Private mark is asked for and once it is saved. While the last read's marks
        // couldn't judge, also when the archive opens or changes, so the next read brings the privacy index up to
        // date (`refreshingIndex:`). No polling.
        .task(id: Reload(revision: service.revision, privacy: aiState.privacyRevision, active: scenePhase == .active,
                         archive: read.value?.privacyKnown == false ? automation.media?.refreshID ?? -1 : nil)) {
            guard scenePhase == .active else { return }
            await load()
        }
        .task(id: scenePhase == .active) {
            guard scenePhase == .active else { return }
            await service.readModel()
        }
        // Midnight or a time zone change moves the day groups without a timer.
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
            today = RemindersCalendar.dayName(Date(), in: .current)
        }
    }

    private struct Reload: Hashable {
        let revision: Int
        let privacy: Int
        let active: Bool
        let archive: Int?
    }

    /// What a read says of the open sheet's to-do now; nil with no sheet open.
    private var sheetNow: RemindersSheetContent? {
        selected.map { read.sheet(for: $0.id, revision: aiState.privacyRevision) }
    }

    private var selectionGone: Bool {
        selected.map { read.sheet(for: $0.id, revision: aiState.privacyRevision) == .gone } ?? false
    }

    @ViewBuilder private var content: some View {
        if let board {
            RemindersBoardList(board: board, filter: Binding(get: { board.filter }, set: { filter = $0 }),
                               showsDone: $showsDone, problem: problems.shown,
                               dismissProblem: problems.action == nil ? nil : { problems.dismissAction() },
                               simplerExtraction: service.simplerExtraction == true,
                               open: { selected = RemindersSelection(id: $0.id) },
                               act: { action, todo in Task { await apply(action, to: todo) } })
                .refreshable { await load() }
        } else if let problem = problems.shown {
            ContentUnavailableView("Reminders Unavailable", systemImage: "checklist", description: Text(problem))
        } else {
            ProgressView("Opening Reminders")
        }
    }

    private func load() async {
        let token = read.beginRead()
        let revision = aiState.privacyRevision
        today = RemindersCalendar.dayName(Date(), in: .current)
        guard let todos = await service.open() else {
            guard !Task.isCancelled, read.isCurrent(token) else { return }
            problems.readFailed(service.problem ?? RemindersWording.couldNotRead)
            return
        }
        do {
            let snapshot = try await todos.book.remindersSnapshot(refreshingIndex: KeeperTodos.refreshPrivacyIndex)
            // A read the privacy revision moved past is dropped: a later one follows (`task(id:)`).
            guard !Task.isCancelled else { return }
            if read.loaded(snapshot, token: token, revision: revision) {
                problems.readSucceeded()
                service.showBadge(RemindersBoard.badgeRead(snapshot), readUnder: revision)
            }
        } catch {
            guard !Task.isCancelled, read.isCurrent(token) else { return }
            problems.readFailed(RemindersWording.couldNotRead)
        }
    }

    private func apply(_ action: RemindersAction, to todo: Todo) async {
        guard let todos = await service.open() else {
            problems.actionFailed(RemindersWording.couldNotSave)
            return
        }
        do {
            try await todos.book.apply(action, to: todo.id)
            problems.actionSucceeded()
        } catch {
            problems.actionFailed(RemindersWording.couldNotSave)
        }
        changed()
    }

    private func changed() { service.changed() }

    private func openPendingRoute() {
        guard let route = pendingRoute else { return }
        pendingRoute = nil
        path.append(route)
    }
}

/// The to-do whose detail sheet is open.
struct RemindersSelection: Identifiable, Hashable {
    let id: String
}

/// The board as a list: the list picker, Suggested, each day group, Done (collapsed), and why it is empty.
private struct RemindersBoardList: View {
    let board: RemindersBoard
    @Binding var filter: RemindersFilter
    @Binding var showsDone: Bool
    let problem: String?
    /// Closes an action's failure line, which otherwise stays until the next row action succeeds (S8).
    let dismissProblem: (() -> Void)?
    let simplerExtraction: Bool
    let open: (Todo) -> Void
    let act: (RemindersAction, Todo) -> Void

    var body: some View {
        List {
            Section {
                Picker("List", selection: $filter) {
                    Text("All").tag(RemindersFilter.all)
                    ForEach(board.lists) { list in
                        Text(verbatim: list.name).tag(RemindersFilter.list(list.id))
                    }
                }
                .pickerStyle(.menu)
            }
            if let problem {
                HStack {
                    Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                    if let dismissProblem {
                        Spacer()
                        Button("Dismiss", systemImage: "xmark.circle.fill", action: dismissProblem)
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if simplerExtraction {
                Label(RemindersWording.simplerExtraction, systemImage: "info.circle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if !board.suggested.isEmpty {
                Section {
                    ForEach(board.suggested) { todo in
                        RemindersSuggestionRow(todo: todo, open: { open(todo) }, act: { act($0, todo) })
                    }
                } header: {
                    Text("\(RemindersWording.suggestedHeader) (\(board.suggested.count))")
                } footer: {
                    Text(board.heldBackNote.map { RemindersWording.suggestedFooter + " " + $0 } ?? RemindersWording.suggestedFooter)
                }
            } else if let note = board.heldBackNote {
                Text(note).font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(board.groups) { group in
                Section {
                    ForEach(group.todos) { todo in
                        RemindersTodoRow(todo: todo, listName: board.filter == .all ? board.listName(todo.listID) : nil,
                                         showsDay: group.kind != .today && group.kind != .tomorrow,
                                         open: { open(todo) }, act: { act($0, todo) })
                    }
                } header: {
                    Text(RemindersGroupTitle.title(group.kind))
                }
            }
            if !board.done.isEmpty {
                Section {
                    DisclosureGroup(isExpanded: $showsDone) {
                        ForEach(board.done) { todo in
                            RemindersTodoRow(todo: todo, listName: board.filter == .all ? board.listName(todo.listID) : nil,
                                             showsDay: true, open: { open(todo) }, act: { act($0, todo) })
                        }
                    } label: {
                        Text("\(RemindersWording.doneHeader) (\(board.done.count))")
                    }
                }
            }
            if let empty = board.empty {
                RemindersEmptyView(empty: empty)
                    .listRowBackground(Color.clear)
            }
        }
    }
}

/// A day group's header: Overdue, Today, Tomorrow, a later day's date, or No date.
enum RemindersGroupTitle {
    static func title(_ kind: TodoGroup.Kind) -> String {
        if let fixed = RemindersWording.groupTitle(kind) { return fixed }
        if case .later(let day) = kind, let date = RemindersCalendar.date(ofDay: day, in: .current) {
            return date.formatted(.dateTime.weekday(.wide).month(.wide).day())
        }
        return ""
    }
}

/// Why the tab lists nothing, in Keeper's words.
private struct RemindersEmptyView: View {
    let empty: RemindersBoard.Empty

    var body: some View {
        switch empty {
        case .waitingForCharge:
            // The title wraps rather than truncating at larger text sizes.
            ContentUnavailableView {
                Label(RemindersWording.waitingTitle, systemImage: "battery.100.bolt").lineLimit(nil)
            } description: {
                Text(RemindersWording.waitingMessage)
            }
        case .nothingYet:
            ContentUnavailableView(RemindersWording.nothingTitle, systemImage: "checklist",
                                   description: Text(RemindersWording.nothingMessage))
        case .emptyList:
            ContentUnavailableView(RemindersWording.emptyListTitle, systemImage: "tray",
                                   description: Text(RemindersWording.emptyListMessage))
        }
    }
}

/// A suggestion: its text, when it was heard, any due date, and Accept and Dismiss. A tap opens its details.
private struct RemindersSuggestionRow: View {
    let todo: Todo
    let open: () -> Void
    let act: (RemindersAction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(action: open) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: todo.text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    RemindersRowCaption(todo: todo, listName: nil, showsDay: true)
                }
            }
            .buttonStyle(.plain)
            .accessibilityHint("Shows this suggestion's details and where it was heard")
            // Both with their symbol, as a pair (the prominent style otherwise drops Accept's on some layouts).
            HStack(spacing: 8) {
                Button { act(.accept) } label: { Label(RemindersWording.action(.accept), systemImage: "checkmark") }
                    .buttonStyle(.borderedProminent)
                Button { act(.dismiss) } label: { Label(RemindersWording.action(.dismiss), systemImage: "xmark") }
                    .buttonStyle(.bordered)
            }
            .labelStyle(.titleAndIcon)
            .controlSize(.small)
        }
        .padding(.vertical, 2)
    }
}

/// An accepted or done to-do: its done checkbox, text, due date and list. A tap opens its details.
private struct RemindersTodoRow: View {
    let todo: Todo
    let listName: String?
    let showsDay: Bool
    let open: () -> Void
    let act: (RemindersAction) -> Void

    private var isDone: Bool { todo.state == .done }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Button { act(isDone ? .undo : .done) } label: {
                Image(systemName: isDone ? "checkmark.circle.fill" : "circle")
                    .imageScale(.large)
                    .foregroundStyle(isDone ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(isDone ? "Mark not done" : "Mark done")
            Button(action: open) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: todo.text)
                        .strikethrough(isDone)
                        .foregroundStyle(isDone ? .secondary : .primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    RemindersRowCaption(todo: todo, listName: listName, showsDay: showsDay)
                }
            }
            .buttonStyle(.plain)
            .accessibilityHint("Shows this to-do's details")
        }
    }
}

/// A row's second line: the due date (its day only where the group doesn't already say it), the list under All,
/// and for a pulled to-do when it was heard. Times only: never any recording text.
private struct RemindersRowCaption: View {
    let todo: Todo
    let listName: String?
    let showsDay: Bool

    var body: some View {
        let parts = [dueText, listName, heardText].compactMap { $0 }
        if !parts.isEmpty {
            Text(verbatim: parts.joined(separator: " · "))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var dueText: String? {
        guard let due = todo.due, let date = RemindersCalendar.date(of: due, in: .current) else { return nil }
        switch (showsDay, due.time != nil) {
        case (true, true): return "Due " + date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute())
        case (true, false): return "Due " + date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
        case (false, true): return "At " + date.formatted(.dateTime.hour().minute())
        case (false, false): return nil
        }
    }

    private var heardText: String? {
        guard todo.origin == .extracted, let first = todo.sources.first else { return nil }
        return "Heard " + first.date.formatted(.dateTime.weekday(.abbreviated).hour().minute())
    }
}
