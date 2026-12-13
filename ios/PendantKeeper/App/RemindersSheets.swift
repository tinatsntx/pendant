import Foundation
import PendantAssistant
import PendantModels
import SwiftUI
import UIKit

// Phase 4a-2 (docs/keeper-ai-design.md §17): the Reminders tab's sheets. A to-do's details and editor (text,
// list, due date and time; Accept, Dismiss, Done and its undo; Delete after a confirmation; its sources, each
// with a play button), New, and the lists (create, rename, delete). Every write goes through `TodoBook`. To-do
// text and excerpts are drawn verbatim and never selectable; the editor's text view has no edit menu, copy, cut,
// drag or Writing Tools (#32 is off).

/// A to-do's details: edit its text, list and due date, act on it, delete it, and play its sources.
struct RemindersDetailSheet: View {
    /// The to-do as last read: it follows the tab's reads while the sheet is open.
    let todo: Todo
    /// A suggestion whose words wait for a read under the current Private marks (`RemindersSheetContent`).
    let hidden: Bool
    let lists: [TodoList]
    let privacyRevision: Int
    /// Opens a source's recording once the sheet has closed.
    let play: (RemindersRoute) -> Void
    let changed: () -> Void
    @Environment(KeeperRemindersService.self) private var service
    @Environment(KeeperAutomation.self) private var automation
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    /// The owner's edits: a field left alone follows the to-do as it is read again and is never written back over
    /// it; the due date is saved back as stored unless its pickers are changed.
    @State private var draft: RemindersDraft
    @State private var sources = RemindersRead<[RemindersSourceRow]>()
    @State private var sourcesProblem: String?
    @State private var problem: String?
    @State private var confirmingDelete = false
    @State private var working = false

    init(todo: Todo, hidden: Bool, lists: [TodoList], privacyRevision: Int, play: @escaping (RemindersRoute) -> Void,
         changed: @escaping () -> Void) {
        self.todo = todo
        self.hidden = hidden
        self.lists = lists
        self.privacyRevision = privacyRevision
        self.play = play
        self.changed = changed
        _draft = State(initialValue: RemindersDraft(todo, in: .current))
    }

    /// What the sources are read under: the Private marks, the to-dos (a charging run may have re-transcribed a
    /// source), the to-do's own sources, whether Keeper is in the foreground, whether the to-do's words are hidden
    /// (read again as they show again), and, while the last read's marks couldn't judge, the archive, so they are
    /// read again when it opens or changes, as the tab is (review round 2 of PR #63, S1).
    private struct SourceReload: Hashable {
        let privacy: Int
        let revision: Int
        let sources: [TodoSource]
        let active: Bool
        let hidden: Bool
        let archive: Int?
    }

    private var canSave: Bool { !hidden && !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !working }

