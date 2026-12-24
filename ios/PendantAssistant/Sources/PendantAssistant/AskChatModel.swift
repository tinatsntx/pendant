import Foundation
import PendantModels

// Phase 3b-2 of the parity plan (docs/keeper-ai-design.md §2.3, §15): what the Ask screens show, kept out of
// SwiftUI so Linux CI tests it. `AskChatState` turns the engine's events (`AskEvent`) into the turns a chat
// shows; `AskChatSession` drives `AskEngine` for one chat screen (ask, Stop, Retry). The app's views only
// draw this state. Nothing here copies, shares or sends text anywhere.

/// Keeper's own wording for the Ask screens, beyond the engine's (`AskWording`).
public enum AskChatWording {
    public static let searching = "Searching your recordings…"
    public static let writing = "Writing on this iPhone…"
    public static let stopped = "Stopped. The answer so far is kept."
    public static let unanswered = "This question wasn't answered. Retry to ask it again."
    public static let noModelChip = "No model here"
    public static let starChanged = "Changed since you starred it"
    public static let emptyChat = "Ask about your recordings. Answers are written on this iPhone and cite the passages they come from."
    /// Phase 6a-4: how Ask uses imported Limitless history, shown with the chats list.
    public static let historyNote = "Ask also searches Limitless history you imported, on this iPhone only, and labels what it quotes. It leaves out Limitless history from days marked Private and from pauses. Ask chats, including quotes from it, are kept in your iCloud device backup."
    public static let historyUnreadable = "Your Ask history couldn't be read just now."
    /// Retry couldn't read the stored question, so nothing was asked.
    public static let retryUnreadable = "Your Ask history couldn't be read just now, so this question wasn't asked again. Try again."
    public static let stillAnswering = "Still answering. The answer shows here when it's ready."
    public static let dictationStopped = "Dictation stopped. Type or try the mic again."
}

/// Answer text as it streams in: complete citation markers read "[n]", and a marker still being written is
/// held back, so the owner never sees half a marker. The stored answer replaces it with checked citations.
public enum AskStreamingText {
    public static func display(_ raw: String) -> String {
        var text = ""
        var cursor = raw.startIndex
        for marker in AskCitations.markers(in: raw) {
            text += raw[cursor..<marker.range.lowerBound]
            text += "[\(marker.number)]"
            cursor = marker.range.upperBound
        }
        var rest = String(raw[cursor...])
        // A "[" with no "]" after it may be a marker still arriving.
        if let open = rest.lastIndex(of: "["), !rest[open...].contains("]") {
            rest = String(rest[..<open])
        }
        return text + rest
    }
}

/// One question and its answer as a chat shows it.
public struct AskTurnDisplay: Sendable, Equatable, Identifiable {
    public enum Phase: Sendable, Equatable {
        /// Asked; Keeper is searching (no model has started).
        case searching
        /// The model is writing; `text` grows as it streams.
        case writing
        case complete
        /// The owner tapped Stop: `text` holds what was shown until then.
        case stopped
        /// An inline error, with Retry.
        case failed(String)
        /// Being answered by a run this screen didn't start (the chat was opened again meanwhile): no Retry,
        /// and the stored answer replaces it when the run ends (review round 1 of PR #60, F1).
        case stillAnswering
    }

    public var id: String
    public var chatID: String
    public var question: String
    public var scope: AskScope
    /// The words retrieval searched for, when they differ from the question (a template).
    public var searchText: String?
    public var phase: Phase
    /// The answer as shown: streaming text while the model writes, else the stored answer.
    public var text: String
    /// The text as the model wrote it so far, markers included (streaming only).
    public var streamed: String
    public var kind: AskAnswerKind?
    /// Checked citations, each opening its passage's audio.
    public var citations: [AskCitation]
    /// Lines under the answer, in Keeper's wording. "Not grounded" is `notGrounded`, not one of these.
    public var notices: [AskNotice]
    /// The model wrote an answer with no citation Keeper could check: "Not grounded in your recordings".
    public var notGrounded: Bool
    /// Passages offered instead of an answer (no model, or phrase search), each playable.
    public var results: [AskSearchResult]
    /// Why no model could answer, when none could.
    public var noModelReason: String?
    public var destination: AskDestination?
    /// Why this turn is not in the Ask history; nil when it is.
    public var notSaved: String?

