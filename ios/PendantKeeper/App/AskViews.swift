import Foundation
import Observation
import PendantAssistant
import PendantModels
import SwiftUI

// Phase 3b-2 of the parity plan (docs/keeper-ai-design.md §2.3, §2.6, §15): the Ask tab (chats and the chat
// screen), Today's Ask entry and Starred list, and starring a passage. The views only draw `AskChatState` and
// `AskStarRow` (PendantAssistant, tested on Linux) and hand taps to `AskChatSession` and `AskStars`.
//
// Ask text is never selectable and has no copy, share, hand-off or Shortcuts path (#32 is off): answers,
// citations and offered passages are plain `Text`, and a source test (`AskSourceGuardTests`) keeps it so.
// Everything is answered on this iPhone; Gate 3c (`KeeperFeatures.cloudAsk`) is off, so there is no consent
// sheet and no other destination, and the chip always reads "On device · <model name>".
//
// Phase 6a-4 (§23): a citation or offered passage can be imported Limitless history. Its row says "Limitless history",
// has no star, and opens the history's own entry page at the cited segment (`ImportedHistoryCitationPage`) on the Ask
// tab's stack, never a recording.

/// Keeper's own wording for the app's Ask screens.
enum AskScreenWording {
    static let noLibrary = "Ask opens once Keeper has transcribed a recording or you have imported Limitless history."
    static let couldNotOpen = "Ask couldn't open just now. Try again in a moment."
    static let deleteMessage = "Deletes this chat's questions and answers from Keeper. Your recordings aren't touched."
    static let starsFooter = "A star keeps a passage in Today's Starred list. It holds no transcript text: the text is read again, and left out for Private recordings, each time the list is shown."
    static let noStars = "Star a passage in a recording or in an Ask answer to keep it here."
}

/// Ask, built once per app run, the first time a screen needs it (`KeeperAsk`). Nothing is opened at launch.
@MainActor
@Observable
final class KeeperAskService {
    private(set) var ask: KeeperAsk?
    /// Why Ask isn't open; nil while it is, or before anything asked for it.
    private(set) var problem: String?
    /// Moves after a chat or a star changes, so Today's entry and the lists read again.
    private(set) var revision = 0
    @ObservationIgnored private var opening: Task<KeeperAsk?, Never>?
    /// One live session per chat, so a chat opened again shows its running answer (review round 1 of PR #60, F1).
    @ObservationIgnored private var sessions: AskChatSessions?

    /// Ask, opened off the main actor the first time. Nil before Keeper has a transcript library.
    func open() async -> KeeperAsk? {
        if let ask { return ask }
        if let opening { return await opening.value }
        let started = Task<KeeperAsk?, Never> {
            let result = await Task.detached(priority: .userInitiated) { () -> Result<KeeperAsk?, any Error> in
                Result { try KeeperAsk.open() }
            }.value
            opening = nil
            switch result {
            case .success(let opened?):
                ask = opened
                problem = nil
                return opened
            case .success(nil):
                problem = AskScreenWording.noLibrary
                return nil
            case .failure:
                problem = AskScreenWording.couldNotOpen
                return nil
            }
        }
        opening = started
        return await started.value
    }

    func changed() { revision += 1 }

    /// The live session of `chatID` (a new one for a new chat), or nil while Ask can't open.
    func session(chatID: String?) async -> AskChatSession? {
        guard let ask = await open() else { return nil }
        let sessions = sessions ?? AskChatSessions(engine: ask.engine)
        if self.sessions == nil {
            // A run asking or ending moves `revision`, shown or not, so the lists read again (Gemini G3).
            sessions.onActivity = { [weak self] in self?.changed() }
            self.sessions = sessions
        }
        return sessions.session(chatID: chatID)
    }

    /// A chat about to be deleted: its running answer is stopped and its session dropped.
    func forget(_ chatID: String) {
        sessions?.forget(chatID)
    }
}

// MARK: Ask tab

/// The Ask tab shows chats and the sources their citations open.
struct AskTab: View {
    @Environment(KeeperNavigation.self) private var navigation
    /// A cited entry can push a HistoryRoute for its audio after the AskRoute pages.
    @State private var path = NavigationPath()

