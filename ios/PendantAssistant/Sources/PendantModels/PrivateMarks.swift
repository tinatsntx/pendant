import Foundation

/// One Private day: its name and the time zone it was marked in (docs/keeper-ai-design.md §4.3, phase 2b).
///
/// A day name alone names a different stretch of time in each time zone, so a mark keeps the zone the
/// owner saw the day in. `timeZone` is nil for a mark written before zones were stored (schema 1);
/// such a mark covers the day in every zone in use, from 14 hours before its UTC start to 14 hours
/// after its UTC end, so travel can never make a recording on that day shareable.
public struct PrivateDayMark: Codable, Sendable, Hashable {
    public var day: String
    /// A time zone identifier, such as `America/Chicago`.
    public var timeZone: String?

    public init(day: String, timeZone: String?) {
        self.day = day
        self.timeZone = timeZone
    }

    /// The widest a UTC offset gets in either direction, used for a mark without a usable zone.
    public static let widestOffset: TimeInterval = 14 * 3600

    /// The stretches of time this mark covers, judged now in `current`: the day in the zone it was
    /// marked in, and the day in the current zone, which is the day the screens show as Private. A mark
    /// with no zone, or a zone this iPhone does not know, covers the day in every zone instead. Nil
    /// when the day cannot be read, which callers treat as covering everything.
    public func intervals(current: TimeZone) -> [DateInterval]? {
        guard let utc = Self.interval(of: day, in: TimeZone(identifier: "UTC")!) else { return nil }
        guard let identifier = timeZone, let zone = TimeZone(identifier: identifier),
              let marked = Self.interval(of: day, in: zone) else {
            return [DateInterval(start: utc.start.addingTimeInterval(-Self.widestOffset),
                                 end: utc.end.addingTimeInterval(Self.widestOffset))]
        }
        guard let shown = Self.interval(of: day, in: current) else { return nil }
        return marked == shown ? [marked] : [marked, shown]
    }

    /// A `yyyy-MM-dd` day from its first instant to the next day's, in a zone. On a day whose midnight
    /// a clock change skips, it starts at the first instant that exists (01:00) and still ends at the
    /// next midnight.
    public static func interval(of day: String, in zone: TimeZone) -> DateInterval? {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let components = DateComponents(year: parts[0], month: parts[1], day: parts[2])
        guard let start = calendar.date(from: components) else { return nil }
        let read = calendar.dateComponents([.year, .month, .day], from: start)
        // A date such as 2026-02-30 rolls over to March, so it is no day at all.
        guard read.year == parts[0], read.month == parts[1], read.day == parts[2] else { return nil }
        return calendar.dateInterval(of: .day, for: start)
    }
}

/// The owner's Private marks on days and recordings (docs/keeper-ai-design.md §4.3, phase 2b).
///
/// Stored in `Assistant Library/private-marks.json`, which is backed up with the rest of the folder.
/// A day is a `yyyy-MM-dd` name with the time zone it was marked in (`PrivateDayMark`). A recording is
/// its stable Keeper ID. Changing a mark bumps `AssistantLibrary.settingsRevision`, so a gate decision
/// or a hand-off composed before the change is no longer current.
public struct PrivateMarkSet: Sendable, Equatable {
    /// Schema 2 stores each day with its time zone. Schema 1 files, with bare day names, are still
    /// read; their days get no zone and cover the day in every zone.
    public static let schema = 2
    public var dayMarks: Set<PrivateDayMark>
    public var recordings: Set<String>

    public init(dayMarks: Set<PrivateDayMark> = [], recordings: Set<String> = []) {
        self.dayMarks = dayMarks
        self.recordings = recordings
    }

    /// Days with no zone, as a schema 1 file holds them.
    public init(days: Set<String>, recordings: Set<String> = []) {
        self.init(dayMarks: Set(days.map { PrivateDayMark(day: $0, timeZone: nil) }), recordings: recordings)
    }

    /// The marked day names, whatever zone each was marked in. The screens show these days as Private.
    public var days: Set<String> { Set(dayMarks.map(\.day)) }

    public var isEmpty: Bool { dayMarks.isEmpty && recordings.isEmpty }

    /// Adds every mark of `other`.
    public mutating func formUnion(_ other: PrivateMarkSet) {
        dayMarks.formUnion(other.dayMarks)
        recordings.formUnion(other.recordings)
    }

    /// Whether a day name is one Keeper writes: four, two and two ASCII digits naming a real date.
    public static func isDay(_ day: String) -> Bool {
        let parts = day.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.map(\.count) == [4, 2, 2],
              parts.allSatisfy({ $0.allSatisfy { $0.isASCII && $0.isNumber } }) else { return false }
        return PrivateDayMark.interval(of: day, in: TimeZone(identifier: "UTC")!) != nil
    }

