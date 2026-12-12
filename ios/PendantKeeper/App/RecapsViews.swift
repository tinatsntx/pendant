import Foundation
import Observation
import PendantAssistant
import PendantModels
import SwiftUI
import UIKit

// Phase 4b-2 of the parity plan (docs/keeper-ai-design.md §2.4, §19): the Recaps history and an entry's page, on the
// 4b-1 engine (`KeeperRecapsService`, `RecapBook`). They open on Today's navigation stack, from Today's Recaps button or
// a tap on a recap alert. The views only draw `RecapHistoryRow`, `RecapEntryContent` and `RemindersSourceRow`
// (PendantAssistant, tested on Linux) and hand taps to `RecapBook` through the service.
//
// Every line, answer and quote comes from `RecapBook.history()` or `entry(_:)`, judged against the Private marks as
// they are now, and shows only from a read made under the current privacy revision while Keeper is in the foreground
// (`RemindersRead`): as soon as a mark is asked for, Keeper leaves the foreground or recaps change, the page shows
// times only until a fresh read lands. Recap text is drawn with `Text(verbatim:)`, never as Markdown, never
// selectable, with no copy, share, drag, link or data detector path (#32 is off). A source test
// (`RecapScreensSourceGuardTests`) keeps it so. Nothing here reaches the network, notifications or Apple Reminders.

/// Recaps' reads, off the main actor, the privacy index brought up to date first while the marks can't judge.
enum RecapReads {
    static func history(_ book: RecapBook) async throws -> [RecapEntryListing] {
        try await Task.detached(priority: .userInitiated) {
            try await book.history(refreshingIndex: KeeperRecaps.refreshPrivacyIndex)
        }.value
    }

    static func entry(_ id: String, in book: RecapBook) async throws -> RecapEntryLookup {
        try await Task.detached(priority: .userInitiated) {
            try await book.lookUp(id, refreshingIndex: KeeperRecaps.refreshPrivacyIndex)
        }.value
    }

    static func schedules(_ book: RecapBook) async throws -> [RecapSchedule] {
        try await Task.detached(priority: .userInitiated) { try await book.schedules() }.value
    }

    /// What a read that failed says: unlock first while protected data is unavailable, else try again.
    @MainActor
    static var readProblem: String {
        UIApplication.shared.isProtectedDataAvailable ? RecapScreenWording.couldNotRead : RecapScreenWording.locked
    }

    /// What a schedule write that failed says.
    @MainActor
    static func saveProblem(_ error: any Error, service: KeeperRecapsService) -> String {
        if let invalid = error as? RecapScheduleInvalid { return RecapScreenWording.problem(invalid) }
        if let missing = error as? RecapNotFound {
            return missing.id == "library" ? service.problem ?? RecapScreenWording.couldNotSave : RecapScreenWording.scheduleGone
        }
        return UIApplication.shared.isProtectedDataAvailable ? RecapScreenWording.couldNotSave : RecapScreenWording.locked
    }
}

/// Dates as the Recaps screens say them, in the phone's zone.
enum RecapDates {
    /// `yyyy-MM-dd` as a weekday and date, such as "Wednesday, December 9".
    static func day(_ name: String) -> String {
        guard let date = RemindersCalendar.date(ofDay: name, in: .current) else { return name }
        return date.formatted(.dateTime.weekday(.wide).month(.wide).day())
    }

    /// The day an entry read, and up to when for a run that read its own day.
    static func covers(_ content: RecapEntryContent) -> String {
        let covered = "Covers " + Self.day(content.coveredDay)
        return content.coversUpToRun ? covered + ", up to " + content.due.formatted(.dateTime.hour().minute()) : covered
    }