    public init(id: String, chatID: String, question: String, scope: AskScope, searchText: String? = nil,
                phase: Phase = .searching) {
        self.id = id
        self.chatID = chatID
        self.question = question
        self.scope = scope
        self.searchText = searchText
        self.phase = phase
        self.text = ""
        self.streamed = ""
        self.kind = nil
        self.citations = []
        self.notices = []
        self.notGrounded = false
        self.results = []
        self.noModelReason = nil
        self.destination = nil
        self.notSaved = nil
    }

    /// A turn as stored: answered, being answered now (`answering`), or asked and never answered (Keeper was
    /// closed meanwhile).
    public init(_ turn: AskTurn, answering: Bool = false) {
        self.init(id: turn.id, chatID: turn.chatID, question: turn.question, scope: turn.scope, searchText: turn.searchText)
        if let answer = turn.answer {
            show(answer)
        } else {
            phase = answering ? .stillAnswering : .failed(AskChatWording.unanswered)
        }
    }

    /// Shows a finished answer, replacing whatever was shown before (Retry replaces the answer).
    public mutating func show(_ answer: AskAnswer) {
        switch answer.state {
        case .complete: phase = .complete
        case .stopped: phase = .stopped
        case .failed(let message): phase = .failed(message)
        }
        text = answer.text
        streamed = ""
        kind = answer.kind
        citations = answer.citations
        notGrounded = answer.notices.contains(.notGrounded)
        notices = answer.notices.filter { $0 != .notGrounded }
        results = answer.results
        if case .noModel(let reason) = answer.kind { noModelReason = reason } else { noModelReason = nil }
        destination = answer.destination
    }

    /// Clears the answer for a new run of the same question.
    mutating func reset() {
        let kept = (id, chatID, question, scope, searchText)
        self = AskTurnDisplay(id: kept.0, chatID: kept.1, question: kept.2, scope: kept.3, searchText: kept.4)
    }

    public var isRunning: Bool { phase == .searching || phase == .writing }
    /// Stop is offered while the turn runs.
    public var canStop: Bool { isRunning }
    /// Retry is offered on a stopped, failed or not-saved turn.
    public var canRetry: Bool {
        guard !isRunning else { return false }
        if notSaved != nil { return true }
        switch phase {
        case .stopped, .failed: return true
        default: return false
        }
    }

    /// The inline error under the question, when it failed.
    public var inlineError: String? {
        if case .failed(let message) = phase { return message }
        return nil
    }

    /// Where tapping citation `number` plays from: its passage's start, as `Destination.passage(recordingID:offset:)`.
    /// Nil for a citation of imported Limitless history, which plays nothing (`sourceLink(forCitation:)` opens it).
    public func link(forCitation number: Int) -> PassageLink? {
        sourceLink(forCitation: number)?.passage
    }

    /// Where tapping citation `number` goes: its recording's passage, or the imported entry at the cited segment.
    public func sourceLink(forCitation number: Int) -> AskSourceLink? {
        citations.first { $0.number == number }?.sourceLink
    }

    /// What the turn shows under its answer; the chat screen draws exactly this.
    public var content: AskTurnContent { AskTurnContent(self) }
}

/// What one turn shows under its answer, in order: the "Not grounded" warning, the notices, the citations and
/// the passages offered instead of an answer, each with the passage its tap plays. `AskTurnView` draws exactly
/// this, so what it shows and where a tap goes are tested here (review round 1 of PR #60, Mac verify V1–V3).
///
/// Since phase 6a-4 a row can be imported Limitless history: its link opens the imported entry at its segment, never a
/// recording, and its `sourceLabel` says "Limitless history" so the screen labels it.
public struct AskTurnContent: Sendable, Equatable {
    /// A citation and where its tap goes (`AskTurnDisplay.sourceLink(forCitation:)`).
    public struct Citation: Sendable, Equatable, Hashable {
        public var citation: AskCitation
        public var link: AskSourceLink
        /// "Limitless history" for an imported citation; nil for a recording.
        public var sourceLabel: String? { link.sourceLabel }
    }

    /// A passage offered instead of an answer, and where its tap goes.
    public struct Result: Sendable, Equatable, Hashable {
        public var result: AskSearchResult
        public var link: AskSourceLink
        /// "Limitless history" for an imported segment; nil for a recording.
        public var sourceLabel: String? { link.sourceLabel }
    }

