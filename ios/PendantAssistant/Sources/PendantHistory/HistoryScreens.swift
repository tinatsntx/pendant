import Foundation
import PendantModels

// Phase 6a-2 of the parity plan (docs/keeper-ai-design.md §21): what Keeper's read-only Limitless history screens
// decide, kept apart from SwiftUI so it is tested on Linux. The views in the app only draw it. Nothing here reads
// the export folder or the store; the store-dependent part of the import flow is in HistoryImportFlow.swift.

// MARK: Routes

/// A history entry to open, with the segment a search hit pointed at. Only a well-formed imported source ID makes
/// one, so a Keeper recording ID can never be opened as history, and history can never be opened as a recording.
public struct HistoryEntryLink: Hashable, Sendable {
    public let entryID: String
    /// The segment to show first, when the link came from a search hit.
    public let segment: Int?
    /// `HistoryIdentifiers.segmentHash` of that segment when it was found, so the page can tell if it changed.
    public let segmentHash: String?

    public init?(entryID: String, segment: Int? = nil, segmentHash: String? = nil) {
        guard ImportedHistorySource.isWellFormed(entryID) else { return nil }
        if let segment, segment < 0 { return nil }
        self.entryID = entryID
        self.segment = segment
        self.segmentHash = segment == nil ? nil : segmentHash
    }

    /// The entry and segment a search hit names.
    public init?(_ hit: HistorySearchHit) {
        self.init(entryID: hit.entryID, segment: hit.segment.ordinal, segmentHash: hit.segmentHash)
    }

    /// An entry from a day's list, opened at its start.
    public init?(_ summary: HistoryEntrySummary) {
        self.init(entryID: summary.id)
    }
}

/// One local day of history: its `yyyy-MM-dd` name in a time zone. Only a real date in a known zone makes one.
public struct HistoryDayLink: Hashable, Sendable {
    public let day: String
    public let timeZoneID: String

    public init?(day: String, timeZone: TimeZone) {
        guard HistoryTime.interval(ofDay: day, in: timeZone) != nil else { return nil }
        self.day = day
        timeZoneID = timeZone.identifier
    }

    /// The zone the day was named in. The identifier came from a real zone, so this falls back only if the
    /// system no longer knows it.
    public var timeZone: TimeZone { TimeZone(identifier: timeZoneID) ?? .current }

    /// The day's first instant, for showing its date.
    public var start: Date? { interval?.start }

    /// The whole local day, from its first instant to the next day's, even when the clocks skip midnight.
    public var interval: DateInterval? { HistoryTime.interval(ofDay: day, in: timeZone) }
}

/// One imported audio window to open (phase 6a-3): the window the exporter asked for and the audio it held when the
/// page listed it. Only a sane window with a well-formed digest makes one. The window is its identity (`window`): a
/// later import can change its audio, which the player then refuses as changed, and two windows with identical audio
/// stay two links.
public struct HistoryAudioLink: Hashable, Sendable {
    /// A window's identity: its start and end, in milliseconds since 1970, as the store keys it.
    public struct Window: Hashable, Sendable {
        public let start: Int64
        public let end: Int64
    }

    public let startMilliseconds: Int64
    public let endMilliseconds: Int64
    /// SHA-256 of the audio the window held when it was listed.
    public let digest: String
    public let bytes: Int64

    public init?(startMilliseconds: Int64, endMilliseconds: Int64, digest: String, bytes: Int64) {
        // Match the export reader's epoch bound before subtracting the two timestamps.
        guard startMilliseconds >= 0, endMilliseconds > startMilliseconds,
              endMilliseconds - startMilliseconds <= HistoryLimits.standard.maximumWindowMilliseconds,
              HistoryDigest.isHex(digest), bytes > 0 else { return nil }
        self.startMilliseconds = startMilliseconds
        self.endMilliseconds = endMilliseconds
        self.digest = digest
        self.bytes = bytes
    }

    /// The link for a stored clip.
    public init?(_ clip: HistoryAudioClip) {
        let start = (clip.start.timeIntervalSince1970 * 1000).rounded()
        let end = (clip.end.timeIntervalSince1970 * 1000).rounded()
        guard start.isFinite, end.isFinite, abs(start) < 1e15, abs(end) < 1e15 else { return nil }
        self.init(startMilliseconds: Int64(start), endMilliseconds: Int64(end), digest: clip.digest, bytes: clip.bytes)
    }

