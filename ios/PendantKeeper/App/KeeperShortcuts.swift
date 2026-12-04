#if canImport(AppIntents)
import AppIntents
import Foundation
import PendantAssistant
import PendantModels

// The Shortcuts actions (docs/keeper-ai-design.md §2.2, phase 2b). They run on the iPhone, in Keeper's
// process, make no network request, and never return Private text: the work is done by
// `ShortcutHandlers`, which runs every passage through the shared source check. They need the iPhone
// unlocked. Keeper offers no App Shortcuts and donates nothing to Siri; the owner adds them in Shortcuts.

/// A message Shortcuts shows when an action stops.
struct KeeperShortcutError: Error, CustomLocalizedStringResourceConvertible {
    let message: String
    var localizedStringResource: LocalizedStringResource { LocalizedStringResource(stringLiteral: message) }
}

enum KeeperTranscriptScope: String, AppEnum {
    case today, date, range, search

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Transcripts"
    static let caseDisplayRepresentations: [KeeperTranscriptScope: DisplayRepresentation] = [
        .today: "Today",
        .date: "A date",
        .range: "A date range",
        .search: "Matching a search",
    ]
}

struct GetKeeperTranscriptsIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Keeper transcripts"
    static let description = IntentDescription(
        "Returns transcript text from Pendant Keeper with the date, time and recording ID of each recording. Private days and recordings are never included.")
    static let openAppWhenRun = false
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Transcripts", default: .today)
    var scope: KeeperTranscriptScope

    @Parameter(title: "Date")
    var date: Date?

    @Parameter(title: "End date")
    var endDate: Date?

    @Parameter(title: "Search for")
    var searchText: String?

    @Parameter(title: "Include daily notes", default: false)
    var includeDailyNotes: Bool

    static var parameterSummary: some ParameterSummary {
        Switch(\.$scope) {
            Case(.date) { Summary("Get Keeper transcripts for \(\.$scope) \(\.$date)") { \.$includeDailyNotes } }
            Case(.range) { Summary("Get Keeper transcripts for \(\.$scope) from \(\.$date) to \(\.$endDate)") { \.$includeDailyNotes } }
            Case(.search) { Summary("Get Keeper transcripts \(\.$scope) \(\.$searchText)") }
            DefaultCase { Summary("Get Keeper transcripts for \(\.$scope)") { \.$includeDailyNotes } }
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let selection: TranscriptSelection
        switch scope {
        case .today: selection = .today
        case .date:
            guard let date else { throw KeeperShortcutError(message: "Choose a date.") }
            selection = .day(date)
        case .range:
            guard let date, let endDate else { throw KeeperShortcutError(message: "Choose a start and an end date.") }
            selection = .range(from: date, to: endDate)
        case .search:
            selection = .search(searchText ?? "")
        }
        guard let services = AIServices.shared else {
            throw KeeperShortcutError(message: "Keeper's support folder could not be found.")
        }
        guard let store = try KeeperTranscripts.existingStore() else {
            throw KeeperShortcutError(message: "Keeper has no transcripts yet.")
        }
        let handlers = ShortcutHandlers(reader: KeeperTranscriptReader(store: store), composer: services.composer)
        do {
            let payload = try await handlers.getTranscripts(selection, includeDailyNotes: includeDailyNotes, now: Date())
            return .result(value: payload.text)
        } catch let error as ShortcutError {
            throw KeeperShortcutError(message: error.message)
        }
    }
}

struct SaveAIResultIntent: AppIntent {
    static let title: LocalizedStringResource = "Save AI result to Keeper"
    static let description = IntentDescription(
        "Saves text, such as an answer from the ChatGPT, Gemini or Claude app, as an AI note on a day in Keeper's Today view.")
    static let openAppWhenRun = false
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Text", inputOptions: String.IntentInputOptions(multiline: true))
    var text: String

    @Parameter(title: "Date", description: "The day to show it on. Today if empty.")
    var date: Date?

    @Parameter(title: "Title")
    var title: String?

    @Parameter(title: "Source", description: "Shown with the note, such as ChatGPT.", default: "Shortcuts")
    var source: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Save \(\.$text) to Keeper") {
            \.$date
            \.$title
            \.$source
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        guard let services = AIServices.shared else {
            throw KeeperShortcutError(message: "Keeper's support folder could not be found.")
        }
        let saved: (note: AINote, truncated: Bool)
        do {
            saved = try ShortcutHandlers.saveAIResult(text: text, title: title, date: date, source: source,
                                                      library: services.library, now: Date(), timeZone: .current)
        } catch let error as ShortcutError {
            throw KeeperShortcutError(message: error.message)
        }
        await MainActor.run { KeeperAIState.shared.reload() }
        let message = "Saved to Keeper on \(saved.note.day)." + (saved.truncated ? " The text was long, so Keeper kept the first part." : "")
        return .result(value: message)
    }
}
#endif
