// Shortcuts are off in this release (`KeeperFeatures.shortcuts`, docs/keeper-ai-design.md §11): App
// Intents registers every `AppIntent` type the app compiles, so nothing in this file is compiled unless
// `KEEPER_SHORTCUTS` is defined, and it is defined nowhere. A later release that turns Shortcuts back on
// defines it with the switch. Even then, each `perform` refuses while the switch is off.
#if canImport(AppIntents) && KEEPER_SHORTCUTS
import AppIntents
import Foundation
import PendantAssistant
import PendantModels

// The Shortcuts actions (docs/keeper-ai-design.md §2.2, phase 2b). They run on the iPhone, in Keeper's
// process, make no network request, and never return Private text: the work is done by
// `ShortcutHandlers`, which runs every passage through the shared source check. They need this iPhone
// itself unlocked (`requiresLocalDeviceAuthentication`): `requiresAuthentication` would also accept an
// unlocked paired Apple Watch while the iPhone is locked. "Get Keeper transcripts" asks the owner before
// returning text unless "Let Shortcuts get transcripts without asking" is on in AI settings, and checks
// the text against the Private marks once more just before it returns. Keeper offers no App Shortcuts
// and donates nothing to Siri; the owner adds them in Shortcuts.

/// A message Shortcuts shows when an action stops.
struct KeeperShortcutError: Error, CustomLocalizedStringResourceConvertible {
    let message: String
    var localizedStringResource: LocalizedStringResource { LocalizedStringResource(stringLiteral: message) }
}

// Transcript export is off in this release (`KeeperFeatures.transcriptExport`, docs/keeper-ai-design.md
// §11). App Intents registers every `AppIntent` type the app compiles, whether or not it offers App
// Shortcuts, so "Get Keeper transcripts" is not compiled at all: it can neither be found
// in Shortcuts nor run. `KEEPER_TRANSCRIPT_EXPORT` is defined nowhere; a later release that turns
// export back on defines it with the flag. Even then, `perform` refuses while the flag is off.
#if KEEPER_TRANSCRIPT_EXPORT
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
        "Returns transcript text from Pendant Keeper with the date, time and recording ID of each recording. Private days and recordings are never included. Keeper asks before returning text unless Let Shortcuts get transcripts without asking is on in AI settings.")
    static let openAppWhenRun = false
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication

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
        guard KeeperFeatures.transcriptExport else { throw KeeperShortcutError(message: HandoffRefusal.turnedOff.message) }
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
        // Days are selected in the zone the store names them in.
        // While a day is marked, the check needs a current archive index: check new recordings now,
        // waiting for the archive to open if Keeper was just launched to run this action.
        if await services.marks.unavailable() != nil { await KeeperMedia.ensurePrivacyIndex() }
        let handlers = ShortcutHandlers(reader: KeeperTranscriptReader(store: store), composer: services.composer,
                                        timeZone: await store.timeZone)
        let prepared: ShortcutHandlers.PreparedTranscripts
        do {
            prepared = try await handlers.prepareTranscripts(selection, includeDailyNotes: includeDailyNotes, now: Date())
        } catch let error as ShortcutError {
            throw KeeperShortcutError(message: error.message)
        }
        // Read when it is needed, so a change to the setting applies to the next run.
        if ShortcutHandlers.mustConfirm(withoutAskingAllowed: services.library.shortcutsMayGetTranscriptsWithoutAsking) {
            // Throws when the owner declines, and nothing is returned.
            let dialog = IntentDialog(LocalizedStringResource(stringLiteral: prepared.confirmationPrompt))
            try await requestConfirmation(actionName: .send, dialog: dialog)
        }
        // The last check, at the moment of return: a mark made, or a passage transcribed on a marked
        // day, while the text was composed or the owner was asked, stops it here.
        if await services.marks.unavailable() != nil { await KeeperMedia.ensurePrivacyIndex() }
        do {
            let text = try await handlers.release(prepared)
            // The result is built only if the privacy epoch has not moved since the text was read,
            // checked synchronously in the same expression, with nothing between it and the return.
            return .result(value: try handlers.checkCurrent(prepared, returning: text))
        } catch let error as ShortcutError {
            throw KeeperShortcutError(message: error.message)
        }
    }
}

#endif

struct SaveAIResultIntent: AppIntent {
    static let title: LocalizedStringResource = "Save AI result to Keeper"
    static let description = IntentDescription(
        "Saves text, such as an answer from the ChatGPT, Gemini or Claude app, as an AI note on a day in Keeper's Today view.")
    static let openAppWhenRun = false
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication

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
        guard KeeperFeatures.shortcuts else { throw KeeperShortcutError(message: KeeperFeatures.shortcutsOffMessage) }
        guard let services = AIServices.shared else {
            throw KeeperShortcutError(message: "Keeper's support folder could not be found.")
        }
        // The day is named in the zone Today lists transcripts in (`TranscriptStore.timeZone`), without
        // opening the store.
        let zone = await KeeperTranscripts.timeZone()
        let saved: (note: AINote, truncated: Bool)
        do {
            saved = try ShortcutHandlers.saveAIResult(text: text, title: title, date: date, source: source,
                                                      library: services.library, now: Date(), timeZone: zone)
        } catch let error as ShortcutError {
            throw KeeperShortcutError(message: error.message)
        }
        await MainActor.run { KeeperAIState.shared.reload() }
        let message = "Saved to Keeper on \(saved.note.day)." + (saved.truncated ? " The text was long, so Keeper kept the first part." : "")
        return .result(value: message)
    }
}
#endif