    public var window: Window { Window(start: startMilliseconds, end: endMilliseconds) }
    public var start: Date { Date(timeIntervalSince1970: Double(startMilliseconds) / 1000) }
    public var end: Date { Date(timeIntervalSince1970: Double(endMilliseconds) / 1000) }
}

/// Every page of the Limitless history screens, pushed on Today's own navigation stack so Back always works.
public enum HistoryRoute: Hashable, Sendable {
    /// The history: import, days and search.
    case history
    case day(HistoryDayLink)
    case entry(HistoryEntryLink)
    /// One audio window's player (phase 6a-3).
    case audio(HistoryAudioLink)
}

// MARK: The import slot

/// Why Keeper asked a running import to stop. It stops between days; days saved before are kept.
public enum HistoryImportStopCause: String, Sendable, Equatable {
    /// The owner tapped Stop.
    case owner
    /// The iPhone locked, so the export folder and the history may become unreadable.
    case locked
    /// Keeper left the screen and iOS ended the time it gave to finish.
    case background
}

/// One import at a time, and only its own result. `begin` refuses while an import runs, so two imports never
/// overlap; `finish` takes only the ticket of the import that is running, so a late result from an earlier one
/// is dropped. `Outcome` is what an import ends with (`HistoryImportOutcome` in the app).
public struct HistoryImportSlot<Outcome: Sendable & Equatable>: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        case idle
        /// Running; `stopping` says why a stop was asked for, once it was.
        case running(stopping: HistoryImportStopCause?)
        /// The last import's outcome, and why it was asked to stop if it was.
        case ended(Outcome, stopCause: HistoryImportStopCause?)
    }

    public private(set) var phase: Phase = .idle
    private var current: Int?
    private var issued = 0

    public init() {}

    public var isRunning: Bool { current != nil }

    /// Whether a stop was asked for and the import has not ended yet.
    public var isStopping: Bool {
        if case .running(let cause) = phase { return cause != nil }
        return false
    }

    /// Starts an import, returning its ticket, or nil while another one runs.
    public mutating func begin() -> Int? {
        guard current == nil else { return nil }
        issued += 1
        current = issued
        phase = .running(stopping: nil)
        return issued
    }

    /// Asks the running import to stop. True only the first time, while one runs: the caller cancels its task then.
    @discardableResult
    public mutating func stop(_ cause: HistoryImportStopCause) -> Bool {
        guard current != nil, case .running(nil) = phase else { return false }
        phase = .running(stopping: cause)
        return true
    }

    /// Records the outcome of the import with `ticket`. False, changing nothing, for any other ticket.
    @discardableResult
    public mutating func finish(_ ticket: Int, _ outcome: Outcome) -> Bool {
        guard ticket == current else { return false }
        var cause: HistoryImportStopCause?
        if case .running(let stopping) = phase { cause = stopping }
        current = nil
        phase = .ended(outcome, stopCause: cause)
        return true
    }
}

/// Why an import didn't run or couldn't read the folder. Carries no path or content.
public enum HistoryImportRefusal: String, Sendable, Equatable {
    /// iOS gave Keeper no access to the folder.
    case noAccess
    case notAFolder
    /// The folder has no `lifelogs` or `audio` folder.
    case notAnExport
    /// The folder couldn't be read (often files a cloud provider hasn't downloaded yet).
    case unreadable
    case tooManyDays
    /// The folder is inside Keeper's own copy of the history.
    case insideHistory
    /// This iPhone is out of space.
    case storeFull
    /// Keeper's copy of the history couldn't be opened (the iPhone is locked, say).
    case storeUnavailable
    /// The import was stopped before it read anything.
    case notStarted
    /// Files couldn't hand the folder over.
    case pickerFailed