    var body: some View {
        NavigationStack(path: $path) {
            AskChatsList(open: { path.append(AskRoute.chat($0)) }, newChat: { path.append(AskRoute.newChat(UUID())) })
                .navigationDestination(for: AskRoute.self) { route in
                    switch route {
                    case .newChat:
                        AskChatScreen(chatID: nil, play: play)
                    case .chat(let id):
                        AskChatScreen(chatID: id, play: play)
                    case let .passage(id, offset):
                        KeeperPassageDestination(recordingID: id, offset: offset)
                    case .history(let link):
                        ImportedHistoryCitationPage(entryID: link.entryID, segment: link.segment, segmentHash: link.segmentHash)
                    }
                }
                // The history's own pages (an entry's audio windows), as on Today's stack.
                .limitlessHistoryPages()
        }
        .onChange(of: navigation.askRequest, initial: true) { _, request in
            guard let request else { return }
            navigation.askRequest = nil
            switch request {
            case .newChat: path = NavigationPath([AskRoute.newChat(UUID())])
            case .chat(let id): path = NavigationPath([AskRoute.chat(id)])
            }
        }
    }

    private func play(_ link: AskSourceLink) {
        path.append(AskRoute.opening(link))
    }
}

/// Every chat, most recently updated first, with its date and first question. Delete asks first.
private struct AskChatsList: View {
    let open: (String) -> Void
    let newChat: () -> Void
    @Environment(KeeperAskService.self) private var service
    @State private var chats: [AskChat]?
    @State private var problem: String?
    @State private var deleting: AskChat?

    var body: some View {
        List {
            Section {
                Button(action: newChat) {
                    Label("New chat", systemImage: "square.and.pencil")
                }
            } footer: {
                Text(verbatim: "Answers are written on this iPhone and cite the passages they come from. " + AskChatWording.historyNote)
            }
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
            }
            if let chats, !chats.isEmpty {
                Section("Chats") {
                    ForEach(chats) { chat in
                        Button { open(chat.id) } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: chat.title).lineLimit(2)
                                Text(chat.updated, format: .dateTime.weekday(.abbreviated).month().day().hour().minute())
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                        .swipeActions {
                            Button("Delete", systemImage: "trash", role: .destructive) { deleting = chat }
                        }
                    }
                }
            } else if chats != nil, problem == nil {
                Text("No chats yet.").foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Ask")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(action: newChat) { Label("New chat", systemImage: "square.and.pencil") }
            }
        }
        .confirmationDialog("Delete this chat?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { chat in
            Button("Delete Chat", role: .destructive) { Task { await delete(chat) } }
        } message: { _ in
            Text(AskScreenWording.deleteMessage)
        }
        .refreshable { await load() }
        .task(id: service.revision) { await load() }
    }

    private func load() async {
        guard let ask = await service.open() else {
            problem = service.problem
            chats = []
            return
        }
        do {
            chats = try await ask.engine.chats()
            problem = nil
        } catch {
            problem = AskChatWording.historyUnreadable
        }
    }

    private func delete(_ chat: AskChat) async {
        deleting = nil
        guard let ask = await service.open() else { return }
        service.forget(chat.id)
        do {
            try await ask.engine.deleteChat(chat.id)
            chats?.removeAll { $0.id == chat.id }
            service.changed()
        } catch {
            problem = "The chat couldn't be deleted. Try again."
        }
    }
}

// MARK: Chat screen

/// Holds one chat's session for SwiftUI: `state` follows `AskChatSession.state`.
@MainActor
@Observable
final class AskChatScreenModel {
    let session: AskChatSession
    private(set) var state: AskChatState

    init(session: AskChatSession) {
        self.session = session
        state = session.state
        session.onChange = { [weak self] next in self?.state = next }
    }
}

/// One chat: streamed answers with citations, Stop and Retry, notices, the destination chip, the scope controls,
/// starter chips on an empty chat, and the question field with on-device dictation.
private struct AskChatScreen: View {
    let chatID: String?
    let play: (AskSourceLink) -> Void
    @Environment(KeeperAskService.self) private var service
    @State private var model: AskChatScreenModel?
    @State private var draft = ""
    @State private var scope = AskScopeChoice()
    @State private var choosingScope = false
    @State private var zone = TimeZone.current
    @State private var starred: Set<PassageLink> = []