    /// "Not grounded in your recordings", when the answer cites nothing Keeper could check.
    public var notGrounded: String?
    public var notices: [AskNotice]
    public var citations: [Citation]
    public var results: [Result]

    public init(_ turn: AskTurnDisplay) {
        notGrounded = turn.notGrounded ? AskWording.notGrounded : nil
        notices = turn.notices
        citations = turn.citations.compactMap { citation in
            citation.sourceLink.map { Citation(citation: citation, link: $0) }
        }
        results = turn.results.compactMap { result in result.sourceLink.map { Result(result: result, link: $0) } }
    }
}

/// A page in the Ask tab's navigation stack.
public enum AskRoute: Hashable, Sendable {
    case newChat(UUID)
    case chat(String)
    /// `Destination.passage(recordingID:offset:)`, through the same recording view as Today and Search.
    case passage(recordingID: String, offset: TimeInterval)
    /// An imported Limitless history entry at a cited segment (phase 6a-4), through the history's own entry page.
    case history(AskHistoryLink)

    /// The recording opened at `link`'s passage: every play button in Ask goes here.
    public static func playing(_ link: PassageLink) -> AskRoute {
        .passage(recordingID: link.recordingID, offset: link.offset)
    }

    /// Where a citation or offered passage opens: its recording's passage, or the imported entry at its segment.
    public static func opening(_ link: AskSourceLink) -> AskRoute {
        switch link {
        case .recording(let passage): playing(passage)
        case .history(let history): .history(history)
        }
    }
}

/// One chat as its screen shows it. Pure: `apply` takes the engine's events in order.
public struct AskChatState: Sendable, Equatable {
    /// The chat's ID once its first question is stored; nil for a new chat.
    public var chatID: String?
    public var turns: [AskTurnDisplay] = []
    /// The destination chip's source: the model that answers here, or why none can. Nil until read.
    public var model: AskModelStatus?
    /// The scope the next typed question uses (the scope controls).
    public var scope: AskScope = AskScope()
    /// Why the chat's history could not be read.
    public var problem: String?
    /// A stored chat takes questions only once its history has been read, so a question sent meanwhile can't
    /// hide the turns before it (review round 1 of PR #60, F5). A new chat is ready at once.
    public internal(set) var ready: Bool
    /// The turn being asked now, by ID; a placeholder ID until the engine has stored it.
    public private(set) var runningID: String?
    /// The running turn's ID while it is still a placeholder, before the engine reports it asked.
    private var placeholderID: String?
    /// A run is open: from its question until its events have ended and the session has filed what it stored.
    /// Its turn can show as answered before then (an answer that couldn't be saved, while the session checks
    /// whether the question was), and no question is taken until it closes, so the run's cleanup never touches
    /// the next one (review round 2 of PR #60, H2).
    public private(set) var runOpen = false

    public init(chatID: String? = nil) {
        self.chatID = chatID
        self.ready = chatID == nil
    }

    public var isRunning: Bool { runningID != nil }
    /// An empty chat shows the starter chips and the "Summarize…" templates.
    public var showsStarters: Bool { ready && turns.isEmpty && !runOpen }
    /// Whether a question can be sent now.
    public var acceptsQuestions: Bool { ready && !runOpen }

    /// The destination chip, always shown: "On device · <model name>". Gate 3c is off, so it never names
    /// anywhere off this iPhone.
    public var chip: String {
        switch model {
        case .ready(let destination)?: destination.chip
        case .unavailable?: "On device · \(AskChatWording.noModelChip)"
        case nil: "On device"
        }
    }

    public func turn(_ id: String) -> AskTurnDisplay? { turns.first { $0.id == id } }

    /// A stored chat, as read from the history. Unanswered turns in `answering` are being answered now.
    public mutating func load(_ stored: [AskTurn], answering: Set<String> = []) {
        turns = stored.map { AskTurnDisplay($0, answering: answering.contains($0.id)) }
        if let first = stored.first { chatID = first.chatID }
        problem = nil
    }

    /// A turn as stored now, in place of what was shown (a run elsewhere stored its answer).
    public mutating func refresh(_ stored: AskTurn) {
        guard stored.id != runningID, let index = turns.firstIndex(where: { $0.id == stored.id }) else { return }
        turns[index] = AskTurnDisplay(stored)
    }

