import Foundation
import PendantModels

// Phase 4a-1 of the parity plan (docs/keeper-ai-design.md §2.4, §5.1, §16): to-dos Keeper pulls from the
// day's recordings on charge, and the owner's own. They live in `Assistant Library/assistant.sqlite3`
// (`AssistantStore`), with Ask's history: the owner's decisions are not rebuildable, so they are backed up
// (decision 2) and never kept in `Assistant Cache`. Everything here is pure and tested on Linux; the store
// is on Apple platforms only.

/// Where a to-do stands.
public enum TodoState: String, Codable, Sendable, CaseIterable {
    /// Pulled from a recording and not yet looked at. Regeneration may replace it.
    case suggested
    /// Kept by the owner (Accept), or made by the owner.
    case accepted
    /// Turned down by the owner. It stays as a marker, so the same item never comes back.
    case dismissed
    case done
}

/// Who made a to-do.
public enum TodoOrigin: String, Codable, Sendable {
    /// Pulled from a recording on charge, by Apple's on-device model or the extractive engine.
    case extracted
    /// Made by the owner with New. It has no sources.
    case manual
}

/// A due date, with an optional time, as the owner's day names it (the transcript store's zone).
public struct TodoDue: Codable, Sendable, Equatable, Hashable, Comparable {
    /// `yyyy-MM-dd`.
    public var day: String
    /// `HH:mm`, 24-hour, or nil for the whole day.
    public var time: String?

    public init(day: String, time: String? = nil) {
        self.day = day
        self.time = time
    }

    /// Whether `day` is a real `yyyy-MM-dd` date and `time`, if any, a real `HH:mm` time.
    public var isValid: Bool {
        guard Self.dayFormatter.date(from: day).map({ Self.dayFormatter.string(from: $0) == day }) == true else { return false }
        guard let time else { return true }
        let parts = time.split(separator: ":")
        guard parts.count == 2, parts.allSatisfy({ $0.count == 2 && $0.allSatisfy(\.isASCII) }),
              let hour = Int(parts[0]), let minute = Int(parts[1]) else { return false }
        return (0...23).contains(hour) && (0...59).contains(minute)
    }

    public static func < (lhs: TodoDue, rhs: TodoDue) -> Bool {
        (lhs.day, lhs.time ?? "") < (rhs.day, rhs.time ?? "")
    }

    static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()
}

/// The passage a to-do was pulled from, as Ask's citations keep one (§5.4): where it plays from, the
/// words it was found in, and what the passage was then, so a later read can tell it changed.
public struct TodoSource: Codable, Sendable, Equatable, Hashable {
    public var recordingID: String
    /// The passage's position among its recording's passages, as the passage index numbers them.
    public var ordinal: Int
    /// Seconds into the recording's audio.
    public var startOffset: TimeInterval
    public var endOffset: TimeInterval
    /// When the passage starts.
    public var date: Date
    /// Exact words from the passage, checked against it when the to-do was made.
    public var quote: String
    /// The passage's digest when the to-do was made (`TranscriptPassage.hash`).
    public var passageHash: String
    public var recordingRevision: String?
    /// The version of the transcript JSON the passage was read from.
    public var sourceVersion: String

    public init(recordingID: String, ordinal: Int, startOffset: TimeInterval, endOffset: TimeInterval, date: Date,
                quote: String, passageHash: String, recordingRevision: String?, sourceVersion: String) {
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

    /// Where its audio opens: the passage's start (`Destination.passage(recordingID:offset:)`).
    public var link: PassageLink { PassageLink(recordingID: recordingID, offset: startOffset) }
}

/// A list of to-dos. Keeper's own list always exists; the owner can add, rename and delete others.
public struct TodoList: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String
    public var name: String
    /// Lists show in this order.
    public var position: Int
    public var created: Date

    public init(id: String, name: String, position: Int, created: Date) {
        self.id = id
        self.name = name
        self.position = position
        self.created = created
    }

    /// Keeper's own list. Every pulled to-do starts in it, and a deleted list's to-dos move to it.
    public static let defaultID = "keeper.todos"
    /// Its name until the owner renames it, in Keeper's own words.
    public static let defaultName = "To-dos"
    /// The longest list name kept.
    public static let maximumName = 60

    public var isDefault: Bool { id == Self.defaultID }
}