    var body: some View {
        Group {
            if let model {
                chat(model)
            } else if let problem = service.problem {
                ContentUnavailableView("Ask Unavailable", systemImage: "bubble.left.and.exclamationmark.bubble.right",
                                       description: Text(problem))
            } else {
                ProgressView("Opening Ask")
            }
        }
        .navigationTitle(model?.state.turns.first.map { AskChat.title(for: $0.question) } ?? "New chat")
        .navigationBarTitleDisplayMode(.inline)
        .task { await prepare() }
        // Star icons follow stars changed in the recording view or the Starred list (review round 1 of PR #60, F7).
        .task(id: service.revision) { await loadStars() }
    }

    private func prepare() async {
        // The chat's live session: opened again while its answer is written, it shows that run (F1).
        guard model == nil, let session = await service.session(chatID: chatID) else { return }
        zone = await KeeperTranscripts.timeZone()
        let screen = AskChatScreenModel(session: session)
        model = screen
        await session.load()
        scope = AskScopeChoice(session.state.scope)
    }

    @ViewBuilder private func chat(_ model: AskChatScreenModel) -> some View {
        let state = model.state
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 20) {
                    if let problem = state.problem {
                        Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                    }
                    if !state.ready {
                        ProgressView("Opening chat")
                    }
                    if state.showsStarters {
                        AskStarters { model.session.ask($0) }
                    }
                    ForEach(state.turns) { turn in
                        AskTurnView(turn: turn, starred: starred, play: play, star: { citation in
                            Task { await toggleStar(citation) }
                        }, retry: { model.session.retry(turn.id) })
                        .id(turn.id)
                    }
                }
                .padding()
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: state.turns.last?.text) {
                if let last = state.turns.last { proxy.scrollTo(last.id, anchor: .bottom) }
            }
            .onChange(of: state.turns.count) {
                if let last = state.turns.last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            HStack {
                // The destination chip: always shown; in this build always this iPhone (Gate 3c is off).
                Label(state.chip, systemImage: "iphone")
                    .font(.caption)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.thinMaterial, in: Capsule())
                    .accessibilityLabel("Answers are written \(state.chip)")
                Spacer()
                Button { choosingScope = true } label: {
                    Label(scope.label, systemImage: "line.3.horizontal.decrease.circle")
                        .font(.caption)
                        .lineLimit(1)
                }
                .disabled(state.isRunning)
                .accessibilityHint("Choose which days and which person Ask searches")
            }
            .padding(.horizontal)
            .padding(.vertical, 6)
            .background(.bar)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // Questions wait until the chat's history is shown (review round 1 of PR #60, F5).
            AskQuestionField(draft: $draft, running: state.isRunning, accepting: state.acceptsQuestions, send: {
                if model.session.ask(draft) { draft = "" }
            }, stop: { model.session.stop() })
        }
        .sheet(isPresented: $choosingScope) {
            AskScopeSheet(choice: scope, zone: zone) { chosen in
                scope = chosen
                model.session.setScope(chosen.scope)
            }
        }
    }

    private func loadStars() async {
        guard let ask = await service.open(), let stars = try? await ask.engine.history.stars() else { return }
        starred = Set(stars.map(\.link))
    }

    /// Acts on the stored star, never on the icon as drawn (F7).
    private func toggleStar(_ citation: AskCitation) async {
        guard let ask = await service.open() else { return }
        _ = try? await ask.stars.toggle(citation)
        // Moving the revision reads the stars again (`.task(id: service.revision)`; Gemini K3).
        service.changed()
    }
}

/// Starter chips and the "Summarize…" templates (`AskPrompts`), on an empty chat. Each asks through the same
/// path as a typed question (`AskChatSession.ask(_:)`).
private struct AskStarters: View {
    let ask: (AskPrompt) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(AskChatWording.emptyChat)
                .foregroundStyle(.secondary)
            ForEach(AskPrompts.starters) { prompt in
                Button { ask(prompt) } label: {
                    Text(prompt.title).frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.bordered)
            }
            Menu {
                ForEach(AskPrompts.summaries) { prompt in
                    Button(prompt.title) { ask(prompt) }
                }
            } label: {
                Label("Summarize…", systemImage: "text.badge.star")
            }
            .buttonStyle(.borderedProminent)
        }
    }
}

/// One question and its answer.
private struct AskTurnView: View {
    let turn: AskTurnDisplay
    let starred: Set<PassageLink>
    let play: (AskSourceLink) -> Void
    let star: (AskCitation) -> Void
    let retry: () -> Void

