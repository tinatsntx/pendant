import Foundation
import PendantModels

// Phase 3b-1 of the parity plan (docs/keeper-ai-design.md §2.3, §5.1, §14): what Ask stores and shows.
// Chats, questions, answers, citations and stars are the owner's own history: they live in
// `Assistant Library/assistant.sqlite3` (`AssistantStore`), are backed up, and are never a cache.

/// Where a citation, a search result or a star plays from: Keeper's
/// `Destination.passage(recordingID:offset:)`, the route Today and Search use.
public struct PassageLink: Sendable, Equatable, Hashable, Codable {
    public var recordingID: String
    /// Seconds into the recording's audio.
    public var offset: TimeInterval

    public init(recordingID: String, offset: TimeInterval) {
        self.recordingID = recordingID
        self.offset = offset
    }
}

/// What a question looks at: a date scope and, optionally, a person ("named in the text").
public struct AskScope: Sendable, Equatable, Hashable, Codable {
    public var dates: DateScope
    public var person: String?

    public init(dates: DateScope = .allDays, person: String? = nil) {
        self.dates = dates
        self.person = person
    }

    enum CodingKeys: String, CodingKey { case dates, from, through, person }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .dates) {
        case "today": dates = .today
        case "last7Days": dates = .last7Days
        case "last30Days": dates = .last30Days
        case "allDays": dates = .allDays
        case "custom":
            dates = .custom(from: try container.decode(String.self, forKey: .from),
                            through: try container.decode(String.self, forKey: .through))
        case let other:
            throw DecodingError.dataCorruptedError(forKey: .dates, in: container, debugDescription: "Unknown date scope \(other)")
        }
        person = try container.decodeIfPresent(String.self, forKey: .person)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch dates {
        case .today: try container.encode("today", forKey: .dates)
        case .last7Days: try container.encode("last7Days", forKey: .dates)
        case .last30Days: try container.encode("last30Days", forKey: .dates)
        case .allDays: try container.encode("allDays", forKey: .dates)
        case .custom(let from, let through):
            try container.encode("custom", forKey: .dates)
            try container.encode(from, forKey: .from)
            try container.encode(through, forKey: .through)
        }
        try container.encodeIfPresent(person, forKey: .person)
    }
}

/// What Keeper read about one recording's transcript when an answer drew on it: its source revision, the
/// saved transcript's version and its covered span, as the passages carried them, and whether its passages
/// disagreed. A follow-up judges the earlier answer by these as well as by the recording as it is then, so
/// an answer drawn from pages marked Private since is never sent again (review round 2 of PR #58, C3).
///
/// For imported Limitless history (phase 6a-4) a reading is one segment the answer was given: its entry's span in
/// `span`, the segment's place in `segment` and its `HistoryIdentifiers.segmentHash` in `segmentHash`, so a follow-up
/// sends the answer again only while that segment is still stored as read and its span touches no Private day.
/// Answers stored before 6a-4 have neither field and decode as before.
public struct AskSourceProvenance: Sendable, Equatable, Codable {
    public var revision: String?
    public var version: String?
    public var span: DateInterval?
    public var untrusted: Bool
    /// An imported segment's position in its entry (imported history only).
    public var segment: Int?
    /// An imported segment's hash as read (imported history only).
    public var segmentHash: String?

    public init(revision: String?, version: String?, span: DateInterval?, untrusted: Bool = false) {
        self.revision = revision
        self.version = version
        self.span = span
        self.untrusted = untrusted
    }

    /// The reading of one imported segment: its entry's span, its position and its hash.
    public init(importedSegment ordinal: Int, hash: String, entrySpan: DateInterval) {
        self.init(revision: nil, version: nil, span: entrySpan)
        segment = ordinal
        segmentHash = hash
    }

    /// The source this reading names for the shared source check; nil for an ID that is no recording.
    public func snapshot(of recordingID: String) -> TranscriptSource? {
        TranscriptSource.checked(recordingID: recordingID, audio: nil, revision: revision, span: span, version: version,
                                 untrusted: untrusted)
    }
}

