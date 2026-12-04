import Foundation
import PendantModels

/// Read access to the transcript library for the Shortcuts actions and hand-offs. Keeper answers from
/// `TranscriptStore`; tests use a fixed list. Nothing here filters Private text: the handlers do that
/// through the shared source check.
public protocol TranscriptReading: Sendable {
    /// Every passage on a day (`yyyy-MM-dd`), with its recording.
    func passages(onDay day: String) async throws -> [HandoffPassage]
    /// The day's note, if one is saved. Its sources are the day's recordings.
    func dailyNote(onDay day: String) async throws -> HandoffNote?
    /// Passages matching a phrase, best first.
    func search(_ phrase: String, limit: Int) async throws -> [HandoffPassage]
}

/// Which transcripts "Get Keeper transcripts" returns.
public enum TranscriptSelection: Sendable, Equatable {
    case today
    case day(Date)
    /// Both ends included.
    case range(from: Date, to: Date)
    case search(String)
}

public struct ShortcutError: Error, Sendable, Equatable, CustomStringConvertible {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

/// The two Shortcuts actions as plain functions, so they are tested without App Intents. Both run on
/// the iPhone and make no network call. The App Intents in the app only adapt their parameters.
public struct ShortcutHandlers: Sendable {
    public static let maximumRangeDays = 31
    public static let searchLimit = 200

    public var reader: any TranscriptReading
    public var composer: HandoffComposer
    public var timeZone: TimeZone

    public init(reader: any TranscriptReading, composer: HandoffComposer, timeZone: TimeZone = .current) {
        self.reader = reader
        self.composer = composer
        self.timeZone = timeZone
    }

    /// "Get Keeper transcripts": text with a header per recording, never Private text. Throws a
    /// message for Shortcuts to show when there is nothing to return, so an automation stops there
    /// instead of passing empty text on.
    public func getTranscripts(_ selection: TranscriptSelection, includeDailyNotes: Bool = false,
                               now: Date) async throws -> HandoffPayload {
        let passages: [HandoffPassage]
        var notes: [HandoffNote] = []
        let description: String
        switch selection {
        case .search(let phrase):
            let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw ShortcutError("Enter words to search for.") }
            passages = try await reader.search(trimmed, limit: Self.searchLimit)
            description = "matching “\(trimmed)”"
        case .today, .day, .range:
            let days = try Self.days(for: selection, now: now, timeZone: timeZone)
            var collected: [HandoffPassage] = []
            for day in days {
                try Task.checkCancellation()
                collected += try await reader.passages(onDay: day)
                if includeDailyNotes, let note = try await reader.dailyNote(onDay: day) { notes.append(note) }
            }
            passages = collected
            description = days.count == 1 ? "on \(days[0])" : "from \(days[0]) to \(days[days.count - 1])"
        }
        do {
            return try await composer.compose(question: nil, passages: passages, notes: notes)
        } catch .nothingSelected {
            throw ShortcutError("Keeper has no transcripts \(description).")
        } catch .everythingPrivate {
            throw ShortcutError("Every transcript \(description) is Private, so Keeper returned nothing.")
        } catch .tooLarge {
            throw ShortcutError(HandoffRefusal.tooLarge.message)
        }
    }

    /// The days a selection covers, oldest first, in `timeZone`.
    public static func days(for selection: TranscriptSelection, now: Date, timeZone: TimeZone) throws -> [String] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        switch selection {
        case .today: return [dayName(now, timeZone: timeZone)]
        case .day(let date): return [dayName(date, timeZone: timeZone)]
        case .search: return []
        case .range(let from, let to):
            let start = calendar.startOfDay(for: min(from, to))
            let end = calendar.startOfDay(for: max(from, to))
            var days: [String] = []
            var day = start
            while day <= end {
                guard days.count < maximumRangeDays else {
                    throw ShortcutError("Choose a range of \(maximumRangeDays) days or fewer.")
                }
                days.append(dayName(day, timeZone: timeZone))
                guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
                day = next
            }
            return days
        }
    }

    public static func dayName(_ date: Date, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    /// "Save AI result to Keeper": stores the text as an AI note on its day (today when no date is
    /// given). Returns the note and whether its text was cut to fit.
    public static func saveAIResult(text: String, title: String?, date: Date?, source: String?,
                                    library: AssistantLibrary, now: Date, timeZone: TimeZone) throws -> (note: AINote, truncated: Bool) {
        let day = dayName(date ?? now, timeZone: timeZone)
        let made: (note: AINote, truncated: Bool)
        do {
            made = try AINoteRules.make(text: text, title: title, source: source, day: day, now: now)
        } catch let error as AssistantLibraryError {
            throw ShortcutError(error.message)
        }
        do {
            try library.addAINote(made.note)
        } catch {
            throw ShortcutError(AssistantLibrary.describe(error))
        }
        return made
    }
}