    var body: some View {
        NavigationStack {
            Form {
                if let problem {
                    Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                }
                Section {
                    if hidden {
                        Text(RemindersWording.checkingSuggestion).foregroundStyle(.secondary)
                    } else {
                        RemindersTextEditor(text: $draft.text)
                    }
                } header: {
                    Text("To-do")
                } footer: {
                    Text(stateNote)
                }
                Section("Details") {
                    Picker("List", selection: $draft.listID) {
                        ForEach(lists) { list in
                            Text(verbatim: list.name).tag(list.id)
                        }
                    }
                    Toggle("Due date", isOn: $draft.due.hasDue.animation())
                    if draft.due.hasDue {
                        DatePicker("Day", selection: $draft.due.date, displayedComponents: .date)
                        Toggle("Time", isOn: $draft.due.hasTime.animation())
                        if draft.due.hasTime {
                            DatePicker("Time", selection: $draft.due.date, displayedComponents: .hourAndMinute)
                        }
                    }
                }
                Section {
                    // Dismiss turns the suggestion down as it is: it saves nothing first, so text that can't be saved
                    // never blocks it.
                    ForEach(RemindersAction.available(for: todo).filter { $0 != .delete }, id: \.self) { action in
                        Button { Task { await run(action) } } label: {
                            Label(RemindersWording.action(action), systemImage: Self.symbol(action))
                        }
                        .disabled(action.savesEditsFirst ? !canSave : working)
                    }
                    Button(role: .destructive) { confirmingDelete = true } label: {
                        Label(RemindersWording.action(.delete), systemImage: "trash")
                    }
                    .disabled(working)
                }
                sourceSection
            }
            .navigationTitle(todo.state == .suggested ? "Suggestion" : "To-Do")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { Task { await saveThen(nil) } }.disabled(!canSave)
                }
            }
            .confirmationDialog("Delete this to-do?", isPresented: $confirmingDelete, titleVisibility: .visible) {
                Button("Delete To-Do", role: .destructive) { Task { await delete() } }
            } message: {
                Text(RemindersWording.deleteMessage(todo))
            }
            // The sources are read when the sheet opens, and again as soon as a Private mark is asked for, the
            // to-dos change (a charging run may have re-transcribed a source) or Keeper comes back to the
            // foreground. Until that read lands they show their time only, so the sheet never shows a quote
            // TodoBook would now withhold.
            .task(id: SourceReload(privacy: privacyRevision, revision: service.revision, sources: todo.sources, active: scenePhase == .active,
                                   hidden: hidden, archive: sources.waitsForMarks ? automation.media?.refreshID ?? -1 : nil)) {
                guard scenePhase == .active else { return }
                await loadSources()
            }
            .onChange(of: service.revision) { sources.invalidate() }
            .onChange(of: todo.sources) { sources.invalidate() }
            // A field the owner left alone follows the to-do as a charging run updates it.
            .onChange(of: todo) { _, latest in draft.follow(latest, in: .current) }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { sources.invalidate() }
            }
        }
    }

    @ViewBuilder private var sourceSection: some View {
        Section {
            if todo.origin == .manual {
                Text(RemindersWording.noSource).foregroundStyle(.secondary)
            } else if let rows = sources.shown(revision: privacyRevision, hidden: hidden) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    Button {
                        play(row.route)
                        dismiss()
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.date, format: .dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute())
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                if let quote = row.quote {
                                    Text(verbatim: "\u{201C}\(quote)\u{201D}")
                                        .multilineTextAlignment(.leading)
                                }
                                // Why only its time shows, saying Private only as far as the marks could tell.
                                if let note = row.note {
                                    Text(note).font(.footnote).foregroundStyle(.secondary)
                                }
                            }
                        } icon: {
                            Image(systemName: "play.circle.fill")
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Plays the recording from where this was heard")
                }
            } else if let sourcesProblem {
                Text(sourcesProblem).font(.footnote).foregroundStyle(.secondary)
            } else {
                ProgressView()
            }
        } header: {
            Text("Heard in")
        }
    }

    private var stateNote: String {
        switch todo.state {
        case .suggested: "Suggested from your recordings. Accept keeps it; Dismiss turns it down for good."
        case .accepted: todo.origin == .manual ? "Added by you." : "Accepted from your recordings."
        case .done: "Done."
        case .dismissed: "Dismissed."
        }
    }

    private static func symbol(_ action: RemindersAction) -> String {
        switch action {
        case .accept: "checkmark"
        case .dismiss: "xmark"
        case .done: "checkmark.circle"
        case .undo: "arrow.uturn.backward.circle"
        case .delete: "trash"
        }
    }

    private func loadSources() async {
        guard todo.origin != .manual else { return }
        let token = sources.beginRead()
        let revision = privacyRevision
        guard let todos = await service.open() else {
            if !Task.isCancelled, sources.isCurrent(token) { sourcesProblem = service.problem ?? RemindersWording.couldNotRead }
            return
        }
        let rows = await todos.book.remindersSources(of: todo, refreshingIndex: KeeperTodos.refreshPrivacyIndex)
        guard !Task.isCancelled else { return }
        if sources.loaded(rows, token: token, revision: revision) { sourcesProblem = nil }
    }

    /// Saves what changed, then applies `action` (if any), then closes.
    private func saveThen(_ action: RemindersAction?) async {
        guard canSave, let todos = await service.open() else { return }
        working = true
        defer { working = false }
        do {
            try await todos.book.save(draft, onto: todo, in: .current)
            if let action { try await todos.book.apply(action, to: todo.id) }
            changed()
            dismiss()
        } catch is TodoTextInvalid {
            problem = "A to-do needs some words, at most \(TodoExtraction.maximumText) characters."
            changed()
        } catch {
            problem = RemindersWording.couldNotSave
            changed()
        }
    }

    private func run(_ action: RemindersAction) async {
        if action.savesEditsFirst {
            await saveThen(action)
        } else {
            await applyOnly(action)
        }
    }

    /// Applies `action` as it is, saving no edit first (Dismiss), then closes.
    private func applyOnly(_ action: RemindersAction) async {
        guard !working else { return }
        working = true
        defer { working = false }
        guard let todos = await service.open() else {
            problem = service.problem ?? RemindersWording.couldNotSave
            return
        }
        do {
            try await todos.book.apply(action, to: todo.id)
            changed()
            dismiss()
        } catch {
            problem = RemindersWording.couldNotSave
            changed()
        }
    }

    private func delete() async {
        guard !working else { return }
        working = true
        defer { working = false }
        guard let todos = await service.open() else { return }
        do {
            try await todos.book.apply(.delete, to: todo.id)
            changed()
            dismiss()
        } catch {
            problem = RemindersWording.couldNotSave
        }
    }
}

