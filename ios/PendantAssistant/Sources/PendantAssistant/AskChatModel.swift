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
    public static let historyUnreadable = "Your Ask history couldn't be read just now."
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

    /// A turn as stored: answered, or asked and never answered (Keeper was closed meanwhile).
    public init(_ turn: AskTurn) {
        self.init(id: turn.id, chatID: turn.chatID, question: turn.question, scope: turn.scope, searchText: turn.searchText)
        if let answer = turn.answer {
            show(answer)
        } else {
            phase = .failed(AskChatWording.unanswered)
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
    public func link(forCitation number: Int) -> PassageLink? {
        citations.first { $0.number == number }?.link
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
    /// The turn being asked now, by ID; a placeholder ID until the engine has stored it.
    public private(set) var runningID: String?
    /// The running turn's ID while it is still a placeholder, before the engine reports it asked.
    private var placeholderID: String?

    public init(chatID: String? = nil) {
        self.chatID = chatID
    }

    public var isRunning: Bool { runningID != nil }
    /// An empty chat shows the starter chips and the "Summarize…" templates.
    public var showsStarters: Bool { turns.isEmpty && !isRunning }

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

    /// A stored chat, as read from the history.
    public mutating func load(_ stored: [AskTurn]) {
        turns = stored.map(AskTurnDisplay.init)
        if let first = stored.first { chatID = first.chatID }
        problem = nil
    }

    /// A question was sent: it shows at once, before the engine stores it.
    public mutating func began(placeholder id: String, question: String, scope: AskScope, searchText: String? = nil) {
        turns.append(AskTurnDisplay(id: id, chatID: chatID ?? "", question: question, scope: scope, searchText: searchText))
        runningID = id
        placeholderID = id
    }

    /// Retry: the turn shows as asked again, its old answer gone until the new one arrives. `replaced` says the
    /// engine will report it under a new ID (a question the history never stored, asked again).
    public mutating func retrying(_ id: String, replaced: Bool = false) {
        guard let index = turns.firstIndex(where: { $0.id == id }) else { return }
        turns[index].reset()
        runningID = id
        placeholderID = replaced ? id : nil
    }

    public mutating func apply(_ event: AskEvent) {
        switch event {
        case .asked(let turn):
            var shown = AskTurnDisplay(id: turn.id, chatID: turn.chatID, question: turn.question, scope: turn.scope,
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
    public let engine: AskEngine
    /// The chat the history holds: new questions are asked in it. Nil until one is stored.
    public private(set) var storedChatID: String?
    private var run: AskRun?
    private var task: Task<Void, Never>?
    private var placeholders = 0

    public init(engine: AskEngine, chatID: String? = nil) {
        self.engine = engine
        self.state = AskChatState(chatID: chatID)
        self.storedChatID = chatID
    }

    /// Reads the destination chip's model and, for a stored chat, its turns.
    public func load() async {
        state.model = await engine.destination()
        guard let chatID = storedChatID, !state.isRunning else { return }
        do {
            state.load(try await engine.turns(inChat: chatID))
        } catch {
            state.problem = AskChatWording.historyUnreadable
        }
    }

    public func setScope(_ scope: AskScope) { state.scope = scope }

    /// Asks a typed (or dictated) question with the scope controls' scope. False when it is empty or a
    /// question is running.
    @discardableResult
    public func ask(_ question: String) -> Bool {
        let text = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !state.isRunning else { return false }
        let scope = state.scope
        state.began(placeholder: nextPlaceholder(), question: text, scope: scope)
        start(engine.ask(text, scope: scope, chatID: storedChatID))
        return true
    }

    /// Asks a starter chip or a "Summarize…" template through the same engine path as a typed question:
    /// with its own default scope, or the scope controls' when the owner set one.
    @discardableResult
    public func ask(_ prompt: AskPrompt) -> Bool {
        guard !state.isRunning else { return false }
        let scope = state.scope == AskScope() ? prompt.scope : state.scope
        state.began(placeholder: nextPlaceholder(), question: prompt.question, scope: scope, searchText: prompt.searchText)
        start(engine.ask(prompt, scope: scope, chatID: storedChatID))
        return true
    }

    /// Stop: cancels the model; the text shown so far is kept, marked stopped.
    public func stop() {
        run?.stop()
    }

    /// Retry on a stopped, failed or not-saved turn: the same stored question with the same scope, its answer
    /// replaced. A question the history never stored is asked again as a new question with the same words,
    /// search words and scope.
    public func retry(_ id: String) {
        guard !state.isRunning, let turn = state.turn(id), turn.canRetry else { return }
        state.retrying(id)
        let engine = self.engine
        task = Task { [weak self] in
            let stored = (try? await engine.history.turn(id)) != nil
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
        task = Task { [weak self] in await self?.drive(run) }
    }

    private func drive(_ run: AskRun) async {
        self.run = run
        for await event in run.events {
            state.apply(event)
            switch event {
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
        state.ended()
        self.run = nil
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