    /// Whether an ID has the form Keeper gives every recording (`PendantAudio.Recording.id`):
    /// `device:session:epoch:page:packet`, where the device and epoch are 1 to 80 ASCII letters, digits
    /// or hyphens (`PageScope`), the session and page are unsigned 32-bit numbers, and the packet offset
    /// is a non-negative number, all written without signs, spaces or leading zeros. Anything else, a
    /// trailing space included, names no recording, so a mark on it would protect nothing.
    public static func isRecordingID(_ id: String) -> Bool {
        guard id.utf8.count <= 512 else { return false }
        let parts = id.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 5 else { return false }
        func isName(_ part: Substring) -> Bool {
            !part.isEmpty && part.utf8.count <= 80 && part.utf8.allSatisfy {
                (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45
            }
        }
        func isCanonical<Number: FixedWidthInteger>(_ part: Substring, as type: Number.Type) -> Bool {
            guard !part.isEmpty, part.utf8.allSatisfy({ (48...57).contains($0) }), let value = Number(part) else { return false }
            return String(value) == part
        }
        return isName(parts[0]) && isCanonical(parts[1], as: UInt32.self) && isName(parts[2])
            && isCanonical(parts[3], as: UInt32.self) && isCanonical(parts[4], as: Int.self)
    }

    /// Whether a stored zone name has the shape of a time zone identifier: 1 to 64 ASCII letters,
    /// digits and `/ _ + -`. A well-formed name this iPhone does not know is still accepted, and its
    /// mark then covers the day in every zone.
    public static func isTimeZoneID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 64
            && id.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "/_+-".unicodeScalars.contains($0)) }
    }

    /// Whether every day, zone and recording passes the rules the write API applies.
    public var isValid: Bool {
        dayMarks.allSatisfy { Self.isDay($0.day) && ($0.timeZone.map(Self.isTimeZoneID) ?? true) }
            && recordings.allSatisfy(Self.isRecordingID)
    }

    /// Every stretch of time a day mark covers, judged now in `current`. Nil when a mark cannot be
    /// read, which callers treat as covering everything.
    public func coveredIntervals(current: TimeZone) -> [DateInterval]? {
        var result: [DateInterval] = []
        for mark in dayMarks {
            guard let intervals = mark.intervals(current: current) else { return nil }
            result += intervals
        }
        return result
    }
}

/// The wall-clock span of each recording's transcript: from its first passage's start to its last
/// passage's end, as absolute times, so no time zone is involved. Keeper answers from the transcript
/// library. A recording it cannot place is left out of the answer, and the source check then counts
/// it as Private whenever any day is marked.
public protocol RecordingSpans: Sendable {
    func spans(of recordingIDs: Set<String>) async -> [String: DateInterval]
}

/// A fixed answer, for tests and previews.
public struct FixedRecordingSpans: RecordingSpans {
    public var spans: [String: DateInterval]
    public init(_ spans: [String: DateInterval]) { self.spans = spans }
    public func spans(of recordingIDs: Set<String>) async -> [String: DateInterval] { spans.filter { recordingIDs.contains($0.key) } }
}

/// The marks as stored in Assistant Library, read again on every call so the answer is the marks as
/// they stand at that moment (§4.3). Replaces 1b's `EveryRecordingPrivate` in the app's gate.
///
/// A recording is Private when it is marked, or when its transcript's span overlaps any stretch of
/// time a marked day covers (`PrivateDayMark.intervals`): a passage that runs past midnight makes its
/// recording Private if either day is marked. When any day is marked, a recording whose span is
/// unknown counts as Private. A marks file that cannot be read makes every recording Private, so a
/// damaged file never lets text out. The spans are read on every call too, so a passage transcribed
/// after a hand-off was composed is judged when the hand-off is released.
public struct StoredPrivacyMarks: PrivacyMarks {
    public let library: AssistantLibrary
    public let recordingSpans: any RecordingSpans
    public let timeZone: @Sendable () -> TimeZone
    public let pending: PendingPrivateMarks?

    public init(library: AssistantLibrary, recordingSpans: any RecordingSpans,
                timeZone: @escaping @Sendable () -> TimeZone = { .current }, pending: PendingPrivateMarks? = nil) {
        self.library = library
        self.recordingSpans = recordingSpans
        self.timeZone = timeZone
        self.pending = pending
    }

    public func privateRecordings(among ids: Set<String>) async -> Set<String> {
        // An ID that is not a Keeper recording ID could never be marked, so it counts as Private.
        let invalid = ids.filter { !PrivateMarkSet.isRecordingID($0) }
        guard var marks = try? library.loadPrivateMarks() else { return ids }
        // Marks the owner has made that are still being written count already (`PendingPrivateMarks`).
        if let pending { marks.formUnion(pending.snapshot) }
        let found = await Self.privateRecordings(among: ids.subtracting(invalid), marks: marks,
                                                 recordingSpans: recordingSpans, timeZone: timeZone())
        return found.union(invalid)
    }