    private var content: AskTurnContent { turn.content }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .trailing, spacing: 2) {
                Text(verbatim: turn.question)
                    .padding(10)
                    .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                Text(AskScopeChoice(turn.scope).label)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)

            switch turn.phase {
            case .searching:
                Label { Text(AskChatWording.searching) } icon: { ProgressView() }
                    .foregroundStyle(.secondary)
            case .stillAnswering:
                Label { Text(AskChatWording.stillAnswering) } icon: { ProgressView() }
                    .foregroundStyle(.secondary)
            case .writing where turn.text.isEmpty:
                Label { Text(AskChatWording.writing) } icon: { ProgressView() }
                    .foregroundStyle(.secondary)
            default:
                if !turn.text.isEmpty { Text(verbatim: turn.text) }
            }
            if turn.phase == .stopped {
                Label(AskChatWording.stopped, systemImage: "stop.circle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if let error = turn.inlineError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
            // What shows under the answer, and where each tap goes, is `AskTurnContent` (tested in PendantAssistant).
            if let warning = content.notGrounded {
                Label(warning, systemImage: "questionmark.circle")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.orange)
            }
            ForEach(content.notices, id: \.self) { notice in
                Label(notice.text, systemImage: "info.circle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if !content.citations.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(content.citations, id: \.self) { row in
                        HStack(spacing: 8) {
                            Button { play(row.link) } label: {
                                Label {
                                    Text(verbatim: "[\(row.citation.number)] \(Self.source(row.sourceLabel))\(Self.time(row.citation.date)) · \u{201C}\(row.citation.quote)\u{201D}")
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                } icon: {
                                    Image(systemName: row.sourceLabel == nil ? "play.circle.fill" : "books.vertical")
                                }
                                .font(.footnote)
                            }
                            .buttonStyle(.bordered)
                            .accessibilityHint(Self.hint(row.sourceLabel))
                            // Stars mark recording passages only; imported Limitless history has none.
                            if let passage = row.link.passage {
                                Button { star(row.citation) } label: {
                                    Image(systemName: starred.contains(passage) ? "star.fill" : "star")
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel(starred.contains(passage) ? "Unstar this passage" : "Star this passage")
                            }
                        }
                    }
                }
            }
            if !content.results.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(content.results, id: \.self) { row in
                        Button { play(row.link) } label: {
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    if let date = row.result.date {
                                        Text(verbatim: Self.source(row.sourceLabel) + Self.time(date)).font(.caption).foregroundStyle(.secondary)
                                    } else if let label = row.sourceLabel {
                                        Text(verbatim: label).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Text(verbatim: row.result.text).lineLimit(4).multilineTextAlignment(.leading)
                                }
                            } icon: {
                                Image(systemName: row.sourceLabel == nil ? "play.circle" : "books.vertical")
                            }
                            .font(.footnote)
                        }
                        .buttonStyle(.bordered)
                        .accessibilityHint(Self.hint(row.sourceLabel))
                    }
                }
            }
            if let destination = turn.destination {
                Text(verbatim: destination.chip)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if let notSaved = turn.notSaved {
                Label(notSaved, systemImage: "externaldrive.badge.exclamationmark")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
            if turn.canRetry {
                Button("Retry", systemImage: "arrow.clockwise", action: retry)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
    }

    static func time(_ date: Date) -> String {
        date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute())
    }

    /// "Limitless history · " before an imported row's date, nothing for a recording's.
    static func source(_ label: String?) -> String {
        label.map { $0 + " · " } ?? ""
    }

    /// What a row's tap does, for VoiceOver.
    static func hint(_ label: String?) -> String {
        label == nil ? "Plays the recording from this passage" : "Opens this entry in your Limitless history"
    }
}

