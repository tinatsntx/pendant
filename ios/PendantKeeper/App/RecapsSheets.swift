import Foundation
import Observation
import PendantAssistant
import PendantModels
import SwiftUI
import UIKit

// Phase 4b-2 (docs/keeper-ai-design.md §19): Recaps › Schedules. The one morning recap and the scheduled prompts: add,
// edit, turn on or off and delete, each through `KeeperRecapsService` (which queues the next run's charging request),
// and the owner's opt-in recap alerts (`KeeperRecapAlerts`). A schedule's title and prompt are the owner's own words,
// drawn with `Text(verbatim:)` and edited in the protected text view Reminders uses (`RemindersTextEditor`: no edit
// menu, copy, cut, drag or Writing Tools; #32 is off). The editor keeps the owner's edits apart from the schedule
// (`RecapScheduleDraft`), so a read that lands while it is open never loses them.

/// The schedules and the alert switch.
struct RecapSchedulesView: View {
    @Environment(KeeperRecapsService.self) private var service
    @Environment(KeeperRecapAlerts.self) private var alerts
    @Environment(\.scenePhase) private var scenePhase
    /// The schedules as last read: the owner's own words and times, no recording text.
    @State private var schedules: [RecapSchedule]?
    @State private var loadToken = 0
    @State private var problems = RemindersProblems()
    @State private var editing: RecapScheduleEditing?
    @State private var deleting: RecapSchedule?
    @State private var working = false

    private var board: RecapScheduleBoard? { schedules.map(RecapScheduleBoard.init) }