    /// A question was sent: it shows at once, before the engine stores it.
    public mutating func began(placeholder id: String, question: String, scope: AskScope, searchText: String? = nil) {
        turns.append(AskTurnDisplay(id: id, chatID: chatID ?? "", question: question, scope: scope, searchText: searchText))
        runningID = id
        placeholderID = id
        runOpen = true
    }

    /// Retry: the turn shows as asked again, its old answer gone until the new one arrives. `replaced` says the
    /// engine will report it under a new ID (a question the history never stored, asked again).
    public mutating func retrying(_ id: String, replaced: Bool = false) {
        guard let index = turns.firstIndex(where: { $0.id == id }) else { return }
        turns[index].reset()
        runningID = id
        placeholderID = replaced ? id : nil
        runOpen = true
    }

    /// Retry couldn't read the stored question: the turn shows as it was before Retry, with why, and Retry; no
    /// run started, and the chat takes questions again (codex review of ce95b76, Z3).
    public mutating func retryUnread(_ original: AskTurnDisplay) {
        if let index = turns.firstIndex(where: { $0.id == original.id }) {
            turns[index] = original
            turns[index].phase = .failed(AskChatWording.retryUnreadable)
        }
        runningID = nil
        placeholderID = nil
        runOpen = false
    }

    public mutating func apply(_ event: AskEvent) {
        switch event {
        case .asked(let turn):
            let shown = AskTurnDisplay(id: turn.id, chatID: turn.chatID, question: turn.question, scope: turn.scope,
                                       searchText: turn.searchText)
            if let running = runningID, let index = turns.firstIndex(where: { $0.id == running }) {
                turns[index] = shown
            } else if let index = turns.firstIndex(where: { $0.id == turn.id }) {
                turns[index] = shown
            } else {
                turns.append(shown)
            }
            runningID = turn.id
            placeholderID = nil
        case .answering(let destination):
            model = .ready(destination)
            update { $0.phase = .writing; $0.destination = destination }
        case .text(let text):
            update {
                $0.phase = .writing
                $0.streamed += text
                $0.text = AskStreamingText.display($0.streamed)
            }
        case .answered(let turn):
            finish(turn, notSaved: nil)
        case .notSaved(let turn, let reason):
            finish(turn, notSaved: reason)
        }
    }

    /// The run's events ended. A run that asked nothing (an empty question) leaves its placeholder, which is
    /// removed; a turn left running (a Retry of a question no longer stored) shows as unanswered, with Retry.
    public mutating func ended() {
        runOpen = false
        guard let running = runningID else { return }
        runningID = nil
        guard let index = turns.firstIndex(where: { $0.id == running }), turns[index].isRunning else { return }
        if running == placeholderID {
            turns.remove(at: index)
        } else {
            turns[index].phase = .failed(AskChatWording.unanswered)
        }
        placeholderID = nil
    }

    private mutating func finish(_ turn: AskTurn, notSaved: String?) {
        let index = turns.firstIndex(where: { $0.id == turn.id })
            ?? runningID.flatMap { running in turns.firstIndex(where: { $0.id == running }) }
        var shown = AskTurnDisplay(id: turn.id, chatID: turn.chatID, question: turn.question, scope: turn.scope,
                                   searchText: turn.searchText)
        if let answer = turn.answer { shown.show(answer) } else { shown.phase = .failed(AskChatWording.unanswered) }
        shown.notSaved = notSaved
        // No model could answer after all: the chip says so too (review round 1 of PR #60, Gemini G7).
        if case .noModel(let reason)? = turn.answer?.kind { model = .unavailable(reason) }
        if let index { turns[index] = shown } else { turns.append(shown) }
        runningID = nil
        placeholderID = nil
    }

    private mutating func update(_ change: (inout AskTurnDisplay) -> Void) {
        guard let running = runningID, let index = turns.firstIndex(where: { $0.id == running }) else { return }
        change(&turns[index])
    }
}