/// The question field: send or Stop, and the mic, which dictates on this iPhone only (`KeeperDictation`).
private struct AskQuestionField: View {
    @Binding var draft: String
    let running: Bool
    /// Whether a question can be sent now (the chat's history is shown and nothing runs).
    let accepting: Bool
    let send: () -> Void
    let stop: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var dictation = KeeperDictation()
    /// The question as it was when dictation started; dictated words follow it.
    @State private var dictationBase = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let reason = dictation.availability?.reason {
                Text(reason).font(.caption2).foregroundStyle(.secondary)
            }
            if let problem = dictation.problem {
                Text(problem).font(.caption2).foregroundStyle(.secondary)
            }
            HStack(alignment: .bottom, spacing: 8) {
                TextField("Ask about your recordings", text: $draft, axis: .vertical)
                    .lineLimit(1...4)
                    .textFieldStyle(.roundedBorder)
                Button {
                    toggleDictation()
                } label: {
                    Image(systemName: dictation.listening ? "mic.fill" : "mic")
                        .imageScale(.large)
                }
                .buttonStyle(.borderless)
                .disabled(!(dictation.availability?.isReady ?? false) && !dictation.listening)
                .accessibilityLabel(dictation.listening ? "Stop dictation" : "Dictate on this iPhone")
                if running {
                    Button(role: .destructive) {
                        stop()
                    } label: {
                        Label("Stop", systemImage: "stop.circle.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                } else {
                    Button {
                        // Drops words still being recognized, so they can't refill the field after it is sent.
                        dictation.cancel()
                        send()
                    } label: {
                        Label("Ask", systemImage: "arrow.up.circle.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!accepting || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
        .onAppear { dictation.refresh() }
        .onDisappear { dictation.cancel() }
        // Going to the background (or locking) stops dictation, and so does an interruption while the mic is
        // open, but never the permission alerts of the first tap; coming back reads the permissions again
        // (Gemini G2; review round 2 of PR #60, H1).
        .onChange(of: scenePhase) { _, phase in dictation.sceneChanged(phase) }
    }

    private func toggleDictation() {
        if dictation.listening {
            dictation.finish()
            return
        }
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        dictationBase = trimmed.isEmpty ? "" : trimmed + " "
        Task {
            await dictation.start { text in
                draft = dictationBase + text
            }
        }
    }
}

/// The scope controls: all days, a preset, one day or a range (with the system date picker, in the store's
/// zone), and a person named in the text.
private struct AskScopeSheet: View {
    enum Kind: Hashable { case allDays, today, last7Days, last30Days, day, range }

    let zone: TimeZone
    let apply: (AskScopeChoice) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var kind: Kind
    @State private var day: Date
    @State private var from: Date
    @State private var through: Date
    @State private var person: String

    init(choice: AskScopeChoice, zone: TimeZone, apply: @escaping (AskScopeChoice) -> Void) {
        self.zone = zone
        self.apply = apply
        let now = Date()
        var kind = Kind.allDays
        var day = now, from = now.addingTimeInterval(-6 * 86_400), through = now
        switch choice.dates {
        case .allDays: kind = .allDays
        case .today: kind = .today
        case .last7Days: kind = .last7Days
        case .last30Days: kind = .last30Days
        case .day(let name):
            kind = .day
            day = Self.date(of: name, zone: zone) ?? now
        case .range(let first, let last):
            kind = .range
            from = Self.date(of: first, zone: zone) ?? from
            through = Self.date(of: last, zone: zone) ?? now
        }
        _kind = State(initialValue: kind)
        _day = State(initialValue: day)
        _from = State(initialValue: from)
        _through = State(initialValue: through)
        _person = State(initialValue: choice.person)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Days") {
                    Picker("Days", selection: $kind) {
                        Text("All days").tag(Kind.allDays)
                        Text("Today").tag(Kind.today)
                        Text("Last 7 days").tag(Kind.last7Days)
                        Text("Last 30 days").tag(Kind.last30Days)
                        Text("One day").tag(Kind.day)
                        Text("A range of days").tag(Kind.range)
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                    if kind == .day {
                        DatePicker("Day", selection: $day, in: ...Date(), displayedComponents: .date)
                            .datePickerStyle(.graphical)
                    }
                    if kind == .range {
                        DatePicker("From", selection: $from, in: ...Date(), displayedComponents: .date)
                        DatePicker("Through", selection: $through, in: ...Date(), displayedComponents: .date)
                    }
                }
                .environment(\.timeZone, zone)
                Section {
                    TextField("Anyone", text: $person)
                        .textInputAutocapitalization(.words)
                        .autocorrectionDisabled()
                } header: {
                    Text("Person")
                } footer: {
                    Text("This looks for mentions of the name in the transcript. Saved speaker labels stay on the recording.")
                }
            }
            .navigationTitle("Search scope")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        apply(AskScopeChoice(dates: dates, person: person))
                        dismiss()
                    }
                }
            }
        }
    }