    var body: some View {
        content
            .navigationTitle(RecapScreenWording.schedulesTitle)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button { editing = .new(.recap) } label: { Label("Morning Recap", systemImage: "sun.horizon") }
                            .disabled(board?.canAddRecap != true)
                        Button { editing = .new(.prompt) } label: { Label("Scheduled Prompt", systemImage: "text.bubble") }
                            .disabled(board?.canAddPrompt != true)
                    } label: {
                        Label("Add", systemImage: "plus")
                    }
                    .disabled(board == nil || working)
                }
            }
            // The editor follows the schedule as read again (`latest`), keeping the owner's edits.
            .sheet(item: $editing) { editing in
                RecapScheduleEditor(editing: editing, latest: editing.scheduleID.flatMap { board?.schedule($0) },
                                    others: schedules ?? [])
            }
            .confirmationDialog(RecapScreenWording.deleteScheduleTitle,
                                isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                                titleVisibility: .visible, presenting: deleting) { schedule in
                Button("Delete Schedule", role: .destructive) { Task { await delete(schedule.id) } }
            } message: { _ in
                Text(verbatim: RecapScreenWording.deleteScheduleMessage)
            }
            // Read when the page appears, when Keeper comes to the foreground and after any change to recaps; the
            // alert permission is read again with it (it may have been changed in Settings). No polling.
            .task(id: Reload(revision: service.revision, active: scenePhase == .active)) {
                guard scenePhase == .active else { return }
                await load()
                await alerts.refreshPermission()
            }
    }

    private struct Reload: Hashable {
        let revision: Int
        let active: Bool
    }

    @ViewBuilder private var content: some View {
        if let board {
            List {
                if let problem = problems.shown {
                    RecapProblemLine(problem: problem, dismiss: problems.action == nil ? nil : { problems.dismissAction() })
                }
                if board.isEmpty {
                    Section {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(verbatim: RecapScreenWording.noSchedulesTitle)
                                .font(.headline)
                            Text(verbatim: RecapScreenWording.noSchedulesMessage)
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                Section {
                    if let recap = board.recap {
                        RecapScheduleRow(schedule: recap, disabled: working, edit: { editing = .edit(recap) },
                                         setEnabled: { on in Task { await setEnabled(recap.id, on) } })
                            .swipeActions {
                                Button("Delete", systemImage: "trash", role: .destructive) { deleting = recap }
                                    .disabled(working)
                            }
                    } else {
                        Button { editing = .new(.recap) } label: {
                            Label("Turn On Morning Recap", systemImage: "sun.horizon")
                        }
                        .disabled(!board.canAddRecap || working)
                    }
                } header: {
                    Text("Morning recap")
                } footer: {
                    Text(verbatim: RecapScreenWording.recapNote)
                }
                Section {
                    ForEach(board.prompts) { prompt in
                        RecapScheduleRow(schedule: prompt, disabled: working, edit: { editing = .edit(prompt) },
                                         setEnabled: { on in Task { await setEnabled(prompt.id, on) } })
                            .swipeActions {
                                Button("Delete", systemImage: "trash", role: .destructive) { deleting = prompt }
                                    .disabled(working)
                            }
                    }
                    Button { editing = .new(.prompt) } label: {
                        Label("New Scheduled Prompt", systemImage: "plus")
                    }
                    .disabled(!board.canAddPrompt || working)
                } header: {
                    Text("Scheduled prompts")
                } footer: {
                    Text(verbatim: board.canAddPrompt ? RecapScreenWording.promptNote : RecapScreenWording.problem(.tooMany))
                }
                Section {
                    Toggle(RecapScreenWording.alertsTitle, isOn: Binding(get: { alerts.isOn },
                                                                         set: { on in Task { await alerts.setEnabled(on) } }))
                        .disabled(alerts.working)
                } header: {
                    Text("Alerts")
                } footer: {
                    Text(verbatim: alertsFooter)
                }
                Section {
                    Text(verbatim: RecapScreenWording.timingNote)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .refreshable { await load() }
        } else if let problem = problems.shown {
            ContentUnavailableView {
                Label("Schedules Unavailable", systemImage: "calendar.badge.clock")
            } description: {
                Text(verbatim: problem)
            } actions: {
                Button("Try Again") { Task { await load() } }
                    .buttonStyle(.bordered)
            }
        } else {
            ProgressView(RecapScreenWording.loading)
        }
    }

    /// Why the switch is off or what it does, in Keeper's words.
    private var alertsFooter: String {
        if let note = alerts.note { return note }
        if alerts.revoked { return RecapScreenWording.alertsDenied }
        if alerts.permission == .notAsked { return RecapScreenWording.alertsFooter + " " + RecapScreenWording.alertsAsk }
        return RecapScreenWording.alertsFooter
    }

    private func load() async {
        guard !Task.isCancelled, scenePhase == .active else { return }
        loadToken += 1
        let token = loadToken
        let generation = service.revision
        var current: Bool { !Task.isCancelled && token == loadToken && generation == service.revision }
        guard let recaps = await service.open() else {
            guard current else { return }
            problems.readFailed(service.problem ?? RecapScreenWording.couldNotRead)
            return
        }
        do {
            let read = try await RecapReads.schedules(recaps.book)
            guard current else { return }
            schedules = read
            problems.readSucceeded()
        } catch {
            guard current else { return }
            problems.readFailed(RecapReads.readProblem)
        }
    }

    private func setEnabled(_ id: String, _ on: Bool) async {
        guard !working else { return }
        working = true
        defer { working = false }
        do {
            try await service.setEnabled(id, on)
            problems.actionSucceeded()
        } catch {
            problems.actionFailed(RecapReads.saveProblem(error, service: service))
        }
    }

    private func delete(_ id: String) async {
        deleting = nil
        guard !working else { return }
        working = true
        defer { working = false }
        do {
            try await service.deleteSchedule(id)
            problems.actionSucceeded()
        } catch {
            problems.actionFailed(RecapReads.saveProblem(error, service: service))
        }
    }
}

/// A schedule's row: its title, time, days and the day it reads, and its on/off switch. A tap edits it.
private struct RecapScheduleRow: View {
    let schedule: RecapSchedule
    let disabled: Bool
    let edit: () -> Void
    let setEnabled: (Bool) -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Button(action: edit) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: schedule.title)
                    Text(verbatim: RecapDates.summary(schedule))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityHint("Edits this schedule")
            Toggle(isOn: Binding(get: { schedule.enabled }, set: { on in setEnabled(on) })) {
                Text(verbatim: schedule.title)
            }
            .labelsHidden()
            .disabled(disabled)
        }
    }
}