/// One to-do.
public struct Todo: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var listID: String
    public var text: String
    public var state: TodoState
    public var due: TodoDue?
    public var origin: TodoOrigin
    /// The `yyyy-MM-dd` day it was said (pulled) or made (New), in the transcript store's zone.
    public var day: String
    public var created: Date
    public var updated: Date
    /// The chunk of the day's allowed passages it was pulled from (`TodoChunk.fingerprint`); nil for New.
    public var sourceFingerprint: String?
    /// The model that wrote it (`provider/model`), or nil for the extractive engine and New.
    public var modelID: String?
    /// `TodoExtraction.promptVersion` or `extractiveVersion`; nil for New.
    public var promptVersion: String?
    /// The owner changed it: its text, due date or list. Regeneration never touches it again.
    public var edited: Bool
    /// What it was first pulled as, folded (`TodoDedupe.key`). Kept when the owner edits it, so the same item
    /// is recognised on every regeneration. Nil for New.
    public var dedupeKey: String?
    /// Its quotes' marks when it was first pulled (`TodoDedupe.quoteMarks`). Kept when the owner edits or deletes it,
    /// with no quote, so the item is recognised again however it is worded. Nil for New.
    public var quoteMarks: String?
    /// Its source passages, in order. Empty for New.
    public var sources: [TodoSource]

    public init(id: String, listID: String = TodoList.defaultID, text: String, state: TodoState, due: TodoDue? = nil,
                origin: TodoOrigin, day: String, created: Date, updated: Date, sourceFingerprint: String? = nil,
                modelID: String? = nil, promptVersion: String? = nil, edited: Bool = false, dedupeKey: String? = nil,
                quoteMarks: String? = nil, sources: [TodoSource] = []) {
        self.id = id
        self.listID = listID
        self.text = text
        self.state = state
        self.due = due
        self.origin = origin
        self.day = day
        self.created = created
        self.updated = updated
        self.sourceFingerprint = sourceFingerprint
        self.modelID = modelID
        self.promptVersion = promptVersion
        self.edited = edited
        self.dedupeKey = dedupeKey
        self.quoteMarks = quoteMarks
        self.sources = sources
    }

    /// A pulled suggestion the owner has not touched: the only kind regeneration replaces or a Private mark
    /// removes. Accepted, dismissed, done and edited to-dos are the owner's and stay.
    public var isUndecided: Bool { origin == .extracted && state == .suggested && !edited }
}

/// A to-do pulled from one chunk of a day, before it is stored.
public struct TodoCandidate: Codable, Sendable, Equatable {
    public var text: String
    public var due: TodoDue?
    public var sources: [TodoSource]

    public init(text: String, due: TodoDue?, sources: [TodoSource]) {
        self.text = text
        self.due = due
        self.sources = sources
    }

    public var dedupeKey: String { TodoDedupe.key(text, sources: sources) }
    /// Its quotes' marks (`TodoDedupe.quoteMarks`).
    public var quoteMarks: String { TodoDedupe.quoteMarks(sources.map(\.quote)) }
}

/// What a charging run pulled from one chunk of a day, stored in one transaction.
public struct TodoChunkSuggestions: Sendable, Equatable {
    public var day: String
    /// The chunk's fingerprint (`TodoChunk.fingerprint`).
    public var chunk: String
    /// Who wrote them: `provider/model#promptVersion`, or `TodoWriterKey.extractive`.
    public var writer: String
    public var modelID: String?
    public var promptVersion: String
    public var candidates: [TodoCandidate]
    public var made: Date

    public init(day: String, chunk: String, writer: String, modelID: String?, promptVersion: String,
                candidates: [TodoCandidate], made: Date) {
        self.day = day
        self.chunk = chunk
        self.writer = writer
        self.modelID = modelID
        self.promptVersion = promptVersion
        self.candidates = candidates
        self.made = made
    }
}

/// What starting a changed day did (`TodoStore.beginTodoDay`).
public struct TodoDayStart: Sendable, Equatable {
    /// The chunks of `keeping` still counted as pulled. A chunk that leaned on a chunk that went is not: it is
    /// pulled again.
    public var kept: Set<String>
    /// How many undecided suggestions went.
    public var removed: Int

    public init(kept: Set<String>, removed: Int) {
        self.kept = kept
        self.removed = removed
    }
}

/// A day whose to-dos were pulled whole: the fingerprint of its allowed passages and who pulled them.
public struct TodoDayRecord: Codable, Sendable, Equatable {
    public var day: String
    public var fingerprint: String
    public var writer: String
    public var updated: Date

    public init(day: String, fingerprint: String, writer: String, updated: Date) {
        self.day = day
        self.fingerprint = fingerprint
        self.writer = writer
        self.updated = updated
    }
}

/// The writer keys stored with each chunk and day, as conversation cards keep theirs.
public enum TodoWriterKey {
    /// The extractive engine's key, also stored when the model could not take a chunk now.
    public static let extractive = "extractive#\(TodoExtraction.extractiveVersion)"