    private var dates: AskDateChoice {
        switch kind {
        case .allDays: .allDays
        case .today: .today
        case .last7Days: .last7Days
        case .last30Days: .last30Days
        case .day: .day(AskDateChoice.dayName(day, zone: zone))
        case .range: .range(from: AskDateChoice.dayName(from, zone: zone), through: AskDateChoice.dayName(through, zone: zone))
        }
    }

    private static func date(of name: String, zone: TimeZone) -> Date? {
        let parts = name.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12))
    }
}

// MARK: Today

/// Today's Ask entry: a button that opens a new chat on the Ask tab, the most recent chats, and the Starred list.
struct TodayAskEntry: View {
    let privacyRevision: Int
    let openStarred: () -> Void
    /// Opens the imported Limitless history (phase 6a-2), read-only.
    let openHistory: () -> Void
    /// Opens Recaps: its history, entries and schedules (phase 4b-2).
    let openRecaps: () -> Void
    @Environment(KeeperAskService.self) private var service
    @Environment(KeeperNavigation.self) private var navigation
    @Environment(\.scenePhase) private var scenePhase
    @State private var recent: [AskChat] = []
    @State private var loaded: Reload?

    /// How many recent chats Today lists.
    static let recentChats = 3

    private var askButton: some View {
        Button { navigation.openAsk(.newChat) } label: {
            Label("Ask about your recordings", systemImage: "bubble.left.and.text.bubble.right")
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.bordered)
    }

    @ViewBuilder private var shortcuts: some View {
        Button(action: openStarred) {
            Label("Starred", systemImage: "star")
        }
        .buttonStyle(.bordered)
        Button(action: openRecaps) {
            Label(RecapScreenWording.todayButton, systemImage: "sun.horizon")
        }
        .buttonStyle(.bordered)
        TodayHistoryButton(action: openHistory)
    }

    var body: some View {
        let key = Reload(revision: service.revision, privacy: privacyRevision, active: scenePhase == .active)
        VStack(alignment: .leading, spacing: 10) {
            askButton
            // Measure the shortcuts at their ideal widths. A flexible HStack can
            // otherwise "fit" even when each label is just one character wide.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { shortcuts }
                    .fixedSize(horizontal: true, vertical: true)
                VStack(alignment: .leading, spacing: 8) { shortcuts }
                    .fixedSize(horizontal: false, vertical: true)
            }
            if key.active, loaded == key, !recent.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(recent) { chat in
                            Button { navigation.openAsk(.chat(chat.id)) } label: {
                                Label { Text(verbatim: chat.title).lineLimit(1) } icon: { Image(systemName: "clock.arrow.circlepath") }
                                    .font(.caption)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }
            }
        }
        .padding(.vertical, 6)
        // Read in the foreground only, and again after a chat changes.
        .task(id: key) {
            recent = []
            loaded = nil
            guard key.active, let ask = await service.open(),
                  let chats = try? await ask.engine.chats(), !Task.isCancelled else { return }
            recent = Array(chats.prefix(Self.recentChats))
            loaded = key
        }
    }

    private struct Reload: Hashable {
        let revision: Int
        let privacy: Int
        let active: Bool
    }
}

/// Today's Starred list: each star's time and text, or its time only for a recording that is Private now (or
/// whose privacy can't be judged), or its time and that it changed, exactly as `AskStars.list()` returns it.
/// A tap plays from the star.
struct StarredPassagesView: View {
    let privacyRevision: Int
    let onSelect: (String, TimeInterval) -> Void
    @Environment(KeeperAskService.self) private var service
    /// The rows as last read, with the privacy revision they were read under (review round 1 of PR #60, F6).
    @State private var list = AskStarredList()
    @State private var problem: String?

    /// Text only from a read under the current privacy revision; time only otherwise.
    private var rows: [AskStarRow]? { list.shown(revision: privacyRevision) }

    var body: some View {
        List {
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
            }
            if let rows, rows.isEmpty, problem == nil {
                ContentUnavailableView("No Starred Passages", systemImage: "star", description: Text(AskScreenWording.noStars))
            }
            ForEach(rows ?? []) { row in
                Button { onSelect(row.link.recordingID, row.link.offset) } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(row.date, format: .dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute())
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let text = row.text {
                            Text(verbatim: text)
                        }
                        if let note = row.note {
                            Text(note).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityHint("Plays the recording from this passage")
                .swipeActions {
                    Button("Unstar", systemImage: "star.slash", role: .destructive) { Task { await unstar(row) } }
                }
            }
        }
        .navigationTitle("Starred")
        .overlay { if rows == nil, problem == nil { ProgressView() } }
        .refreshable { await load() }
        // Read again after a star changes and as soon as a Private mark is asked for.
        .task(id: Reload(revision: service.revision, privacy: privacyRevision)) { await load() }
    }