/// One citation in an answer: a passage the model was sent, cited by its number with a quote that was
/// found in that passage's text (`AskCitations`). It keeps what a later "source changed" check needs.
///
/// A citation of imported Limitless history (phase 6a-4) uses the same fields, stored in the same columns:
/// `recordingID` holds the entry's imported source ID (`limitless-history/…`, never a recording ID), `ordinal` the
/// segment's position, `passageHash` its `HistoryIdentifiers.segmentHash`, `sourceVersion` the namespace's name, and
/// both offsets are zero. `historyLink` opens it; `link` must not be played for it.
public struct AskCitation: Sendable, Equatable, Hashable, Codable {
    /// The passage's number in the request, as the answer shows it ("[2]").
    public var number: Int
    public var recordingID: String
    /// The passage's position among its recording's passages, to read it again (stars).
    public var ordinal: Int
    public var startOffset: TimeInterval
    public var endOffset: TimeInterval
    /// When the passage was spoken.
    public var date: Date
    /// The model's quote, as it wrote it.
    public var quote: String
    public var passageHash: String
    /// The recording's source revision when its transcript was saved with one.
    public var recordingRevision: String?
    /// The version of the transcript JSON the passage came from.
    public var sourceVersion: String

    public init(number: Int, recordingID: String, ordinal: Int, startOffset: TimeInterval, endOffset: TimeInterval, date: Date,
                quote: String, passageHash: String, recordingRevision: String?, sourceVersion: String) {
        self.number = number
        self.recordingID = recordingID
        self.ordinal = ordinal
        self.startOffset = startOffset
        self.endOffset = endOffset
        self.date = date
        self.quote = quote
        self.passageHash = passageHash
        self.recordingRevision = recordingRevision
        self.sourceVersion = sourceVersion
    }

    /// Opens the audio at the passage's start. For a recording citation only (`isImported` is false).
    public var link: PassageLink { PassageLink(recordingID: recordingID, offset: startOffset) }

    /// Whether it cites imported Limitless history rather than a recording.
    public var isImported: Bool { ImportedHistorySource.claimsNamespace(recordingID) }

    /// The imported entry and segment it cites, for a well-formed imported citation; nil otherwise.
    public var historyLink: AskHistoryLink? {
        AskHistoryLink(entryID: recordingID, segment: ordinal, segmentHash: passageHash)
    }

    /// Where a tap goes: the recording's passage, or the imported entry at its segment. Nil for a malformed claim of
    /// the imported namespace, which opens nothing.
    public var sourceLink: AskSourceLink? {
        if isImported { return historyLink.map(AskSourceLink.history) }
        return .recording(link)
    }
}

/// An imported Limitless history entry and segment to open from Ask (phase 6a-4): the cited segment's entry ID,
/// position and hash as Ask read it. Only a well-formed imported ID makes one, so a recording can never be opened as
/// history. The app opens it as the history's own entry page, which says when the segment changed or the entry went.
public struct AskHistoryLink: Sendable, Equatable, Hashable {
    public let entryID: String
    public let segment: Int
    public let segmentHash: String

    public init?(entryID: String, segment: Int, segmentHash: String) {
        guard ImportedHistorySource.isWellFormed(entryID), segment >= 0, !segmentHash.isEmpty else { return nil }
        self.entryID = entryID
        self.segment = segment
        self.segmentHash = segmentHash
    }
}

/// Where a tap on an Ask citation or offered passage goes.
public enum AskSourceLink: Sendable, Equatable, Hashable {
    /// A recording's passage: `Destination.passage(recordingID:offset:)`.
    case recording(PassageLink)
    /// An imported Limitless history entry, at its segment (phase 6a-4).
    case history(AskHistoryLink)

    /// The recording passage, for a recording link.
    public var passage: PassageLink? {
        if case .recording(let link) = self { return link }
        return nil
    }

    /// How the row names its source: "Limitless history" for imported history, nothing for a recording.
    public var sourceLabel: String? {
        if case .history = self { return ImportedHistorySource.label }
        return nil
    }
}

/// A passage offered instead of an answer: when no model can answer, or when phrase search finds words
/// the passage index has no passage for.
///
/// An offered imported Limitless history segment (phase 6a-4) holds its entry's imported ID in `recordingID`, a zero
/// offset, and its position and hash in `segment` and `segmentHash`; results stored before 6a-4 have neither.
public struct AskSearchResult: Sendable, Equatable, Hashable, Codable {
    public var recordingID: String
    public var offset: TimeInterval
    /// When it was spoken, when known.
    public var date: Date?
    public var text: String
    /// An imported segment's position in its entry (imported history only).
    public var segment: Int?
    /// An imported segment's hash as read (imported history only).
    public var segmentHash: String?