    /// What the screen says, in plain words.
    public var message: String {
        switch self {
        case .noAccess:
            "Keeper wasn't allowed to read that folder. Choose it again in Files."
        case .notAFolder:
            "That isn't a folder Keeper can read. Choose the folder api_export.py wrote."
        case .notAnExport:
            "That folder isn't a Limitless export: it has no lifelogs or audio folder. Choose the folder api_export.py wrote."
        case .unreadable:
            "The folder couldn't be read. If it's in iCloud Drive or another cloud service, download it in Files first, then try again."
        case .tooManyDays:
            "The export has more days than Keeper imports at once. Nothing was imported."
        case .insideHistory:
            "That folder is part of Keeper's own copy of the history. Choose the export folder instead."
        case .storeFull:
            "This iPhone is out of space, so nothing was imported. Free some space, then try again."
        case .storeUnavailable:
            "Keeper couldn't open its copy of the history. If the iPhone is locked, unlock it and try again."
        case .notStarted:
            "The import stopped before it read anything. Nothing was changed."
        case .pickerFailed:
            "Files couldn't open that folder. Try choosing it again."
        }
    }
}

// MARK: Reads

/// Tags reads so a slow one that lands after a newer one started is dropped, as is one made before the history
/// changed. Screens begin a read, and apply its result only while `accepts` says it is still the latest.
public struct HistoryReadClock: Sendable, Equatable {
    public struct Ticket: Sendable, Equatable {
        let number: Int
        let revision: Int
    }

    private var issued = 0
    private var latest = 0
    private var revision = 0

    public init() {}

    public mutating func begin() -> Ticket {
        issued += 1
        latest = issued
        return Ticket(number: issued, revision: revision)
    }

    /// Whether a read with `ticket` may be shown: no read started after it, and the history hasn't changed since.
    public func accepts(_ ticket: Ticket) -> Bool {
        ticket.number == latest && ticket.revision == revision
    }

    /// The history changed (an import ended): every read under way is stale.
    public mutating func historyChanged() {
        revision += 1
    }
}

/// The history's phrase search, as its screen keeps it: the phrase, and only the latest search's results for it.
public struct HistorySearchState: Sendable, Equatable {
    public enum Results: Sendable, Equatable {
        /// No phrase.
        case idle
        case searching
        case found([HistorySearchHit])
        /// The history couldn't be read.
        case failed(String)
    }

    /// The most hits a search lists.
    public static let limit = 100
    /// The longest phrase the store searches.
    public static let maximumBytes = 1_000

    public private(set) var phrase = ""
    public private(set) var results: Results = .idle
    private var clock = HistoryReadClock()

    public init() {}

    /// The phrase the store would search for `text`: trimmed, or nil when there is nothing to search.
    public static func normalized(_ text: String) -> String? {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty, words.utf8.count <= maximumBytes, !words.utf8.contains(0) else { return nil }
        return words
    }

    /// The owner typed `text`. Returns the ticket for a search to run now, or nil when there is nothing to search
    /// (the results go back to idle) or the phrase is already being searched or has results.
    public mutating func update(_ text: String) -> HistoryReadClock.Ticket? {
        guard let words = Self.normalized(text) else {
            phrase = ""
            results = .idle
            _ = clock.begin()
            return nil
        }
        if words == phrase {
            switch results {
            case .searching, .found: return nil
            case .idle, .failed: break
            }
        }
        phrase = words
        results = .searching
        return clock.begin()
    }

    /// The history changed: the current phrase is searched again, and anything under way is dropped.
    public mutating func historyChanged() -> HistoryReadClock.Ticket? {
        clock.historyChanged()
        guard !phrase.isEmpty else { return nil }
        results = .searching
        return clock.begin()
    }

    /// Shows `hits` if they answer the latest search. False, changing nothing, for a stale one.
    @discardableResult
    public mutating func found(_ hits: [HistorySearchHit], for ticket: HistoryReadClock.Ticket) -> Bool {
        guard clock.accepts(ticket), !phrase.isEmpty else { return false }
        results = .found(hits)
        return true
    }

    /// Shows a failure if it is the latest search's.
    @discardableResult
    public mutating func failed(_ message: String, for ticket: HistoryReadClock.Ticket) -> Bool {
        guard clock.accepts(ticket), !phrase.isEmpty else { return false }
        results = .failed(message)
        return true
    }
}

// MARK: Days

public enum HistoryDays {
    /// The days the history screen lists, newest first, each once.
    public static func newestFirst(_ names: [String]) -> [String] {
        Array(Set(names.filter(HistoryTime.isDayName))).sorted(by: >)
    }