/// Which schedule the editor is open for: a new morning recap, a new prompt, or a stored schedule.
struct RecapScheduleEditing: Identifiable, Hashable {
    let id: String
    let kind: RecapKind
    /// The stored schedule's ID, or nil for a new one.
    let scheduleID: String?

    static func new(_ kind: RecapKind) -> RecapScheduleEditing {
        RecapScheduleEditing(id: "new." + kind.rawValue, kind: kind, scheduleID: nil)
    }

    static func edit(_ schedule: RecapSchedule) -> RecapScheduleEditing {
        RecapScheduleEditing(id: schedule.id, kind: schedule.kind, scheduleID: schedule.id)
    }
}

/// Adds or edits a schedule: a prompt's name, question and the day it reads; the time and days of either; whether a
/// stored one is on; and Delete after a confirmation. Save is enabled only for a change the store will take
/// (`RecapScheduleDraft.problem(among:in:)`), and every control is disabled while a write runs. Unsaved edits survive a
/// read that lands meanwhile, and Cancel asks before throwing them away.
struct RecapScheduleEditor: View {
    let editing: RecapScheduleEditing
    /// The schedule as last read; nil for a new one, or once it was deleted elsewhere.
    let latest: RecapSchedule?
    let others: [RecapSchedule]
    @Environment(KeeperRecapsService.self) private var service
    @Environment(\.dismiss) private var dismiss
    @State private var draft: RecapScheduleDraft
    @State private var problem: String?
    @State private var working = false
    @State private var confirmingDiscard = false
    @State private var confirmingDelete = false

    init(editing: RecapScheduleEditing, latest: RecapSchedule?, others: [RecapSchedule]) {
        self.editing = editing
        self.latest = latest
        self.others = others
        _draft = State(initialValue: latest.map { RecapScheduleDraft($0, in: .current) } ?? RecapScheduleDraft(new: editing.kind, in: .current))
    }

    private var isNew: Bool { editing.scheduleID == nil }
    /// A stored schedule that a read no longer lists: deleted elsewhere.
    private var gone: Bool { !isNew && latest == nil }
    private var invalid: RecapScheduleInvalid? { draft.problem(among: others, in: .current) }
    private var canSave: Bool { !working && !gone && invalid == nil && (isNew || draft.hasEdits) }