    /// When it was written, and rewritten when that was later.
    static func written(_ content: RecapEntryContent) -> String {
        let first = "Written " + content.created.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute())
        guard content.updated.timeIntervalSince(content.created) > 60 else { return first }
        return first + " · updated " + content.updated.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute())
    }

    /// A schedule's time, days, day read and whether it is off.
    static func summary(_ schedule: RecapSchedule) -> String {
        let calendar = Calendar.current
        let time = RecapScheduleDraft.pickerDate(hour: schedule.hour, minute: schedule.minute, in: calendar)
            .formatted(.dateTime.hour().minute())
        var parts = [time, RecapScreenWording.days(schedule.weekdays, symbols: calendar.shortWeekdaySymbols,
                                                   firstWeekday: calendar.firstWeekday)]
        if schedule.kind == .prompt { parts.append(RecapScreenWording.coverage(schedule.coverage)) }
        if !schedule.enabled { parts.append("Off") }
        return parts.joined(separator: " · ")
    }
}

/// The Recaps pages on Today's stack; Today draws a passage and a search itself (`KeeperLibraryTab`).
struct RecapPage: View {
    let route: RecapRoute

    var body: some View {
        switch route {
        case .history: RecapsHistoryView()
        case .entry(let id): RecapEntryView(id: id)
        case .schedules: RecapSchedulesView()
        case .passage, .search: EmptyView()
        }
    }
}

/// A problem line, with a dismiss button for an action's failure.
struct RecapProblemLine: View {
    let problem: String
    let dismiss: (() -> Void)?