    /// The local days, in `timeZone`, that the given instants fall on, newest first, each once.
    public static func names(of instants: [Date], in timeZone: TimeZone) -> [String] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var names = Set<String>()
        for instant in instants {
            let parts = calendar.dateComponents([.year, .month, .day], from: instant)
            guard let year = parts.year, let month = parts.month, let day = parts.day else { continue }
            names.insert(String(format: "%04d-%02d-%02d", year, month, day))
        }
        return names.sorted(by: >)
    }
}

// MARK: An entry

/// An entry as its page draws it: the title, times and every segment in order, verbatim, with the segment a search
/// hit pointed at marked. The title segment (ordinal 0, kind `title`) is the page's heading, not a row.
public struct HistoryEntryPage: Sendable, Equatable {
    public struct Row: Sendable, Equatable, Identifiable {
        public var id: Int { ordinal }
        public let ordinal: Int
        public let kind: HistorySegmentKind
        /// Nesting depth, at most `HistoryEntryPage.deepestIndent`, for indenting.
        public let indent: Int
        public let text: String
        public let speaker: String?
        public let start: Date?
        public let end: Date?
        /// Whether this is the segment the search hit pointed at.
        public let isMatch: Bool
        /// Whether it is a heading (drawn bold).
        public var isHeading: Bool { kind == .heading1 || kind == .heading2 || kind == .heading3 }
    }

    /// Where the search hit's segment is now.
    public enum Match: Sendable, Equatable {
        /// The page was opened at the entry's start.
        case start
        /// The segment is a row: scroll to it.
        case row(Int)
        /// The hit was in the title, which is the heading.
        case title
        /// The segment is gone or reads differently since the search (an import changed the entry).
        case changed
    }

    /// The deepest indent drawn, so deep nesting stays readable at large text sizes.
    public static let deepestIndent = 4

    public let entryID: String
    public let title: String
    public let start: Date
    public let end: Date
    /// Whether the entry came from a day the exporter marked complete.
    public let complete: Bool
    public let rows: [Row]
    public let match: Match
    public var sourceLabel: String { ImportedHistorySource.label }

    /// The page for `entry` opened by `link`. Nil when they name different entries.
    public init?(entry: HistoryEntry, link: HistoryEntryLink) {
        guard entry.id == link.entryID, ImportedHistorySource.isWellFormed(entry.id) else { return nil }
        entryID = entry.id
        title = entry.title
        start = entry.start
        end = entry.end
        complete = entry.complete
        var match = Match.start
        if let wanted = link.segment {
            if let segment = entry.segments.first(where: { $0.ordinal == wanted }),
               link.segmentHash == nil
                || link.segmentHash == HistoryIdentifiers.segmentHash(entryID: entry.id, ordinal: wanted, text: segment.text) {
                match = segment.ordinal == 0 && segment.kind == .title ? .title : .row(wanted)
            } else {
                match = .changed
            }
        }
        self.match = match
        var matched: Int?
        if case .row(let ordinal) = match { matched = ordinal }
        rows = entry.segments
            .filter { !($0.ordinal == 0 && $0.kind == .title) }
            .map { segment in
                Row(ordinal: segment.ordinal, kind: segment.kind, indent: min(max(segment.depth, 0), Self.deepestIndent),
                    text: segment.text, speaker: segment.speaker, start: segment.start, end: segment.end,
                    isMatch: segment.ordinal == matched)
            }
    }
}

// MARK: The on-device check

/// The explicit on-device source check every history screen passes its items through before drawing them
/// (`SourceCheck.filter(_:marks:snapshots:destination:)` with `.onDevice`). The marks count every recording as
/// Private, so only items whose every source is a well-formed imported ID are kept: a recording ID, a malformed
/// namespace claim or an item with no source is never drawn as history. Private marks don't cover imported
/// history (they cover Keeper's recordings and days), so they aren't read here.
public enum HistoryOnDevice {
    public static func entries(_ summaries: [HistoryEntrySummary]) async -> [HistoryEntrySummary] {
        await kept(summaries.map { SourcedItem(sources: [$0.id], value: $0) })
    }

