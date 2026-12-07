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
    /// The same search with each match's passages together (a match can run across passages), read in
    /// one step so a transcript saved meanwhile cannot pair old match offsets with new text.
    func searchMatches(_ phrase: String, limit: Int) async throws -> [[HandoffPassage]]
    /// Every passage of one recording.
    func passages(ofRecording id: String) async throws -> [HandoffPassage]
    /// A day's passages and, when asked, its note, read in one step so both come from the same
    /// transcripts.
    func day(_ day: String, includeNote: Bool) async throws -> (passages: [HandoffPassage], note: HandoffNote?)
}

extension TranscriptReading {
    /// A reader that cannot read one recording returns nothing for it.
    public func passages(ofRecording id: String) async throws -> [HandoffPassage] { [] }
    /// Each passage found as a match of its own.
    public func searchMatches(_ phrase: String, limit: Int) async throws -> [[HandoffPassage]] {
        try await search(phrase, limit: limit).map { [$0] }
    }
    /// The passages, then the note, in two reads.
    public func day(_ day: String, includeNote: Bool) async throws -> (passages: [HandoffPassage], note: HandoffNote?) {
        let passages = try await passages(onDay: day)
        return (passages, includeNote ? try await dailyNote(onDay: day) : nil)
    }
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
    /// At most this many passages are returned for a search: distinct passages that may leave.
    public static let searchLimit = TranscriptSearch.limit
    /// How many hits a search reads to find them, since repeats and Private hits do not count.
    public static let searchScanLimit = TranscriptSearch.scanLimit

    public var reader: any TranscriptReading
    public var composer: HandoffComposer
    public var timeZone: TimeZone

    public init(reader: any TranscriptReading, composer: HandoffComposer, timeZone: TimeZone = .current) {
        self.reader = reader
        self.composer = composer
        self.timeZone = timeZone
    }

    /// Transcripts composed for "Get Keeper transcripts", not yet released.
    public struct PreparedTranscripts: Sendable, Equatable {
        public var payload: HandoffPayload
        /// What was asked for, as the confirmation shows it: "on 2026-12-01", "from 2026-12-01 to
        /// 2026-12-03" or "matching “lease”".
        public var scope: String

        public init(payload: HandoffPayload, scope: String) {
            self.payload = payload
            self.scope = scope
        }

        /// The question shown before the text is returned while "Let Shortcuts get transcripts without
        /// asking" is off.
        public var confirmationPrompt: String {
            let passages = payload.passageCount
            let recordings = payload.sourceRecordingIDs.count
            var prompt = "Give this shortcut Keeper transcripts \(scope)? "
            prompt += "\(passages) \(passages == 1 ? "passage" : "passages") from \(recordings) "
            prompt += "\(recordings == 1 ? "recording" : "recordings"), \(payload.wordCount) words. "
            prompt += "The shortcut can pass the text to other apps. Private days and recordings are never included."
            return prompt
        }
    }

    /// The first `searchLimit` distinct passages matching a phrase that may leave, in hit order. The
    /// limit is applied after repeats and Private passages are dropped, so they cannot use it up and
    /// hide a passage that may leave. The composer checks the result again.
    func eligibleSearchPassages(_ phrase: String) async throws -> [HandoffPassage] {
        try await TranscriptSearch.eligiblePassages(phrase, reader: reader, marks: composer.marks)
    }

    /// How many times a payload overtaken by a mark change is composed again before giving up.
    static let composeAttempts = 3

    /// The one message for an empty result, whatever the reason: no transcripts, or only Private ones.
    /// A different message for Private matches would tell the shortcut that Private text matched.
    static func nothingToReturn(_ scope: String) -> ShortcutError {
        ShortcutError("Keeper has no transcripts to return \(scope). Private days and recordings are never returned.")
    }

    /// Every step that returns transcript text refuses with this while export is off
    /// (`KeeperFeatures.transcriptExport`, `HandoffComposer.exportEnabled`).
    static let turnedOffMessage = ShortcutError(HandoffRefusal.turnedOff.message)

    static let staleMessage = ShortcutError(
        "Private marks or transcripts changed while Keeper prepared the text, so it returned nothing. Run the shortcut again.")