    public init(recordingID: String, offset: TimeInterval, date: Date?, text: String) {
        self.recordingID = recordingID
        self.offset = offset
        self.date = date
        self.text = text
    }

    /// An offered imported segment.
    public init(imported segment: ImportedSegment) {
        self.init(recordingID: segment.entryID, offset: 0, date: segment.date, text: segment.text)
        self.segment = segment.ordinal
        self.segmentHash = segment.segmentHash
    }

    /// Opens the audio at the passage. For a recording result only (`isImported` is false).
    public var link: PassageLink { PassageLink(recordingID: recordingID, offset: offset) }

    public var isImported: Bool { ImportedHistorySource.claimsNamespace(recordingID) }

    /// Where a tap goes; nil for an imported result without a well-formed entry, segment and hash.
    public var sourceLink: AskSourceLink? {
        guard isImported else { return .recording(link) }
        guard let segment, let segmentHash,
              let link = AskHistoryLink(entryID: recordingID, segment: segment, segmentHash: segmentHash) else { return nil }
        return .history(link)
    }
}

/// Where an answer was written. In this build always on this iPhone (Gate 3c is off).
public struct AskDestination: Sendable, Equatable, Hashable, Codable {
    public var locality: Locality
    public var model: ModelRef
    public var modelName: String

    public init(locality: Locality, model: ModelRef, modelName: String) {
        self.locality = locality
        self.model = model
        self.modelName = modelName
    }

    /// "On device" for the phone; the chip names the model after it.
    public var place: String {
        switch locality {
        case .onDevice: "On device"
        case .homeNetwork: "Your Mac"
        case .cloud: "Cloud"
        }
    }

    /// The destination chip's text, such as "On device · Apple on-device model".
    public var chip: String { "\(place) · \(modelName)" }
}

/// What kind of reply a question got.
public enum AskAnswerKind: Sendable, Equatable, Hashable, Codable {
    /// The model answered (complete, stopped or failed: see `AskAnswerState`).
    case model
    /// Every match is in a Private recording or day. No model was asked and no source is listed.
    case allMatchesPrivate
    /// Nothing matched the question's words. No model was asked.
    case nothingFound
    /// Matches were found but none can be used now (they changed while Keeper read them, or were left
    /// out while the search was incomplete). No model was asked.
    case nothingUsable
    /// No on-device model can answer here, for this reason. The matching passages are offered instead.
    case noModel(String)
}

public enum AskAnswerState: Sendable, Equatable, Hashable, Codable {
    case complete
    /// The owner tapped Stop: the text shown until then is kept.
    case stopped
    /// The answer failed before or during writing, with an inline error the owner can retry from.
    case failed(String)
}

/// A line shown under an answer.
public enum AskNotice: Sendable, Equatable, Hashable, Codable {
    /// The passage index is still being built or changed while Keeper read it, so matches may be missing.
    case searchIncomplete
    /// The Private marks cannot be checked now, for this reason, so recordings that may be Private were
    /// left out.
    case marksUnavailable(String)
    /// The model wrote an answer with no citation Keeper could check.
    case notGrounded
    /// Phrase search found matches in Private recordings and left them out. Which ones is never said.
    case privateLeftOut
    /// Imported Limitless history was sent to the model for this answer (phase 6a-4): it is labelled, stays on this
    /// iPhone, and the chat is backed up like any other.
    case quotesHistory
    /// Imported Limitless history from days marked Private or from pauses was left out (phase 6a-4).
    case historyPrivateLeftOut
    /// Imported Limitless history wasn't used, for this reason (an import running, its copy unreadable, Private days
    /// that can't be checked, or the history changing while Ask read it).
    case historyNotSearched(String)

    public var text: String {
        switch self {
        case .searchIncomplete: AskWording.searchIncomplete
        case .marksUnavailable(let reason): AskWording.marksUnavailable(reason)
        case .notGrounded: AskWording.notGrounded
        case .privateLeftOut: AskWording.privateLeftOut
        case .quotesHistory: AskWording.quotesHistory
        case .historyPrivateLeftOut: AskWording.historyPrivateLeftOut
        case .historyNotSearched(let reason): AskWording.historyNotSearched(reason)
        }
    }
}