    static func privateRecordings(among ids: Set<String>, marks: PrivateMarkSet, recordingSpans: any RecordingSpans,
                                  timeZone: TimeZone) async -> Set<String> {
        var result = ids.intersection(marks.recordings)
        let rest = ids.subtracting(result)
        guard !marks.dayMarks.isEmpty, !rest.isEmpty else { return result }
        guard let covered = marks.coveredIntervals(current: timeZone) else { return ids }
        let known = await recordingSpans.spans(of: rest)
        for id in rest {
            guard let span = known[id] else {
                result.insert(id)
                continue
            }
            if covered.contains(where: { Self.overlaps(span, $0) }) { result.insert(id) }
        }
        return result
    }

    /// A span touching a day's stretch anywhere, its first instant included, overlaps it.
    static func overlaps(_ span: DateInterval, _ day: DateInterval) -> Bool {
        span.start < day.end && span.end >= day.start
    }
}

/// Private marks the owner has made that are not yet in `private-marks.json`. A tap queues the write;
/// until it lands, an export checked in between would see the old file and the old revision. The app
/// adds each new mark here at the moment of the tap and removes it once its write has finished (and
/// bumped the revision), and `StoredPrivacyMarks` counts these marks as well as the file's. Only
/// marking is held here: a pending unmark changes nothing until it is written, so this can only make
/// more recordings Private, never fewer.
public final class PendingPrivateMarks: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [UUID: PrivateMarkSet] = [:]
    private var counter: UInt64 = 0

    public init() {}

    /// Holds marks until `finish` is called with the returned token.
    public func begin(_ marks: PrivateMarkSet) -> UUID {
        let token = UUID()
        lock.withLock {
            entries[token] = marks
            counter &+= 1
        }
        return token
    }

    /// Drops a held mark once its write has finished, whether it succeeded or not.
    public func finish(_ token: UUID) {
        lock.withLock {
            entries[token] = nil
            counter &+= 1
        }
    }

    /// Every held mark.
    public var snapshot: PrivateMarkSet {
        lock.withLock { entries.values.reduce(into: PrivateMarkSet()) { $0.formUnion($1) } }
    }

    /// Changes whenever a mark is held or dropped. Adding it to a revision makes a hand-off composed
    /// before a tap stale even while the write is queued.
    public var generation: UInt64 { lock.withLock { counter } }

    public var isEmpty: Bool { lock.withLock { entries.isEmpty } }
}

/// One piece of text about to leave the phone, with the recordings it came from. Text with no known
/// source has an empty set and counts as Private (§4.3).
public struct SourcedItem<Value: Sendable>: Sendable {
    public var sources: Set<String>
    public var value: Value

    public init(sources: Set<String>, value: Value) {
        self.sources = sources
        self.value = value
    }
}

/// The shared source check (§4.3). Every path that sends or hands off recording text calls it: the
/// hand-off to another app, the Shortcuts actions, and from phase 3a the retrieval layer. It reads the
/// Private marks once, as they stand now, for every source of every item.
public enum SourceCheck {
    public struct Result<Value: Sendable>: Sendable {
        /// The items allowed to leave, in their original order.
        public var allowed: [SourcedItem<Value>]
        /// How many items were left out because a source is Private or no source is known.
        public var leftOut: Int
        /// The Private recordings among the items' sources.
        public var privateRecordings: Set<String>
        /// Every recording behind the allowed items.
        public var allowedSources: Set<String> { allowed.reduce(into: Set<String>()) { $0.formUnion($1.sources) } }
    }

    /// An item is left out when it has no source, when any source is Private, or when any source is
    /// not a recording ID Keeper could mark (`PrivateMarkSet.isRecordingID`). Such an ID could never
    /// be marked, so it is treated as Private.
    public static func filter<Value: Sendable>(_ items: [SourcedItem<Value>], marks: any PrivacyMarks) async -> Result<Value> {
        let everySource = items.reduce(into: Set<String>()) { $0.formUnion($1.sources) }
        let invalid = everySource.filter { !PrivateMarkSet.isRecordingID($0) }
        let valid = everySource.subtracting(invalid)
        let privateIDs = (valid.isEmpty ? [] : await marks.privateRecordings(among: valid)).union(invalid)
        var allowed: [SourcedItem<Value>] = []
        var leftOut = 0
        for item in items {
            if item.sources.isEmpty || !item.sources.isDisjoint(with: privateIDs) {
                leftOut += 1
            } else {
                allowed.append(item)
            }
        }
        return Result(allowed: allowed, leftOut: leftOut, privateRecordings: privateIDs)
    }

    /// The gate's view of a set of items: their recordings, or unknown when any item has no source.
    public static func textSources<Value>(of items: [SourcedItem<Value>]) -> TextSources {
        guard !items.isEmpty else { return .ownerTextOnly }
        guard items.allSatisfy({ !$0.sources.isEmpty }) else { return .unknown }
        return .recordings(items.reduce(into: Set<String>()) { $0.formUnion($1.sources) })
    }
}