/// One chat screen's link to Ask: it asks typed questions, starter chips and templates through the same
/// engine path, streams the answer into `state`, and offers Stop and Retry. One question runs at a time.
@MainActor
public final class AskChatSession {
    public private(set) var state: AskChatState {
        didSet { if state != oldValue { onChange?(state) } }
    }
    /// Called on the main actor after every change of `state`.
    public var onChange: (@MainActor (AskChatState) -> Void)?
    /// Called with a chat's ID once a question in it is asked (`AskChatSessions` finds the session by it).
    var onChatAsked: (@MainActor (String) -> Void)?
    /// Called when a run's question is asked and when the run ends, whether or not a screen shows it.
    var onRunActivity: (@MainActor () -> Void)?
    public let engine: AskEngine
    /// The chat the history holds: new questions are asked in it. Nil until one is stored.
    public private(set) var storedChatID: String?
    private var run: AskRun?
    private var task: Task<Void, Never>?
    private var placeholders = 0
    /// Stop tapped before the run existed (Retry still reading the question): applied as the run starts, before
    /// any model request (review round 1 of PR #60, F4).
    private var stopRequested = false

    public init(engine: AskEngine, chatID: String? = nil) {
        self.engine = engine
        self.state = AskChatState(chatID: chatID)
        self.storedChatID = chatID
    }

    /// Reads the destination chip's model and, for a stored chat, its turns; then the chat takes questions. A
    /// turn another run is answering shows as still answering until that run stores its answer.
    public func load() async {
        state.model = await engine.destination()
        defer { state.ready = true }
        guard let chatID = storedChatID, !state.runOpen else { return }
        // Read before the turns: a run that ends meanwhile has stored its answer by the time they are read.
        let answering = engine.running.snapshot
        do {
            let stored = try await engine.turns(inChat: chatID)
            // A question asked meanwhile (a screen opened again on a chat already shown) keeps what is shown.
            guard !state.runOpen else { return }
            let elsewhere = Set(stored.filter { $0.answer == nil && answering.contains($0.id) }.map(\.id))
            state.load(stored, answering: elsewhere)
            for id in elsewhere { follow(id) }
        } catch {
            state.problem = AskChatWording.historyUnreadable
        }
    }

    /// Shows `turnID`'s stored answer once the run answering it ends.
    private func follow(_ turnID: String) {
        let engine = self.engine
        Task { [weak self] in
            await engine.running.finished(turnID)
            guard let stored = try? await engine.history.turn(turnID) else { return }
            self?.state.refresh(stored)
        }
    }

    public func setScope(_ scope: AskScope) { state.scope = scope }

    /// Asks a typed (or dictated) question with the scope controls' scope. False when it is empty or a
    /// question is running.
    @discardableResult
    public func ask(_ question: String) -> Bool {
        let text = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, state.acceptsQuestions else { return false }
        let scope = state.scope
        state.began(placeholder: nextPlaceholder(), question: text, scope: scope)
        start(engine.ask(text, scope: scope, chatID: storedChatID))
        return true
    }

    /// Asks a starter chip or a "Summarize…" template through the same engine path as a typed question:
    /// with its own default scope, or the scope controls' when the owner set one.
    @discardableResult
    public func ask(_ prompt: AskPrompt) -> Bool {
        guard state.acceptsQuestions else { return false }
        let scope = state.scope == AskScope() ? prompt.scope : state.scope
        state.began(placeholder: nextPlaceholder(), question: prompt.question, scope: scope, searchText: prompt.searchText)
        start(engine.ask(prompt, scope: scope, chatID: storedChatID))
        return true
    }

    /// Stop: cancels the model; the text shown so far is kept, marked stopped. Before the run exists (Retry
    /// still reading the question), Stop is kept and applied as it starts.
    public func stop() {
        if let run {
            run.stop()
        } else if state.isRunning {
            stopRequested = true
        }
    }

    /// Retry on a stopped, failed or not-saved turn: the same stored question with the same scope, its answer
    /// replaced. A question the history never stored is asked again as a new question with the same words,
    /// search words and scope.
    public func retry(_ id: String) {
        guard state.acceptsQuestions, let turn = state.turn(id), turn.canRetry else { return }
        stopRequested = false
        state.retrying(id)
        let engine = self.engine
        task = Task { [weak self] in
            // A read that fails is not "never stored": asking again as new would store the question twice
            // (codex review of ce95b76, Z3). The turn stays as it was, says why, and offers Retry; nothing runs.
            let stored: Bool
            do {
                stored = try await engine.history.turn(id) != nil
            } catch {
                guard let self else { return }
                self.stopRequested = false
                self.state.retryUnread(turn)
                return
            }
            guard let self else { return }
            let run: AskRun
            if stored {
                run = engine.retry(id)
            } else {
                self.state.retrying(id, replaced: true)
                let again = AskPrompt(id: "retry", kind: .starter, title: turn.question, question: turn.question,
                                      searchText: turn.searchText ?? turn.question, scope: turn.scope)
                run = engine.ask(again, scope: turn.scope, chatID: self.storedChatID)
            }
            self.attach(run)
            await self.drive(run)
        }
    }