    public static func hits(_ hits: [HistorySearchHit]) async -> [HistorySearchHit] {
        await kept(hits.map { $0.sourced($0) })
    }

    public static func entry(_ entry: HistoryEntry?) async -> HistoryEntry? {
        guard let entry else { return nil }
        return await kept([entry.sourced(entry)]).first
    }

    private static func kept<Value: Sendable>(_ items: [SourcedItem<Value>]) async -> [Value] {
        let checked = await SourceCheck.filter(items, marks: EveryRecordingPrivate(), destination: .onDevice)
        return checked.allowed.compactMap { item in
            item.sources.allSatisfy(ImportedHistorySource.isWellFormed) ? item.value : nil
        }
    }
}

// MARK: Wording

/// Keeper's words on the history screens.
public enum HistoryWording {
    public static let title = ImportedHistorySource.label
    public static let todayButton = "History"
    public static let todayButtonAccessibility = "Limitless history"
    public static let about = "Text you exported from Limitless with api_export.py and imported here. Keeper keeps its own copy on this iPhone, apart from your recordings, and only shows it: it can't be changed, copied or shared here."
    public static let onDevice = "Limitless history stays on this iPhone and out of its iCloud backup. Ask on this iPhone can quote its words, labelled Limitless history, and an Ask chat that quotes them is backed up with your other chats. Recaps and reminders don't use it, and it is never sent off this iPhone, handed to another app or exported."
    public static let privateMarks = "Private switches cover Keeper's own recordings and days. They don't hide Limitless history here, but Ask leaves out Limitless history from days marked Private and from pauses."
    public static let audioHere = "Audio from the export plays only here, on this iPhone. It can't be shared, saved elsewhere or used by Ask, recaps or reminders."
    public static let audioSection = "Audio windows"
    public static let audioFooter = "Each window is the stretch of time the exporter asked for, up to two hours. Its sound isn't matched to the words, so a time inside it is counted from the window's start and may not line up with an entry."
    public static let audioTitle = "Limitless audio"
    public static let audioRowPrefix = "Audio"
    public static let audioOnlyDay = "No entries start on this day. Its audio windows are below."
    public static let audioPreparing = "Checking Keeper's copy of the audio…"
    public static let audioWaitForImport = "Audio is available when the import ends."
    public static let audioUnavailable = "Keeper couldn't open its copy of the history. If the iPhone is locked, unlock it and try again."
    public static let daysFooter = "Each entry is listed once, on the local day it starts. Audio windows are listed on every day they cover."
    public static let audioNoAutoPlay = "Nothing plays until you tap Play. Audio stops when you leave this page, lock the iPhone or switch apps."
    public static let empty = "No Limitless history yet"
    public static let emptyDetail = "Choose the folder api_export.py wrote, the one with the lifelogs and audio folders. Keeper only reads it and never changes it."
    public static let importButton = "Import Export Folder…"
    public static let importAgainButton = "Choose Folder Again…"
    public static let importing = "Importing… Keeper reads and saves one day at a time. You can leave this screen; the import goes on while Keeper is open."
    public static let stopButton = "Stop Import"
    public static let stopping = "Stopping after the current day…"
    public static let waitForImport = "Your history appears here when the import ends."
    public static let searchPrompt = "Search Limitless history"
    public static let searchHelp = "Finds these words in this order, ignoring case and accents."
    public static let searchWaits = "Search is available when the import ends."
    public static let damaged = "Keeper found its copy of the history damaged, or written by a newer version of Keeper, and set it aside without deleting it. Import your export folder again to rebuild the history."
    public static let entryGone = "This entry is no longer in your Limitless history. A later import may have replaced it."
    public static let matchChanged = "The words found in search have changed since. The entry is shown from its start."
    public static let matchInTitle = "Found in the title."
    public static let dayEmpty = "No Limitless history starts on this day."
    public static let todayRow = "Limitless history from this day"
    public static let todayFooter = "Imported from your Limitless export. Kept apart from your recordings; Private switches don't cover it."
    public static let completeDay = "From a day the export finished."
    public static let provisionalDay = "From a day that was still being exported. A later import may update it."
    public static let untitled = "Untitled"
    public static let noKeeperCopy = "Keeper doesn't remember the folder, so choose it again to import more."
}