    var body: some View {
        HStack {
            Label { Text(verbatim: problem) } icon: { Image(systemName: "exclamationmark.triangle") }
                .foregroundStyle(.secondary)
            if let dismiss {
                Spacer()
                Button("Dismiss", systemImage: "xmark.circle.fill", action: dismiss)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: History

/// Every entry, newest run first: its title, the day it covers and what it holds, never its words. A tap opens the
/// entry; swipe to delete it, after a confirmation. Schedules are one tap away.
struct RecapsHistoryView: View {
    @Environment(KeeperRecapsService.self) private var service
    @Environment(KeeperAutomation.self) private var automation
    @Environment(\.scenePhase) private var scenePhase
    @State private var aiState = KeeperAIState.shared
    /// The entries as last read, with the privacy revision they were read under.
    @State private var read = RemindersRead<[RecapEntryListing]>()
    @State private var problems = RemindersProblems()
    @State private var hasSchedules = false
    @State private var deleting: RecapHistoryRow?
    @State private var working = false

    /// Entries only from a read under the current Private marks; withheld otherwise.
    private var entries: [RecapEntryListing]? { read.shown(revision: aiState.privacyRevision) }

    /// Whether the last read's marks couldn't judge: it reads again when the archive opens or changes.
    private var waitsForMarks: Bool { read.value?.contains { $0.marksUnavailable != nil } ?? false }

    var body: some View {
        content
            .navigationTitle(RecapScreenWording.historyTitle)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    NavigationLink(value: RecapRoute.schedules) {
                        Label(RecapScreenWording.schedulesTitle, systemImage: "calendar.badge.clock")
                    }
                }
            }
            .confirmationDialog(RecapScreenWording.deleteEntryTitle,
                                isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                                titleVisibility: .visible, presenting: deleting) { row in
                Button("Delete Entry", role: .destructive) { Task { await delete(row.id) } }
            } message: { _ in
                Text(verbatim: RecapScreenWording.deleteEntryMessage)
            }
            // Read when the page appears, when Keeper comes to the foreground, after recaps change here or in a
            // charging run or a catch-up, and as soon as a Private mark is asked for and once it is saved. While the
            // last read's marks couldn't judge, also when the archive opens or changes. No polling.
            .task(id: Reload(revision: service.revision, privacy: aiState.privacyRevision, active: scenePhase == .active,
                             archive: waitsForMarks ? automation.media?.refreshID ?? -1 : nil)) {
                guard scenePhase == .active else { return }
                await load()
            }
            .onChange(of: service.revision) { read.invalidate() }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { read.invalidate(discardPending: true) }
            }
    }

    private struct Reload: Hashable {
        let revision: Int
        let privacy: Int
        let active: Bool
        let archive: Int?
    }

    @ViewBuilder private var content: some View {
        if let entries {
            List {
                if let problem = problems.shown {
                    RecapProblemLine(problem: problem, dismiss: problems.action == nil ? nil : { problems.dismissAction() })
                }
                if entries.contains(where: { $0.marksUnavailable != nil }) {
                    Label { Text(verbatim: RecapWording.marksUnknown) } icon: { Image(systemName: "lock") }
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if entries.isEmpty {
                    ContentUnavailableView {
                        Label(RecapScreenWording.emptyHistoryTitle, systemImage: "sun.horizon").lineLimit(nil)
                    } description: {
                        Text(verbatim: hasSchedules ? RecapScreenWording.emptyHistoryWithSchedules : RecapScreenWording.emptyHistoryNoSchedules)
                    } actions: {
                        NavigationLink(value: RecapRoute.schedules) { Text(verbatim: RecapScreenWording.schedulesTitle) }
                            .buttonStyle(.bordered)
                    }
                    .listRowBackground(Color.clear)
                }
                ForEach(entries.map(RecapHistoryRow.init)) { row in
                    NavigationLink(value: RecapRoute.entry(row.id)) {
                        RecapHistoryRowView(row: row)
                    }
                    .swipeActions {
                        Button("Delete", systemImage: "trash", role: .destructive) { deleting = row }
                            .disabled(working)
                    }
                }
            }
            .refreshable { await load() }
        } else if let problem = problems.shown {
            ContentUnavailableView {
                Label("Recaps Unavailable", systemImage: "sun.horizon")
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

    private func load() async {
        guard !Task.isCancelled, scenePhase == .active else { return }
        let token = read.beginRead()
        let revision = aiState.privacyRevision
        let generation = service.revision
        var current: Bool {
            !Task.isCancelled && read.isCurrent(token) && generation == service.revision
                && revision == aiState.privacyRevision && scenePhase == .active
        }
        guard let recaps = await service.open() else {
            guard current else { return }
            problems.readFailed(service.problem ?? RecapScreenWording.couldNotRead)
            return
        }
        do {
            let listings = try await RecapReads.history(recaps.book)
            let schedules = (try? await RecapReads.schedules(recaps.book)) ?? []
            // A read the privacy revision moved past is dropped: a later one follows (`task(id:)`).
            guard current else { return }
            if read.loaded(listings, token: token, revision: revision) {
                problems.readSucceeded()
                hasSchedules = !schedules.isEmpty
            }
        } catch {
            guard current else { return }
            problems.readFailed(RecapReads.readProblem)
        }
    }

    private func delete(_ id: String) async {
        deleting = nil
        guard !working else { return }
        working = true
        defer { working = false }
        guard let recaps = await service.open() else {
            problems.actionFailed(service.problem ?? RecapScreenWording.couldNotSave)
            return
        }
        do {
            try await recaps.book.deleteEntry(id)
            problems.actionSucceeded()
        } catch {
            problems.actionFailed(RecapScreenWording.couldNotSave)
        }
        service.changed([])
    }
}

/// A history row: the title, the day it covers and its status. Never a line, an answer or a quote.
private struct RecapHistoryRowView: View {
    let row: RecapHistoryRow

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: row.title)
                .font(.headline)
            Text(verbatim: RecapDates.day(row.coveredDay))
                .font(.subheadline)
            Text(verbatim: row.status)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Shows this entry")
    }
}

// MARK: An entry

/// One entry: when it ran and what day it read, who wrote it, its parts (a recap) or its answer with numbered
/// citations (a prompt), the passages offered when no model answered with a search of its words, its notices, why
/// anything is hidden, and Delete after a confirmation. Its words show only from a read under the current Private
/// marks while Keeper is in the foreground; a tap on an alert opens this page and reads it afresh.
struct RecapEntryView: View {
    let id: String
    @Environment(KeeperRecapsService.self) private var service
    @Environment(KeeperAutomation.self) private var automation
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss
    @State private var aiState = KeeperAIState.shared
    /// The entry as last read, with the privacy revision it was read under.
    @State private var read = RemindersRead<RecapEntryLookup>()
    @State private var problems = RemindersProblems()
    @State private var confirmingDelete = false
    @State private var working = false

    private var screen: RecapEntryScreen { read.screen(revision: aiState.privacyRevision) }

    /// Whether the last read's marks couldn't judge: it reads again when the archive opens or changes.
    private var waitsForMarks: Bool {
        if case .found(let listing)? = read.value { return listing.marksUnavailable != nil }
        return false
    }

    var body: some View {
        page
            .navigationTitle(RecapScreenWording.screenTitle)
            .navigationBarTitleDisplayMode(.inline)
            .confirmationDialog(RecapScreenWording.deleteEntryTitle, isPresented: $confirmingDelete, titleVisibility: .visible) {
                Button("Delete Entry", role: .destructive) { Task { await delete() } }
            } message: {
                Text(verbatim: RecapScreenWording.deleteEntryMessage)
            }
            // Read when the page opens (an alert's tap included), when Keeper comes to the foreground, after recaps
            // change (a charging run may rewrite it), and as soon as a Private mark is asked for and once it is saved;
            // while the marks couldn't judge, also when the archive opens or changes. Until that read lands, the page
            // shows times only. No polling.
            .task(id: Reload(entry: id, revision: service.revision, privacy: aiState.privacyRevision, active: scenePhase == .active,
                             archive: waitsForMarks ? automation.media?.refreshID ?? -1 : nil)) {
                guard scenePhase == .active else { return }
                await load()
            }
            .onChange(of: service.revision) { read.invalidate() }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { read.invalidate(discardPending: true) }
            }
    }

    private struct Reload: Hashable {
        let entry: String
        let revision: Int
        let privacy: Int
        let active: Bool
        let archive: Int?
    }

    @ViewBuilder private var page: some View {
        switch screen {
        case .shown(let content):
            RecapEntryList(content: content, problem: problems.shown,
                           dismissProblem: problems.action == nil ? nil : { problems.dismissAction() },
                           working: working, delete: { confirmingDelete = true })
                .refreshable { await load() }
        case .gone:
            ContentUnavailableView {
                Label(RecapScreenWording.goneTitle, systemImage: "sun.horizon").lineLimit(nil)
            } description: {
                Text(verbatim: RecapScreenWording.goneMessage)
            }
        case .loading:
            if let problem = problems.shown {
                ContentUnavailableView {
                    Label("Entry Unavailable", systemImage: "sun.horizon")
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
    }

    private func load() async {
        guard !Task.isCancelled, scenePhase == .active else { return }
        let token = read.beginRead()
        let revision = aiState.privacyRevision
        let generation = service.revision
        var current: Bool {
            !Task.isCancelled && read.isCurrent(token) && generation == service.revision
                && revision == aiState.privacyRevision && scenePhase == .active
        }
        guard let recaps = await service.open() else {
            guard current else { return }
            problems.readFailed(service.problem ?? RecapScreenWording.couldNotRead)
            return
        }
        do {
            let lookup = try await RecapReads.entry(id, in: recaps.book)
            guard current else { return }
            if read.loaded(lookup, token: token, revision: revision) { problems.readSucceeded() }
        } catch {
            guard current else { return }
            problems.readFailed(RecapReads.readProblem)
        }
    }

    private func delete() async {
        guard !working else { return }
        working = true
        defer { working = false }
        guard let recaps = await service.open() else {
            problems.actionFailed(service.problem ?? RecapScreenWording.couldNotSave)
            return
        }
        do {
            try await recaps.book.deleteEntry(id)
            service.changed([])
            dismiss()
        } catch {
            problems.actionFailed(RecapScreenWording.couldNotSave)
        }
    }
}

/// An entry's content as a list.
private struct RecapEntryList: View {
    let content: RecapEntryContent
    let problem: String?
    let dismissProblem: (() -> Void)?
    let working: Bool
    let delete: () -> Void

    var body: some View {
        List {
            if let problem {
                RecapProblemLine(problem: problem, dismiss: dismissProblem)
            }
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: content.title)
                        .font(.headline)
                    Text(verbatim: RecapDates.covers(content))
                    Text(verbatim: RecapDates.written(content))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let origin = content.origin {
                        Text(verbatim: origin)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
            }
            if content.kind == .prompt, !content.prompt.isEmpty {
                Section(RecapScreenWording.promptHeader) {
                    Text(verbatim: content.prompt)
                }
            }
            if let note = content.marksNote ?? content.heldBackNote {
                Label { Text(verbatim: note) } icon: { Image(systemName: "lock") }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if let message = content.stateMessage {
                Section {
                    Text(verbatim: message)
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(content.parts) { part in
                Section(part.title) {
                    ForEach(Array(part.lines.enumerated()), id: \.offset) { _, line in
                        if let text = line.text {
                            Text(verbatim: text)
                        } else {
                            Text(verbatim: RecapScreenWording.hiddenLine)
                                .foregroundStyle(.secondary)
                        }
                        ForEach(Array(line.sources.enumerated()), id: \.offset) { _, row in
                            RecapSourceRowView(row: row, number: nil)
                                .padding(.leading, 12)
                        }
                    }
                }
            }
            if let answer = content.answer {
                Section(RecapScreenWording.answerHeader) {
                    Text(verbatim: answer)
                }
                if !content.citations.isEmpty {
                    Section(RecapScreenWording.citationsHeader) {
                        ForEach(Array(content.citations.enumerated()), id: \.offset) { _, citation in
                            RecapSourceRowView(row: citation.source, number: citation.number)
                        }
                    }
                }
            }
            if !content.offered.isEmpty {
                Section(RecapScreenWording.offeredHeader) {
                    ForEach(Array(content.offered.enumerated()), id: \.offset) { _, row in
                        RecapSourceRowView(row: row, number: nil)
                    }
                }
            }
            if let query = content.searchQuery {
                Section {
                    NavigationLink(value: RecapRoute.search(query)) {
                        Label { Text(verbatim: RecapScreenWording.searchButton) } icon: { Image(systemName: "magnifyingglass") }
                    }
                    .accessibilityHint("Searches your transcripts for the prompt's words")
                } footer: {
                    Text("Search includes recordings marked Private. You can edit the search phrase.")
                }
            }
            if !content.notices.isEmpty {
                Section {
                    ForEach(content.notices, id: \.self) { notice in
                        Label { Text(verbatim: notice) } icon: { Image(systemName: "info.circle") }
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Section {
                Button(role: .destructive, action: delete) {
                    Label("Delete Entry", systemImage: "trash")
                }
                .disabled(working)
            }
        }
    }
}

/// A cited or offered passage: its number for a citation, its time, its quote only as `RemindersSourceRow` allows it
/// now, or why only its time shows. It plays only while public (`RecapRoute.playing`), through the shared recording
/// view at the passage's start.
struct RecapSourceRowView: View {
    let row: RemindersSourceRow
    let number: Int?

    var body: some View {
        if let route = RecapRoute.playing(row) {
            NavigationLink(value: route) { label(playable: true) }
                .accessibilityHint("Plays the recording from this passage")
        } else {
            label(playable: false)
        }
    }

    private func label(playable: Bool) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    if let number {
                        Text(verbatim: "[\(number)]")
                            .font(.caption.weight(.semibold))
                            .monospacedDigit()
                    }
                    Text(row.date, format: .dateTime.weekday(.abbreviated).hour().minute())
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let quote = row.quote {
                    Text(verbatim: "\u{201C}\(quote)\u{201D}")
                        .font(.callout)
                }
                // Why only its time shows, saying Private only as far as the marks could tell.
                if let note = row.note {
                    Text(verbatim: note)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        } icon: {
            Image(systemName: playable ? "play.circle.fill" : "clock")
        }
        .accessibilityElement(children: .combine)
    }
}