    /// Waits until the running question, if any, has finished (tests and the screen's teardown).
    public func idle() async {
        await task?.value
    }

    private func nextPlaceholder() -> String {
        placeholders += 1
        return "pending-\(placeholders)"
    }

    private func start(_ run: AskRun) {
        stopRequested = false
        // Held at once, so Stop right after asking reaches the run before the model is asked.
        attach(run)
        task = Task { [weak self] in await self?.drive(run) }
    }

    private func attach(_ run: AskRun) {
        self.run = run
        if stopRequested { run.stop() }
    }

    private func drive(_ run: AskRun) async {
        for await event in run.events {
            state.apply(event)
            switch event {
            case .asked(let turn):
                onChatAsked?(turn.chatID)
                onRunActivity?()
            case .answered(let turn):
                storedChatID = turn.chatID
                state.chatID = turn.chatID
            case .notSaved(let turn, _):
                // The question may be stored even when its answer is not.
                if (try? await engine.history.turn(turn.id)) != nil {
                    storedChatID = turn.chatID
                    state.chatID = turn.chatID
                }
            default:
                break
            }
        }
        _ = await run.finished()
        // The question's chat is filed above, before the session takes the next question (H2).
        state.ended()
        if self.run === run {
            self.run = nil
            stopRequested = false
        }
        onRunActivity?()
    }
}

/// One live session per chat for the app's run (review round 1 of PR #60, F1): a chat opened again while its
/// answer is written shows that run, streaming, with Stop, rather than a second screen that could start a
/// competing run of the same question.
@MainActor
public final class AskChatSessions {
    public let engine: AskEngine
    private var sessions: [String: AskChatSession] = [:]
    /// Called when any session's question is asked and when its run ends, so the chats list and Today's recent
    /// chats show a chat left while its answer is written (review round 1 of PR #60, Gemini G3).
    public var onActivity: (@MainActor () -> Void)?

    public init(engine: AskEngine) {
        self.engine = engine
    }

    /// The live session of `chatID`, or a new one; a new chat (nil) always gets a new session, found by its
    /// chat's ID from its first question on.
    public func session(chatID: String?) -> AskChatSession {
        if let chatID, let live = sessions[chatID] { return live }
        let session = AskChatSession(engine: engine, chatID: chatID)
        if let chatID { sessions[chatID] = session }
        session.onChatAsked = { [weak self, weak session] id in
            guard let self, let session, self.sessions[id] == nil else { return }
            self.sessions[id] = session
        }
        session.onRunActivity = { [weak self] in self?.onActivity?() }
        return session
    }

    /// A deleted chat: its run is stopped and its session dropped.
    public func forget(_ chatID: String) {
        sessions.removeValue(forKey: chatID)?.stop()
    }
}

/// The date half of the scope controls: all days, a preset, one day, or a range of days, as `yyyy-MM-dd` day
/// names in the transcript store's zone.
public enum AskDateChoice: Sendable, Equatable, Hashable {
    case allDays
    case today
    case last7Days
    case last30Days
    case day(String)
    case range(from: String, through: String)

    public var dateScope: DateScope {
        switch self {
        case .allDays: .allDays
        case .today: .today
        case .last7Days: .last7Days
        case .last30Days: .last30Days
        case .day(let day): .custom(from: day, through: day)
        case .range(let from, let through): .custom(from: min(from, through), through: max(from, through))
        }
    }

    public init(_ scope: DateScope) {
        switch scope {
        case .allDays: self = .allDays
        case .today: self = .today
        case .last7Days: self = .last7Days
        case .last30Days: self = .last30Days
        case .custom(let from, let through): self = from == through ? .day(from) : .range(from: from, through: through)
        }
    }