    var body: some View {
        NavigationStack {
            Form {
                if let problem {
                    Label { Text(verbatim: problem) } icon: { Image(systemName: "exclamationmark.triangle") }
                        .foregroundStyle(.secondary)
                }
                if gone {
                    Text(verbatim: RecapScreenWording.scheduleGone)
                        .foregroundStyle(.secondary)
                }
                if draft.kind == .prompt {
                    Section {
                        RemindersTextEditor(text: $draft.title, label: "Prompt name")
                    } header: {
                        Text("Name")
                    } footer: {
                        Text(verbatim: "\(draft.titleCount) of \(RecapScheduleRules.maximumTitle) characters")
                    }
                    Section {
                        RemindersTextEditor(text: $draft.prompt, label: "Prompt")
                    } header: {
                        Text("Ask")
                    } footer: {
                        Text(verbatim: "\(draft.promptCount) of \(RecapScheduleRules.maximumPrompt) characters. " + RecapScreenWording.promptNote)
                    }
                }
                Section {
                    DatePicker("Time", selection: $draft.time, displayedComponents: .hourAndMinute)
                } header: {
                    Text("Time")
                } footer: {
                    Text(verbatim: RecapScreenWording.timeFooter)
                }
                Section("Days") {
                    ForEach(RecapScreenWording.orderedWeekdays(firstWeekday: Calendar.current.firstWeekday), id: \.self) { day in
                        Toggle(Calendar.current.weekdaySymbols[day - 1],
                               isOn: Binding(get: { draft.weekdays.contains(day) }, set: { _ in draft.toggle(weekday: day) }))
                    }
                }
                if draft.kind == .prompt {
                    Section("Reads") {
                        Picker("Reads", selection: $draft.coverage) {
                            Text("The same day, up to this time").tag(RecapCoverage.sameDay)
                            Text("The day before").tag(RecapCoverage.previousDay)
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                    }
                }
                if !isNew {
                    Section {
                        Toggle("On", isOn: $draft.enabled)
                    } footer: {
                        Text(verbatim: RecapScreenWording.reenableNote)
                    }
                }
                if let invalid {
                    Section {
                        Text(verbatim: RecapScreenWording.problem(invalid))
                            .foregroundStyle(.secondary)
                    }
                }
                Section {
                    Text(verbatim: RecapScreenWording.timingNote)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if !isNew {
                    Section {
                        Button(role: .destructive) { confirmingDelete = true } label: {
                            Label("Delete Schedule", systemImage: "trash")
                        }
                        .disabled(working || gone)
                    }
                }
            }
            .disabled(working)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        if draft.hasEdits { confirmingDiscard = true } else { dismiss() }
                    }
                    .disabled(working)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isNew ? "Add" : "Save") { Task { await save() } }
                        .disabled(!canSave)
                }
            }
            // A swipe down never throws away edits or interrupts a write.
            .interactiveDismissDisabled(draft.hasEdits || working)
            .confirmationDialog(RecapScreenWording.discardTitle, isPresented: $confirmingDiscard, titleVisibility: .visible) {
                Button("Discard Changes", role: .destructive) { dismiss() }
            }
            .confirmationDialog(RecapScreenWording.deleteScheduleTitle, isPresented: $confirmingDelete, titleVisibility: .visible) {
                Button("Delete Schedule", role: .destructive) { Task { await delete() } }
            } message: {
                Text(verbatim: RecapScreenWording.deleteScheduleMessage)
            }
            // A field the owner left alone follows the schedule as it is read again.
            .onChange(of: latest) { _, latest in
                if let latest { draft.follow(latest, in: .current) }
            }
        }
    }

    private var title: String {
        switch (isNew, draft.kind) {
        case (true, .recap): "Morning Recap"
        case (true, .prompt): "New Prompt"
        case (false, .recap): "Morning Recap"
        case (false, .prompt): "Edit Prompt"
        }
    }

    private func save() async {
        guard canSave else { return }
        working = true
        defer { working = false }
        let time = draft.hourAndMinute(in: .current)
        do {
            if let id = editing.scheduleID {
                guard let latest, latest.id == id else {
                    problem = RecapScreenWording.scheduleGone
                    return
                }
                try await service.update(draft.schedule(onto: latest, in: .current, now: Date()))
            } else if draft.kind == .recap {
                try await service.addRecap(hour: time.hour, minute: time.minute, weekdays: draft.weekdays)
            } else {
                try await service.addPrompt(title: draft.title, prompt: draft.prompt, hour: time.hour, minute: time.minute,
                                            weekdays: draft.weekdays, coverage: draft.coverage)
            }
            dismiss()
        } catch {
            problem = RecapReads.saveProblem(error, service: service)
        }
    }

    private func delete() async {
        guard let id = editing.scheduleID, !working else { return }
        working = true
        defer { working = false }
        do {
            try await service.deleteSchedule(id)
            dismiss()
        } catch {
            problem = RecapReads.saveProblem(error, service: service)
        }
    }
}