    private struct Reload: Hashable {
        let revision: Int
        let privacy: Int
    }

    private func load() async {
        let token = list.beginRead()
        let revision = privacyRevision
        // Only the latest read, never a superseded or cancelled one, says whether the list could be read
        // (review round 2 of PR #60, Gemini K2).
        guard let ask = await service.open() else {
            guard !Task.isCancelled else { return }
            if list.loaded([], token: token, revision: revision) { problem = service.problem }
            return
        }
        do {
            await ask.engine.preparePrivacyIndex()
            guard !Task.isCancelled, list.isCurrent(token) else { return }
            let read = try await ask.stars.list().map(AskStarRow.init)
            // A read the privacy revision moved past is dropped: a later one follows (`task(id:)`).
            guard !Task.isCancelled else { return }
            if list.loaded(read, token: token, revision: revision) { problem = nil }
        } catch {
            // The rows read before stay, with their time only once the revision moves on.
            guard !Task.isCancelled, list.isCurrent(token) else { return }
            problem = "Your starred passages couldn't be read just now."
        }
    }

    private func unstar(_ row: AskStarRow) async {
        guard let ask = await service.open() else { return }
        try? await ask.stars.unstar(recordingID: row.link.recordingID, offset: row.link.offset)
        list.removing(row.link)
        service.changed()
    }
}

// MARK: Recording view

/// Star or unstar a recording's passages, in the recording view. A tap on a passage plays from it.
struct RecordingStarsSection: View {
    let recordingID: String
    let seek: (TimeInterval) -> Void
    /// Moves when this screen saves a transcript of the recording, so its new passages are read.
    let transcriptSaves: Int
    @Environment(KeeperAskService.self) private var service
    @State private var passages: [IndexedPassage] = []
    @State private var starred: Set<TimeInterval> = []
    @State private var problem: String?
    @State private var expanded = false

    var body: some View {
        Section {
            DisclosureGroup(isExpanded: $expanded) {
                if passages.isEmpty, problem == nil {
                    Text("No passages yet. They appear once this recording is transcribed and indexed.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                ForEach(passages, id: \.ordinal) { passage in
                    HStack(alignment: .top, spacing: 8) {
                        Button { seek(passage.startOffset) } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(passage.date, style: .time).font(.caption).foregroundStyle(.secondary)
                                Text(verbatim: passage.text).lineLimit(3)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                        Button { Task { await toggle(passage) } } label: {
                            Image(systemName: starred.contains(passage.startOffset) ? "star.fill" : "star")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(starred.contains(passage.startOffset) ? "Unstar this passage" : "Star this passage")
                    }
                }
            } label: {
                LabeledContent("Star passages", value: starred.isEmpty ? "" : "\(starred.count) starred")
            }
            if let problem {
                Text(problem).font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            Text("Stars")
        } footer: {
            Text(AskScreenWording.starsFooter)
        }
        // Read again after a star changes, after a transcript is saved here, and each time the list is opened
        // (a transcript saved elsewhere meanwhile; review round 1 of PR #60, Gemini G4).
        .task(id: Reload(recordingID: recordingID, revision: service.revision, transcriptSaves: transcriptSaves,
                         expanded: expanded)) { await load() }
    }

    private struct Reload: Hashable {
        let recordingID: String
        let revision: Int
        let transcriptSaves: Int
        let expanded: Bool
    }

    private func load() async {
        guard let ask = await service.open() else {
            problem = service.problem
            return
        }
        do {
            passages = try await ask.passages(ofRecording: recordingID)
            let stars = try await ask.engine.history.stars()
            starred = Set(stars.filter { $0.recordingID == recordingID }.map(\.offset))
            problem = nil
        } catch {
            problem = "This recording's passages couldn't be read just now."
        }
    }

    private func toggle(_ passage: IndexedPassage) async {
        guard let ask = await service.open() else { return }
        do {
            // Acts on the stored star, never on the icon as drawn (review round 1 of PR #60, F7).
            try await ask.stars.toggle(passage)
            service.changed()
        } catch {
            problem = "The star couldn't be saved. Try again."
        }
    }
}