/// Keeper's reply to one question.
public struct AskAnswer: Sendable, Equatable, Codable {
    public var id: String
    /// The answer as shown: the model's text with checked citations as "[n]" and unchecked ones removed,
    /// or Keeper's own message when no model was asked.
    public var text: String
    public var kind: AskAnswerKind
    public var state: AskAnswerState
    /// Checked citations, in the order they appear.
    public var citations: [AskCitation]
    public var notices: [AskNotice]
    /// The model that wrote it; nil when no model was asked.
    public var destination: AskDestination?
    /// Every recording behind the text the model was sent for this answer: its passages and the earlier
    /// answers it was given. A follow-up leaves this answer's text out of the model's context when any
    /// of them is Private then, or its privacy is unknown (§4.3).
    public var sources: Set<String>
    /// What the text was drawn from, for each of `sources`: every reading of the recording behind it
    /// (`AskSourceProvenance`), its own passages' and those of the earlier answers it was given, without
    /// repeats. A follow-up sends this answer only while every reading is allowed (review round 3, R2).
    public var provenance: [String: [AskSourceProvenance]]
    /// Passages offered instead of an answer (`noModel`, phrase search).
    public var results: [AskSearchResult]
    public var answered: Date

    public init(id: String, text: String, kind: AskAnswerKind, state: AskAnswerState, citations: [AskCitation] = [],
                notices: [AskNotice] = [], destination: AskDestination? = nil, sources: Set<String> = [],
                provenance: [String: [AskSourceProvenance]] = [:], results: [AskSearchResult] = [], answered: Date) {
        self.id = id
        self.text = text
        self.kind = kind
        self.state = state
        self.citations = citations
        self.notices = notices
        self.destination = destination
        self.sources = sources
        self.provenance = provenance
        self.results = results
        self.answered = answered
    }

    /// At least one citation was checked against its passage.
    public var isGrounded: Bool { !citations.isEmpty }
}

/// A question and Keeper's answer to it. The question is stored before any search, so it survives a
/// failure or a kill; its answer is stored whole when it ends (complete, stopped or failed).
public struct AskTurn: Sendable, Equatable, Identifiable {
    public var id: String
    public var chatID: String
    /// Order within the chat, from 0.
    public var position: Int
    /// The question as the owner asked it, or a template's question.
    public var question: String
    public var scope: AskScope
    /// The words retrieval searches for, when they differ from the question (a template).
    public var searchText: String?
    public var asked: Date
    public var answer: AskAnswer?

    public init(id: String, chatID: String, position: Int, question: String, scope: AskScope, searchText: String? = nil,
                asked: Date, answer: AskAnswer? = nil) {
        self.id = id
        self.chatID = chatID
        self.position = position
        self.question = question
        self.scope = scope
        self.searchText = searchText
        self.asked = asked
        self.answer = answer
    }

    /// What retrieval searches for.
    public var searchQuestion: String { searchText ?? question }
}

public struct AskChat: Sendable, Equatable, Identifiable {
    public var id: String
    public var title: String
    public var created: Date
    /// When a question or answer was last added.
    public var updated: Date

    public init(id: String, title: String, created: Date, updated: Date) {
        self.id = id
        self.title = title
        self.created = created
        self.updated = updated
    }

    /// The longest title kept from a question.
    public static let titleLength = 60

    /// A chat's title: its first question's first line, cut at `titleLength` characters.
    public static func title(for question: String) -> String {
        let line = question.split(whereSeparator: \.isNewline).first.map(String.init) ?? question
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > titleLength else { return trimmed }
        return String(trimmed.prefix(titleLength - 1)) + "…"
    }
}

/// A starred passage (design §2.6): owner input, stored in `assistant.sqlite3` and backed up. It holds
/// no transcript text; the text is read again, through the shared source check, each time stars are
/// listed (`AskStars`).
public struct StarredPassage: Sendable, Equatable, Hashable, Codable {
    public var recordingID: String
    /// Seconds into the recording's audio where the passage starts. With the recording, the star's key.
    public var offset: TimeInterval
    public var endOffset: TimeInterval
    /// The passage's position among its recording's passages, to read it again.
    public var ordinal: Int
    public var passageHash: String
    /// When the passage was spoken, so a star on a now-Private recording can still show its time.
    public var date: Date
    public var created: Date