/// New: the owner's own to-do, with its list and an optional due date and time. It has no source.
struct RemindersNewSheet: View {
    let lists: [TodoList]
    let changed: () -> Void
    @Environment(KeeperRemindersService.self) private var service
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var listID: String
    @State private var hasDue = false
    @State private var hasTime = false
    @State private var dueDate = Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: Date()) ?? Date()
    @State private var problem: String?
    @State private var working = false

    init(lists: [TodoList], list: String, initialText: String = "", changed: @escaping () -> Void) {
        _text = State(initialValue: initialText)
        self.lists = lists
        self.changed = changed
        _listID = State(initialValue: lists.contains { $0.id == list } ? list : TodoList.defaultID)
    }

    private var canAdd: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !working }

    var body: some View {
        NavigationStack {
            Form {
                if let problem {
                    Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                }
                Section {
                    TextField("What needs doing?", text: $text, axis: .vertical)
                        .lineLimit(1...4)
                }
                Section("Details") {
                    Picker("List", selection: $listID) {
                        ForEach(lists) { list in
                            Text(verbatim: list.name).tag(list.id)
                        }
                    }
                    Toggle("Due date", isOn: $hasDue.animation())
                    if hasDue {
                        DatePicker("Day", selection: $dueDate, displayedComponents: .date)
                        Toggle("Time", isOn: $hasTime.animation())
                        if hasTime {
                            DatePicker("Time", selection: $dueDate, displayedComponents: .hourAndMinute)
                        }
                    }
                }
            }
            .navigationTitle("New To-Do")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") { Task { await add() } }.disabled(!canAdd)
                }
            }
        }
    }

    private func add() async {
        guard canAdd, let todos = await service.open() else { return }
        working = true
        defer { working = false }
        let due = hasDue ? RemindersCalendar.due(from: dueDate, withTime: hasTime, in: .current) : nil
        do {
            try await todos.book.add(text, listID: listID, due: due)
            changed()
            dismiss()
        } catch is TodoTextInvalid {
            problem = "A to-do needs some words, at most \(TodoExtraction.maximumText) characters."
        } catch {
            problem = RemindersWording.couldNotSave
        }
    }
}

/// The lists: create, rename and delete. Keeper's own list can be renamed but not deleted; deleting another moves
/// its to-dos to Keeper's own list, as the confirmation says.
struct RemindersListsSheet: View {
    let lists: [TodoList]
    let defaultList: TodoList
    let changed: () -> Void
    @Environment(KeeperRemindersService.self) private var service
    @Environment(\.dismiss) private var dismiss
    @State private var shown: [TodoList]
    @State private var naming: Naming?
    @State private var name = ""
    @State private var deleting: TodoList?
    @State private var problem: String?

    private enum Naming: Equatable {
        case new
        case rename(TodoList)
    }

    init(lists: [TodoList], defaultList: TodoList, changed: @escaping () -> Void) {
        self.lists = lists
        self.defaultList = defaultList
        self.changed = changed
        _shown = State(initialValue: lists)
    }