    public var label: String {
        switch self {
        case .allDays: "All days"
        case .today: "Today"
        case .last7Days: "Last 7 days"
        case .last30Days: "Last 30 days"
        case .day(let day): day
        case .range(let from, let through): "\(min(from, through)) to \(max(from, through))"
        }
    }

    /// The store's day name for an instant, in `zone`.
    public static func dayName(_ date: Date, zone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        func padded(_ value: Int?, _ width: Int) -> String {
            let digits = String(value ?? 0)
            return String(repeating: "0", count: max(0, width - digits.count)) + digits
        }
        return "\(padded(parts.year, 4))-\(padded(parts.month, 2))-\(padded(parts.day, 2))"
    }
}

/// The scope controls: a date choice and a person ("named in the text"; Keeper has no speaker labels).
public struct AskScopeChoice: Sendable, Equatable, Hashable {
    public var dates: AskDateChoice
    /// The name typed in the person field; blank means anyone.
    public var person: String

    public init(dates: AskDateChoice = .allDays, person: String = "") {
        self.dates = dates
        self.person = person
    }

    public init(_ scope: AskScope) {
        self.init(dates: AskDateChoice(scope.dates), person: scope.person ?? "")
    }

    /// The engine's request scope.
    public var scope: AskScope {
        let name = person.trimmingCharacters(in: .whitespacesAndNewlines)
        return AskScope(dates: dates.dateScope, person: name.isEmpty ? nil : name)
    }

    /// A short label, such as "Last 7 days · named Maria".
    public var label: String {
        guard let name = scope.person else { return dates.label }
        return "\(dates.label) · named \(name)"
    }
}

/// One row of the Starred list on Today, exactly as `AskStars.list()` judged it: the passage's text when it
/// may be shown, else its time only, or its time and that it changed.
public struct AskStarRow: Sendable, Equatable, Identifiable {
    public var link: PassageLink
    /// When the passage was spoken.
    public var date: Date
    /// The passage's text; nil for a star on a recording that is Private now, or whose privacy can't be judged.
    public var text: String?
    /// The passage is no longer as starred.
    public var changed: Bool

    public init(_ listing: StarListing) {
        link = listing.link
        date = listing.star.date
        switch listing.content {
        case .text(let text):
            self.text = text
            changed = false
        case .privateTimeOnly:
            text = nil
            changed = false
        case .changed:
            text = nil
            changed = true
        }
    }

    public var id: PassageLink { link }
    /// The line under the time: "changed" for a changed passage, nothing for a Private one.
    public var note: String? { changed ? AskChatWording.starChanged : nil }

    /// The row with its time only, as a star on a Private recording shows: no text and no "Changed" note
    /// (review round 2 of PR #60, Gemini K1).
    public var timeOnly: AskStarRow {
        var row = self
        row.text = nil
        row.changed = false
        return row
    }
}

/// Today's Starred list as last read (review round 1 of PR #60, F6): each read is tagged with the privacy
/// revision it was made under, and text shows only while that is still the current revision; otherwise every
/// row shows its time only until a read under the current revision succeeds. A read that a later one
/// superseded is dropped.
public struct AskStarredList: Sendable, Equatable {
    public private(set) var rows: [AskStarRow]?
    /// The privacy revision the rows were read under.
    public private(set) var readRevision: Int?
    private var reads = 0

    public init() {}

    /// The rows as they may be shown under privacy revision `current`; nil before the first read.
    public func shown(revision current: Int) -> [AskStarRow]? {
        guard let rows else { return nil }
        return readRevision == current ? rows : rows.map(\.timeOnly)
    }

    /// A read starts: its token, to hand back with its rows.
    public mutating func beginRead() -> Int {
        reads += 1
        return reads
    }

    /// Whether read `token` is still the latest one: only it may say the list couldn't be read (Gemini K2).
    public func isCurrent(_ token: Int) -> Bool { token == reads }

    /// Rows read under privacy revision `revision` by read `token`. False, and dropped, when a later read began.
    @discardableResult
    public mutating func loaded(_ rows: [AskStarRow], token: Int, revision: Int) -> Bool {
        guard token == reads else { return false }
        self.rows = rows
        readRevision = revision
        return true
    }

    /// A star removed from the list.
    public mutating func removing(_ link: PassageLink) {
        rows?.removeAll { $0.link == link }
    }
}