    public init(recordingID: String, offset: TimeInterval, endOffset: TimeInterval, ordinal: Int, passageHash: String,
                date: Date, created: Date) {
        self.recordingID = recordingID
        self.offset = offset
        self.endOffset = endOffset
        self.ordinal = ordinal
        self.passageHash = passageHash
        self.date = date
        self.created = created
    }

    /// Plays from the star.
    public var link: PassageLink { PassageLink(recordingID: recordingID, offset: offset) }
}

/// What a run of Ask reports, in order: the question once stored, the destination once a model is
/// chosen, the answer's text as it arrives, then the answer once stored.
public enum AskEvent: Sendable, Equatable {
    /// The question, stored (or, after `notSaved`, kept in memory only).
    case asked(AskTurn)
    /// The model that is answering.
    case answering(AskDestination)
    /// Answer text as the model writes it, citation markers included. The stored answer (`answered`)
    /// shows checked citations as "[n]" instead.
    case text(String)
    /// The finished turn, stored.
    case answered(AskTurn)
    /// The finished turn, which could not be stored, with why. It is shown but is not in the history.
    case notSaved(AskTurn, String)
}

/// Keeper's own wording for Ask. None of it is taken from another product.
public enum AskWording {
    public static let allMatchesPrivate = "Nothing outside your Private recordings matches this question."
    public static let nothingFound = "I couldn't find anything about this in your recordings."
    public static let nothingUsable = "Nothing I can answer from right now: some matches were left out while I searched. Try again in a moment."
    public static let noOnDeviceModel = "No on-device model is set up for Ask"
    public static let searchIncomplete = "The search isn't complete yet, so some matches may have been left out."
    public static let notGrounded = "Not grounded in your recordings"
    public static let phraseResults = "These passages hold your words, found by phrase search."
    public static let privateLeftOut = "Matches in your Private recordings were left out."
    public static let stopped = "Stopped."
    public static let refused = "The model declined to answer this question."
    /// Phase 6a-4: imported Limitless history in Ask.
    public static let quotesHistory = "Some passages are from your imported Limitless history. They stayed on this iPhone; this chat is in your iCloud device backup like your other Ask chats."
    public static let historyPrivateLeftOut = "Limitless history from days marked Private or from pauses was left out."
    public static let historyImporting = "An import is running"
    public static let historyUnavailable = "Keeper couldn't open its copy of the history"
    public static let historyChanged = "The history changed while Keeper read it"
    public static let historyDaysUnknown = "Private days can't be checked right now"

    public static func historyNotSearched(_ reason: String) -> String {
        "\(reason), so your Limitless history wasn't used for this answer."
    }

    public static func marksUnavailable(_ reason: String) -> String {
        "Private marks can't be checked right now, so recordings that might be Private were left out. \(reason)"
    }

    public static func noModel(_ reason: String) -> String {
        "Ask answers with Apple's on-device model, which can't run here: \(reason). These passages match your words instead."
    }

    /// An inline error under the question, with Retry.
    public static func failed(_ error: any Error) -> String {
        if let error = error as? ModelError {
            switch error {
            case .unavailable(let reason): return "The on-device model isn't ready: \(reason). Try again later."
            case .unsupportedLanguage: return "The on-device model doesn't support this language."
            case .contextTooLong: return "The question and its passages were too long for the on-device model."
            case .rateLimited: return "The on-device model is busy. Try again in a moment."
            case .blocked(let refusal): return refusal.explanation
            default: return "The answer couldn't be finished. Try again."
            }
        }
        if error is RoutingError { return "No on-device model could answer. Try again later." }
        if error is AskModelLeftPhone { return "This answer was stopped because it would have left this iPhone." }
        return "The answer couldn't be finished. Try again."
    }

    /// Why a question or answer is not in the history.
    public static func notSaved(_ error: any Error) -> String {
        if let described = (error as? LocalizedError)?.errorDescription { return "Not saved to your Ask history: \(described)" }
        return "Not saved to your Ask history."
    }

    public static func searchFailed(_ error: any Error) -> String {
        if case DateScope.Invalid.day(let day)? = error as? DateScope.Invalid { return "\(day) isn't a date Keeper can search." }
        return "Your recordings couldn't be searched just now. Try again."
    }
}

/// A routed answer that named a model off the phone. Ask stops it before reading its text (Gate 3c is off).
public struct AskModelLeftPhone: Error, Sendable, Equatable {
    public init() {}
}
