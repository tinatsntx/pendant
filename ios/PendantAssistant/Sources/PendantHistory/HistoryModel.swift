import Foundation
import PendantModels

// Phase 6a-1 of the parity plan (docs/keeper-ai-design.md §20): imported Limitless history. These are the
// values the export reader produces and the history store keeps. Every item carries a source ID in the
// imported-history namespace (`ImportedHistorySource`), never a Keeper recording ID, so the shared source
// check and every outbound check know it must stay on this iPhone.

/// Stable identifiers for imported history.
public enum HistoryIdentifiers {
    /// The source ID of a lifelog: `limitless-history/` and the SHA-256 of a fixed label and the lifelog's
    /// ID. The same lifelog gets the same ID in every export and every import, so a repeat import adds
    /// nothing, and a later Ask citation keeps pointing at it.
    public static func entryID(lifelogID: String) -> String {
        ImportedHistorySource.prefix + HistoryDigest.hex("limitless-lifelog\u{0}" + lifelogID)
    }

    /// A digest of a segment's place and text, so a later citation can tell when its passage changed.
    public static func segmentHash(entryID: String, ordinal: Int, text: String) -> String {
        HistoryDigest.hex("\(entryID)\n\(ordinal)\n\(text)")
    }
}

/// What a segment of a lifelog is. Unknown kinds from the export are kept as `.other`.
public enum HistorySegmentKind: String, Sendable, Codable, Equatable {
    /// The lifelog's title, always segment 0 when the lifelog has one.
    case title
    case heading1, heading2, heading3
    case blockquote
    case paragraph
    /// The lifelog's Markdown, used only when it has no `contents`.
    case markdown
    case other
}

/// One piece of a lifelog's text, in reading order: its title, then its `contents` depth first.
public struct HistorySegment: Sendable, Equatable, Codable, Hashable {
    /// Position in the entry, from 0. Stable for a given entry content (`HistoryEntry.contentHash`).
    public var ordinal: Int
    public var kind: HistorySegmentKind
    /// Nesting depth in `contents`, from 0.
    public var depth: Int
    public var text: String
    public var speaker: String?
    public var start: Date?
    public var end: Date?

    public init(ordinal: Int, kind: HistorySegmentKind, depth: Int = 0, text: String, speaker: String? = nil,
                start: Date? = nil, end: Date? = nil) {
        self.ordinal = ordinal
        self.kind = kind
        self.depth = depth
        self.text = text
        self.speaker = speaker
        self.start = start
        self.end = end
    }
}

/// One lifelog as imported.
public struct HistoryEntry: Sendable, Equatable {
    /// The source ID (`HistoryIdentifiers.entryID`), in the imported-history namespace.
    public var id: String
    public var title: String
    public var start: Date
    public var end: Date
    /// The export's day folder it was read from (`yyyy-MM-dd`).
    public var sourceDay: String
    /// The time zone the exporter asked for that day with, from the day's `_complete.json`; nil for a day
    /// that is not complete.
    public var timeZone: String?
    /// Whether it came from a day the exporter marked complete.
    public var complete: Bool
    /// The lifelog's `updatedAt`, when the export has one.
    public var updated: Date?
    public var segments: [HistorySegment]

    public init(id: String, title: String, start: Date, end: Date, sourceDay: String, timeZone: String?, complete: Bool,
                updated: Date?, segments: [HistorySegment]) {
        self.id = id
        self.title = title
        self.start = start
        self.end = end
        self.sourceDay = sourceDay
        self.timeZone = timeZone
        self.complete = complete
        self.updated = updated
        self.segments = segments
    }

    /// Use the same priority within a day's pages and across imports. The last copy wins an exact tie.
    func supersedes(complete priorComplete: Bool, updated priorUpdate: Date?, sourceDay priorDay: String) -> Bool {
        if complete != priorComplete { return complete }
        if updated == priorUpdate { return sourceDay >= priorDay }
        guard let updated else { return false }
        guard let priorUpdate else { return true }
        return updated > priorUpdate
    }

    /// A digest of everything shown: title, times and every segment. Two reads of the same lifelog with
    /// the same digest are the same history, so storing it again changes nothing.
    public var contentHash: String {
        var digest = HistoryDigest()
        digest.update("entry\n\(id)\n\(title)\n\(start.timeIntervalSince1970)\n\(end.timeIntervalSince1970)\n")
        for segment in segments {
            let times = [segment.start, segment.end].map { $0.map { String($0.timeIntervalSince1970) } ?? "-" }
            digest.update("\(segment.ordinal)|\(segment.kind.rawValue)|\(segment.depth)|\(segment.speaker ?? "")|\(times[0])|\(times[1])|")
            digest.update("\(segment.text.utf8.count)|")
            digest.update(segment.text)
            digest.update("\n")
        }
        return digest.hex()
    }

    /// The entry as an item for the shared source check: its only source is its own imported ID.
    public func sourced<Value: Sendable>(_ value: Value) -> SourcedItem<Value> {
        SourcedItem(sources: [id], value: value)
    }
}

/// An entry without its segments, for day lists.
public struct HistoryEntrySummary: Sendable, Equatable {
    public var id: String
    public var title: String
    public var start: Date
    public var end: Date
    public var complete: Bool
    public var sourceDay: String
    /// Always `ImportedHistorySource.label`: screens name the source on every row.
    public var sourceLabel: String { ImportedHistorySource.label }