/// Whether the Ask field's mic can dictate, on this iPhone only. Speech is recognized on device
/// (`requiresOnDeviceRecognition`); when that isn't possible for the language the mic is off and says why.
public enum AskDictationAvailability: Sendable, Equatable {
    public enum Permission: Sendable, Equatable {
        case notAsked, allowed, denied, restricted
    }

    case ready
    case unavailable(String)

    public static func decide(speech: Permission, microphone: Permission, recognizerExists: Bool, onDevice: Bool,
                              language: String) -> AskDictationAvailability {
        switch speech {
        case .denied: return .unavailable("Speech recognition is off for Keeper. Turn it on in Settings to dictate.")
        case .restricted: return .unavailable("Speech recognition is restricted on this iPhone.")
        case .notAsked, .allowed: break
        }
        switch microphone {
        case .denied: return .unavailable("Microphone access is off for Keeper. Turn it on in Settings to dictate.")
        case .restricted: return .unavailable("The microphone is restricted on this iPhone.")
        case .notAsked, .allowed: break
        }
        guard recognizerExists, onDevice else {
            return .unavailable("Dictation on this iPhone isn't available for \(language), so the mic is off. Type your question instead.")
        }
        return .ready
    }

    public var isReady: Bool { self == .ready }
    public var reason: String? {
        if case .unavailable(let reason) = self { return reason }
        return nil
    }
}

/// The app's scene, as SwiftUI's `ScenePhase` reports it, for `AskDictationState.shouldCancel(for:)`.
public enum AskScenePhase: Sendable, Equatable {
    case active, inactive, background
}

/// Which dictation the mic's callbacks belong to (review round 1 of PR #60, F2 and F3). Every tap on the mic
/// and every cancel moves the generation; a start still waiting on a permission prompt, and a late result from
/// an earlier dictation, no longer belong to the current one and are ignored.
public struct AskDictationState: Sendable, Equatable {
    public enum Delivery: Sendable, Equatable {
        case ignore
        /// The words heard so far.
        case text(String)
        /// The dictation ended: its last words, if any, and why it stopped early, if it did.
        case end(text: String?, problem: String?)
    }

    public private(set) var generation = 0
    public private(set) var listening = false
    /// A start is waiting (on a permission prompt, or for the audio).
    public private(set) var starting = false

    public init() {}

    /// A tap on the mic: the token the start must still hold after each wait.
    public mutating func beginStart() -> Int {
        generation += 1
        starting = true
        listening = false
        return generation
    }

    public func isCurrent(_ token: Int) -> Bool { token == generation }

    /// The audio opened for `token`: true only if nothing superseded the start meanwhile.
    public mutating func started(_ token: Int) -> Bool {
        guard token == generation, starting else { return false }
        starting = false
        listening = true
        return true
    }

    /// The start for `token` gave up.
    public mutating func startFailed(_ token: Int) {
        guard token == generation else { return }
        starting = false
    }

    /// Whether the app's scene moving to `phase` cancels dictation (review round 2 of PR #60, H1). Going to the
    /// background (or locking) always does. An interruption (the scene inactive: Control Center, a call) stops
    /// an open mic, but never a start waiting on the permission alerts: those alerts make the scene inactive
    /// themselves, and cancelling there would drop the owner's first tap.
    public func shouldCancel(for phase: AskScenePhase) -> Bool {
        switch phase {
        case .active: false
        case .inactive: listening
        case .background: true
        }
    }

    /// Stop listening: the words already heard still arrive.
    public mutating func finish() {
        listening = false
    }

    /// Cancel: nothing from the current dictation, or a start still waiting, is used any more.
    public mutating func cancel() {
        generation += 1
        starting = false
        listening = false
    }

    /// A result from dictation `token`.
    public mutating func received(_ token: Int, text: String?, isFinal: Bool, failed: Bool) -> Delivery {
        guard token == generation, !starting else { return .ignore }
        let words = text.flatMap { $0.isEmpty ? nil : $0 }
        guard isFinal || failed else { return words.map(Delivery.text) ?? .ignore }
        let problem = failed && listening ? AskChatWording.dictationStopped : nil
        // Nothing after the end belongs to any dictation.
        generation += 1
        listening = false
        return .end(text: words, problem: problem)
    }
}