    public static func model(_ ref: ModelRef) -> String { "\(ref)#\(TodoExtraction.promptVersion)" }

    /// Whether to-dos stored under `stored` may stay with this run's writer: the same writer, or the model's
    /// while no model is available now (as conversation cards keep model-written notes).
    public static func isReusable(_ stored: String, by current: String, hasModel: Bool) -> Bool {
        // An older local writer is still extractive. Preserve model work
        // while offline, but let scheduled passes pick up missed promises.
        stored == current || (!hasModel && !stored.hasPrefix("extractive#"))
    }
}

/// A commit refused because a Private mark was written or held since the run's last check (the privacy
/// epoch moved, as for conversation cards).
public struct TodoPrivacyChanged: Error, Sendable, Equatable {
    public init() {}
}

/// No to-do or list has this ID.
public struct TodoNotFound: Error, Sendable, Equatable {
    public var id: String
    public init(id: String) { self.id = id }
}

/// Keeper's own list can be renamed but not deleted: pulled to-dos land in it.
public struct TodoDefaultListKept: Error, Sendable, Equatable {
    public init() {}
}

/// Where to-dos are kept (`AssistantStore`; tests use an in-memory one). Every write is one transaction.
public protocol TodoStore: Sendable {
    // MARK: Reading

    /// Every list, Keeper's own included, in order.
    func todoLists() async throws -> [TodoList]
    /// Every to-do with its sources, oldest first.
    func todos() async throws -> [Todo]
    func todo(_ id: String) async throws -> Todo?
    /// The days pulled whole, and how.
    func todoDays() async throws -> [TodoDayRecord]
    /// Each chunk of `day` already pulled, by chunk fingerprint, with its writer key.
    func todoChunks(onDay day: String) async throws -> [String: String]

    // MARK: The charging run

    /// A day's allowed passages changed: removes, in one transaction, the undecided suggestions of every chunk
    /// not in `keeping`, those chunks' records and the day's record, so the day is pulled again; and so every
    /// chunk, of any day, that leaned on one of them (its item was left out as already listed there), so that
    /// chunk is pulled again too. `stillCurrent` is asked right before the commit; no means `TodoPrivacyChanged`,
    /// rolled back.
    @discardableResult
    func beginTodoDay(_ day: String, keeping chunks: Set<String>, stillCurrent: @escaping @Sendable () -> Bool) async throws -> TodoDayStart
    /// Stores one chunk's suggestions in one transaction: the chunk's earlier undecided suggestions go, and each
    /// candidate is added unless the owner already decided it or it is already listed (`TodoDedupe`); one the
    /// chunk listed before, with the same key from the same passage, keeps its ID, each earlier ID taken at most once.
    /// A candidate left out only because another chunk's undecided suggestion
    /// lists it makes this chunk lean on that one. Returns how many were added.
    @discardableResult
    func storeTodoChunk(_ suggestions: TodoChunkSuggestions, makeID: @escaping @Sendable () -> String,
                        stillCurrent: @escaping @Sendable () -> Bool) async throws -> Int
    /// Marks the day pulled whole.
    func finishTodoDay(_ record: TodoDayRecord, stillCurrent: @escaping @Sendable () -> Bool) async throws
    /// Every recording named by an undecided suggestion's sources, and whether any has none.
    func undecidedSuggestionRecordings() async throws -> (recordings: Set<String>, unsourced: Bool)
    /// After a Private mark: removes every undecided suggestion with a source not in `judged`, a source in
    /// `marked`, or no source (`everything`: all of them), with its chunk's and day's records and every chunk
    /// leaning on its chunk, so the days are pulled again. The rows are read again inside the write. Returns how
    /// many went.
    @discardableResult
    func removeUndecidedSuggestions(judged: Set<String>, marked: Set<String>, everything: Bool) async throws -> Int

    // MARK: The owner

    func addTodo(_ todo: Todo) async throws
    /// Accept, Dismiss, Done and its undo.
    func setTodoState(_ id: String, to state: TodoState, at date: Date) async throws
    func editTodoText(_ id: String, to text: String, at date: Date) async throws
    func setTodoDue(_ id: String, to due: TodoDue?, at date: Date) async throws
    func moveTodo(_ id: String, toList listID: String, at date: Date) async throws
    /// A New to-do is removed. A pulled one keeps a dismissed marker with no text or quote, so it never comes back.
    func deleteTodo(_ id: String, at date: Date) async throws
    func createTodoList(_ list: TodoList) async throws
    func renameTodoList(_ id: String, to name: String) async throws
    /// Its to-dos move to Keeper's own list. Keeper's own list can't be deleted (`TodoDefaultListKept`).
    func deleteTodoList(_ id: String) async throws
}