    public init(id: String, title: String, start: Date, end: Date, complete: Bool, sourceDay: String) {
        self.id = id
        self.title = title
        self.start = start
        self.end = end
        self.complete = complete
        self.sourceDay = sourceDay
    }
}

/// A segment that matched a phrase search.
public struct HistorySearchHit: Sendable, Equatable {
    public var entryID: String
    public var entryTitle: String
    public var entryStart: Date
    /// The entry's end, when the read had it (phase 6a-4: on-device Ask judges the whole entry against Private days).
    public var entryEnd: Date?
    public var segment: HistorySegment
    /// `HistoryIdentifiers.segmentHash` of the segment as stored.
    public var segmentHash: String
    public var sourceLabel: String { ImportedHistorySource.label }

    public init(entryID: String, entryTitle: String, entryStart: Date, segment: HistorySegment, segmentHash: String,
                entryEnd: Date? = nil) {
        self.entryID = entryID
        self.entryTitle = entryTitle
        self.entryStart = entryStart
        self.entryEnd = entryEnd
        self.segment = segment
        self.segmentHash = segmentHash
    }

    /// The hit as an item for the shared source check, with its entry's imported ID as its only source.
    public func sourced<Value: Sendable>(_ value: Value) -> SourcedItem<Value> {
        SourcedItem(sources: [entryID], value: value)
    }
}

/// A verified Ogg file kept in the history's own audio folder. Its identity is its window: two windows with the
/// same audio (the same digest) are two clips, and one window is one clip however many day folders listed it.
public struct HistoryAudioClip: Sendable, Equatable {
    /// The audio window the exporter asked for, from `_windows.jsonl`.
    public var start: Date
    public var end: Date
    /// SHA-256 of the file, which also names it in the audio folder.
    public var digest: String
    public var bytes: Int64
    /// The local file, inside the history's audio folder. Internal since phase 6a-3: the app never sees a path; it
    /// plays a clip only through `LimitlessHistoryStore.playbackAudio(for:)`, which opens and checks the file itself.
    var fileURL: URL
    public var sourceLabel: String { ImportedHistorySource.label }

    init(start: Date, end: Date, digest: String, bytes: Int64, fileURL: URL) {
        self.start = start
        self.end = end
        self.digest = digest
        self.bytes = bytes
        self.fileURL = fileURL
    }
}

/// How a day's lifelogs were read.
public enum HistoryDayState: String, Sendable, Codable, Equatable {
    /// The day has `_complete.json`, and every page matched it.
    case complete
    /// No `_complete.json` (today, or a run that stopped): the pages were read and their chain ends.
    case incomplete
    /// No `_complete.json`, and the last page still names a next page: the exporter stopped partway.
    case truncated
    /// The day's lifelog files contradict each other or could not be read. Nothing from them is used.
    case rejected
    /// The export has no lifelogs folder for the day (audio only).
    case absent
}

/// Something the import could not use, or noticed. Carries no transcript text, title or speaker name, so
/// it can be shown and stored with the import record.
public struct HistoryProblem: Sendable, Equatable, Codable, Hashable {
    public enum Kind: String, Sendable, Codable, Equatable, Hashable {
        // The export as a whole.
        case notAFolder, notAnExport, unreadableFolder, linkNotFollowed, tooManyDays, ignoredName
        // A day's lifelogs.
        case manifestUnreadable, manifestDisagrees, pageMissing, pageUnexpected, pageUnreadable, pageTooLarge
        case pageHashMismatch, pageChainBroken, countMismatch, dayTooLarge, tooManyPages
        case dayIncomplete, dayTruncated, dayAlreadyComplete, lifelogUnusable, lifelogTruncated
        // A day's audio.
        case windowsUnreadable, windowLineUnreadable, windowRecordInvalid, audioMissing, audioSizeMismatch
        case audioHashMismatch, audioNotOgg, audioTooLarge, audioUnrecorded, audioConflict, audioNotSaved
        // The store.
        case dayNotSaved
    }

    public var kind: Kind
    /// The export day it concerns, when there is one.
    public var day: String?
    /// How many times it happened.
    public var count: Int

    public init(_ kind: Kind, day: String? = nil, count: Int = 1) {
        self.kind = kind
        self.day = day
        self.count = count
    }
}

/// Caps that keep every read bounded, whatever the folder holds. A file over its cap is not read.
public struct HistoryLimits: Sendable, Equatable {
    public var maximumDays = 20_000
    public var maximumEntriesPerFolder = 20_000
    public var maximumPagesPerDay = 2_000
    public var maximumPageBytes = 16 << 20
    public var maximumDayBytes = 64 << 20
    public var maximumMarkerBytes = 1 << 20
    public var maximumWindowsFileBytes = 8 << 20
    public var maximumWindowLineBytes = 64 << 10
    public var maximumAudioBytes: Int64 = 1 << 30
    /// The deepest JSON nesting read. `contents` nest a few levels; anything deeper is refused unparsed.
    public var maximumJSONDepth = 64
    public var maximumSegmentsPerEntry = 20_000
    public var maximumSegmentBytes = 256 << 10
    public var maximumTitleBytes = 4 << 10
    public var maximumIDBytes = 512
    /// The longest a lifelog may last. Longer ones are refused as damaged.
    public var maximumEntrySpan: TimeInterval = 48 * 3600
    /// The longest audio window, as the exporter's API limit (`api_export.MAX_WINDOW_MS`).
    public var maximumWindowMilliseconds: Int64 = 2 * 60 * 60 * 1000

    public init() {}

    public static let standard = HistoryLimits()
}