    /// "Get Keeper transcripts", first step: reads and composes the text, with a header per recording
    /// and no Private text. Each attempt reads the transcripts afresh, after reading the privacy epoch
    /// (`HandoffComposer.epoch`), so a payload overtaken by a change while it was read or composed is
    /// read and composed again from new snapshots (a search runs again and is checked again). Throws a
    /// message for Shortcuts to show when there is nothing to return, so an automation stops there
    /// instead of passing empty text on.
    ///
    /// Nothing leaves until `release` passes: the App Intent asks the owner first (`confirmationPrompt`)
    /// unless "Let Shortcuts get transcripts without asking" is on, then releases.
    public func prepareTranscripts(_ selection: TranscriptSelection, includeDailyNotes: Bool = false,
                                   now: Date) async throws -> PreparedTranscripts {
        guard composer.exportEnabled else { throw Self.turnedOffMessage }
        // Nothing is read while the marks cannot judge recordings, such as while Keeper is still
        // checking new recordings: the result would be empty for a reason the owner can fix by waiting.
        if let reason = await composer.marks.unavailable() { throw ShortcutError(reason) }
        let scope: String
        var phrase: String?
        var days: [String] = []
        switch selection {
        case .search(let text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw ShortcutError("Enter words to search for.") }
            phrase = trimmed
            scope = "matching “\(HandoffComposer.flatten(trimmed))”"
        case .today, .day, .range:
            days = try Self.days(for: selection, now: now, timeZone: timeZone)
            scope = days.count == 1 ? "on \(days[0])" : "from \(days[0]) to \(days[days.count - 1])"
        }
        for _ in 0..<Self.composeAttempts {
            try Task.checkCancellation()
            let readAt = composer.epoch()
            var passages: [HandoffPassage] = []
            var notes: [HandoffNote] = []
            do {
                if let phrase {
                    passages = try await eligibleSearchPassages(phrase)
                } else {
                    for day in days {
                        try Task.checkCancellation()
                        let read = try await reader.day(day, includeNote: includeDailyNotes)
                        passages += read.passages
                        if let note = read.note { notes.append(note) }
                    }
                }
            } catch HandoffRefusal.stale {
                continue
            }
            let payload: HandoffPayload
            do {
                payload = try await composer.compose(question: nil, passages: passages, notes: notes, readAt: readAt)
            } catch .nothingSelected, .everythingPrivate {
                throw Self.nothingToReturn(scope)
            } catch .tooLarge {
                throw ShortcutError(HandoffRefusal.tooLarge.message)
            } catch .stale {
                continue
            } catch .unavailable(let reason) {
                throw ShortcutError(reason)
            }
            if await composer.isReleasable(payload) { return PreparedTranscripts(payload: payload, scope: scope) }
        }
        throw Self.staleMessage
    }

    /// "Get Keeper transcripts", last step: the text, if it may still leave at this moment. Run just
    /// before the action returns, after any confirmation, so a mark made, or a passage transcribed on
    /// a marked day, while the text was composed or the owner was asked is never released. A stale
    /// payload is refused, not composed again: the owner confirmed this text, not a new one.
    ///
    /// The caller hands the text over right after, after one last synchronous check (`isCurrent`).
    public func release(_ prepared: PreparedTranscripts) async throws -> String {
        guard composer.exportEnabled else { throw Self.turnedOffMessage }
        do {
            return try await composer.release(prepared.payload)
        } catch .unavailable(let reason) {
            throw ShortcutError(reason)
        } catch {
            throw Self.staleMessage
        }
    }

    /// The last check before the released text is returned, synchronous so nothing can change between
    /// it and the return: throws the stale message if the privacy epoch, a mark or the archive moved
    /// since the text was read (`HandoffComposer.isCurrent`).
    public func checkCurrent(_ prepared: PreparedTranscripts) throws {
        guard composer.exportEnabled else { throw Self.turnedOffMessage }
        guard composer.isCurrent(prepared.payload) else { throw Self.staleMessage }
    }

    /// The same check, as the action's result is built: `text`, the text `release` handed back, if
    /// nothing moved since; otherwise throws the stale message.
    public func checkCurrent(_ prepared: PreparedTranscripts, returning text: String) throws -> String {
        try checkCurrent(prepared)
        return text
    }

    /// Whether the App Intent must ask before releasing: unless the owner turned on "Let Shortcuts get
    /// transcripts without asking".
    public static func mustConfirm(withoutAskingAllowed: Bool) -> Bool { !withoutAskingAllowed }

    /// Both steps without a confirmation, for callers that ask nothing: the composed text, checked at
    /// the end like the App Intent's.
    public func getTranscripts(_ selection: TranscriptSelection, includeDailyNotes: Bool = false,
                               now: Date) async throws -> HandoffPayload {
        let prepared = try await prepareTranscripts(selection, includeDailyNotes: includeDailyNotes, now: now)
        _ = try await release(prepared)
        try checkCurrent(prepared)
        return prepared.payload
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
            // Step by calendar day from noon, not from midnight: where a clock change skips midnight
            // (America/Santiago, America/Havana), adding a day to a midnight lands an hour late and the
            // last day would be lost.
            let last = dayName(max(from, to), timeZone: timeZone)
            guard var day = calendar.date(bySettingHour: 12, minute: 0, second: 0, of: calendar.startOfDay(for: min(from, to))) else {
                return [dayName(min(from, to), timeZone: timeZone)]
            }
            var days: [String] = []
            while true {
                let name = dayName(day, timeZone: timeZone)
                guard name <= last else { break }
                guard days.count < maximumRangeDays else {
                    throw ShortcutError("Choose a range of \(maximumRangeDays) days or fewer.")
                }
                days.append(name)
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