    var body: some View {
        NavigationStack {
            List {
                if let problem {
                    Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                }
                Section {
                    ForEach(shown) { list in
                        Button {
                            name = list.name
                            naming = .rename(list)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: list.name)
                                if list.isDefault {
                                    Text(RemindersWording.defaultListNote).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Renames this list")
                        .swipeActions {
                            if !list.isDefault {
                                Button("Delete", systemImage: "trash", role: .destructive) { deleting = list }
                            }
                        }
                    }
                } footer: {
                    Text("Tap a list to rename it. Swipe to delete one.")
                }
                Section {
                    Button {
                        name = ""
                        naming = .new
                    } label: {
                        Label("New List", systemImage: "plus")
                    }
                }
            }
            .navigationTitle("Lists")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            // The request and the name are taken when the button is tapped: the alert clears `naming` as it
            // closes, before the save runs.
            .alert(alertTitle, isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } }),
                   presenting: naming) { request in
                TextField("Name", text: $name)
                Button(alertButton) {
                    let typed = name
                    Task { await saveName(request, name: typed) }
                }
                Button("Cancel", role: .cancel) { naming = nil }
            }
            .confirmationDialog("Delete this list?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                                titleVisibility: .visible, presenting: deleting) { list in
                Button("Delete List", role: .destructive) { Task { await delete(list) } }
            } message: { list in
                Text(RemindersWording.deleteListMessage(list, defaultList: currentDefault))
            }
        }
    }

    /// Keeper's own list as last read here, so a rename made in this sheet shows in the delete confirmation.
    private var currentDefault: TodoList { shown.first(where: \.isDefault) ?? defaultList }

    private var alertTitle: String { naming == .new ? "New List" : "Rename List" }
    private var alertButton: String { naming == .new ? "Create" : "Rename" }

    private func saveName(_ request: Naming, name: String) async {
        guard let todos = await service.open() else { return }
        do {
            switch request {
            case .new: try await todos.book.createList(named: name)
            case .rename(let list): try await todos.book.renameList(list.id, to: name)
            }
            shown = try await todos.book.lists()
            problem = nil
        } catch is TodoTextInvalid {
            problem = "A list needs a name, at most \(TodoList.maximumName) characters."
        } catch {
            problem = RemindersWording.couldNotSave
        }
        changed()
    }

    private func delete(_ list: TodoList) async {
        deleting = nil
        guard !list.isDefault, let todos = await service.open() else { return }
        do {
            try await todos.book.deleteList(list.id)
            shown = try await todos.book.lists()
            problem = nil
        } catch {
            problem = RemindersWording.couldNotSave
        }
        changed()
    }
}

/// The detail sheet's to-do text: editable, and never a way out. It has no edit menu (so no copy, cut, share,
/// look-up or translate), refuses copy and cut from a hardware keyboard, can't be dragged, and has Writing Tools
/// off (#32 is off). Recaps' schedule editor uses it for a scheduled prompt's name and question (phase 4b-2), with
/// its own VoiceOver label.
struct RemindersTextEditor: UIViewRepresentable {
    @Binding var text: String
    /// What VoiceOver calls the field.
    var label = "To-do text"

    func makeUIView(context: Context) -> KeptTextView {
        let view = KeptTextView()
        view.delegate = context.coordinator
        view.font = UIFont.preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.backgroundColor = .clear
        view.isScrollEnabled = false
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.dataDetectorTypes = []
        view.textDragInteraction?.isEnabled = false
        if #available(iOS 18.2, *) { view.writingToolsBehavior = .none }
        view.accessibilityLabel = label
        view.text = text
        return view
    }

    func updateUIView(_ view: KeptTextView, context: Context) {
        view.isEditable = context.environment.isEnabled
        if view.text != text { view.text = text }
    }

    /// As tall as its text at the width offered, so the form row grows with it rather than the view widening.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: KeptTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0 else { return nil }
        let fitted = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: max(fitted.height, 44))
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    final class Coordinator: NSObject, UITextViewDelegate {
        private let text: Binding<String>

        init(text: Binding<String>) { self.text = text }

        func textViewDidChange(_ textView: UITextView) { text.wrappedValue = textView.text }

        /// No edit menu at all.
        func textView(_ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
            UIMenu(children: [])
        }
    }

    /// A text view that only takes typing, deleting, pasting in and selecting.
    final class KeptTextView: UITextView {
        override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
            let allowed: [Selector] = [#selector(UIResponderStandardEditActions.paste(_:)),
                                       #selector(UIResponderStandardEditActions.select(_:)),
                                       #selector(UIResponderStandardEditActions.selectAll(_:)),
                                       #selector(UIResponderStandardEditActions.delete(_:))]
            return allowed.contains(action) && super.canPerformAction(action, withSender: sender)
        }
    }
}
