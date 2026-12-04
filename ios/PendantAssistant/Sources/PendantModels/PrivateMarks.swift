import Foundation

// The Private marks (docs/keeper-ai-design.md §4.3, phase 2b).
//
// The check compares stable inputs only: absolute times stored with each day mark, archive positions
// (page, packet) stored with each recording mark, and for each transcript the archive audio it was made
// from and the wall-clock span of its pages in the current archive index. It never reads a time zone, never maps
// a transcript to the recording that holds its ID now, and never uses an archive index that may be out
// of date: when an answer is uncertain, the transcript counts as Private, and while a day is marked and
// the index is not current, exports are refused.

/// One Private day: the absolute stretch of time the owner saw listed under that day, with the day's
/// name and time zone for display.
///
/// Keeper stores `start` and `end`, the interval the day's passages were grouped by when the owner
/// turned the switch on, so the mark keeps covering exactly those hours wherever the iPhone is later.
/// Older marks have no interval: a mark with a zone covers the day in that zone, and a mark with no
/// zone (schema 1) or a zone this iPhone does not know covers the date in every zone in use, from
/// 14 hours before its UTC start to 14 hours after its UTC end. A mark with no zone always covers every
/// zone; a stored interval on such a mark makes the whole file unreadable.
public struct PrivateDayMark: Codable, Sendable, Hashable {
    public var day: String
    /// A time zone identifier, such as `America/Chicago`.
    public var timeZone: String?
    /// The first instant of the day as it was listed. Absent from marks made before intervals were stored.
    public var start: Date?
    /// The first instant after the day as it was listed.
    public var end: Date?

    public init(day: String, timeZone: String?) {
        self.day = day
        self.timeZone = timeZone
    }

    /// A mark for the day as it was listed: `shown` is the absolute interval its passages were grouped by.
    public init(day: String, timeZone: String, shown: DateInterval) {
        self.day = day
        self.timeZone = timeZone
        start = shown.start
        end = shown.end
    }

    /// The widest a UTC offset gets in either direction, used for a mark without a usable interval or zone.
    public static let widestOffset: TimeInterval = 14 * 3600
    /// The longest a listed day can be. A day with a clock change is 23 or 25 hours.
    public static let longestDay: TimeInterval = 27 * 3600

    /// The day's name in UTC widened by `widestOffset` on each side: every zone's version of the date.
    public static func everyZone(_ day: String) -> DateInterval? {
        guard let utc = interval(of: day, in: TimeZone(identifier: "UTC")!) else { return nil }
        return DateInterval(start: utc.start.addingTimeInterval(-widestOffset), end: utc.end.addingTimeInterval(widestOffset))
    }

    /// The listed interval, if this mark has a zone and an interval that is usable.
    public var shown: DateInterval? {
        guard timeZone != nil, let start, let end, start.timeIntervalSinceReferenceDate.isFinite,
              end.timeIntervalSinceReferenceDate.isFinite, end > start, end.timeIntervalSince(start) <= Self.longestDay,
              let every = Self.everyZone(day), start >= every.start, end <= every.end else { return nil }
        return DateInterval(start: start, end: end)
    }

    /// The stretch of time this mark covers. It depends only on what is stored: the listed interval,
    /// else the day in its stored zone, else every zone's version of the date. Nil when the day cannot
    /// be read, which callers treat as covering everything.
    public var covered: DateInterval? {
        if let shown { return shown }
        if let identifier = timeZone, let zone = TimeZone(identifier: identifier), let day = Self.interval(of: day, in: zone) {
            return day
        }
        return Self.everyZone(day)
    }

    /// Whether the stored interval, if any, is well formed: both ends or neither, a usable interval,
    /// and only on a mark with a zone.
    var hasValidInterval: Bool {
        switch (start, end) {
        case (nil, nil): true
        case (.some, .some): timeZone != nil && shown != nil
        default: false
        }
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

/// A point in one device session's audio: an archive page and a packet within it. Keeper's recording
/// IDs (`PendantAudio.Recording.id`, `device:session:epoch:page:packet`) name the position a recording
/// starts at; a recording longer than an hour is split mid-page, so two recordings can share a page and
/// only the packet tells them apart.
public struct PagePosition: Codable, Hashable, Comparable, Sendable {
    public var page: UInt32
    public var packet: UInt32

    /// A packet number after every packet of a page: `(page, endOfPage)` ends a range with the whole page.
    public static let endOfPage = UInt32.max

    public init(page: UInt32, packet: UInt32) {
        self.page = page
        self.packet = packet
    }

    public static func < (lhs: PagePosition, rhs: PagePosition) -> Bool {
        (lhs.page, lhs.packet) < (rhs.page, rhs.packet)
    }

    /// The end of a page as the start of the next, which is the same boundary. The last page keeps its end.
    var canonical: PagePosition {
        packet == Self.endOfPage && page != .max ? PagePosition(page: page + 1, packet: 0) : self
    }
}

/// A stretch of audio in one device session and sequence epoch, from `start` up to but not including
/// `end`: what a recording or a transcript is made of. Positions, unlike IDs and recording boundaries,
/// never change when Keeper regroups recordings, so the marks and the check use positions only. A
/// range whose end packet was not recorded ends with its whole last page (`PagePosition.endOfPage`),
/// which can only cover more.
public struct RecordingRange: Codable, Hashable, Sendable {
    public let device: String
    public let session: UInt32
    public let epoch: String
    public let start: PagePosition
    public let end: PagePosition

    /// The end of a page and the start of the next are the same boundary; both are kept as the start
    /// of the next page, so the same audio is always the same range.
    public init(device: String, session: UInt32, epoch: String, start: PagePosition, end: PagePosition) {
        self.device = device
        self.session = session
        self.epoch = epoch
        self.start = start.canonical
        self.end = end.canonical
    }

    private enum CodingKeys: String, CodingKey { case device, session, epoch, start, end }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(device: try values.decode(String.self, forKey: .device), session: try values.decode(UInt32.self, forKey: .session),
                  epoch: try values.decode(String.self, forKey: .epoch), start: try values.decode(PagePosition.self, forKey: .start),
                  end: try values.decode(PagePosition.self, forKey: .end))
    }

    /// Whole pages, from the start of `first` to the end of `last`.
    public static func pages(device: String, session: UInt32, epoch: String, first: UInt32, last: UInt32) -> RecordingRange {
        RecordingRange(device: device, session: session, epoch: epoch, start: PagePosition(page: first, packet: 0),
                       end: PagePosition(page: last, packet: PagePosition.endOfPage))
    }

    /// From the position a recording ID names to `end`, or to the end of its first page when `end` is
    /// nil. Nil for an ID that is not a Keeper recording ID, or an end before the start.
    public init?(recordingID id: String, end: PagePosition? = nil) {
        guard PrivateMarkSet.isRecordingID(id) else { return nil }
        let parts = id.split(separator: ":", omittingEmptySubsequences: false)
        guard let session = UInt32(parts[1]), let page = UInt32(parts[3]), let packet = UInt32(parts[4]) else { return nil }
        let start = PagePosition(page: page, packet: packet)
        let end = end ?? PagePosition(page: page, packet: PagePosition.endOfPage)
        guard start < end else { return nil }
        self.init(device: String(parts[0]), session: session, epoch: String(parts[2]), start: start, end: end)
    }

    /// The same start through the end of the session: what a mark or transcript whose end is not known
    /// may cover.
    public var throughEndOfSession: RecordingRange {
        RecordingRange(device: device, session: session, epoch: epoch, start: start,
                       end: PagePosition(page: .max, packet: PagePosition.endOfPage))
    }

    /// The first and last pages holding any of this range's audio.
    public var firstPage: UInt32 { start.page }
    public var lastPage: UInt32 { end.packet == 0 && end.page > start.page ? end.page - 1 : end.page }

    public func sameScope(_ other: RecordingRange) -> Bool {
        device == other.device && session == other.session && epoch == other.epoch
    }

    public func overlaps(_ other: RecordingRange) -> Bool {
        sameScope(other) && start < other.end && other.start < end
    }

    public func contains(_ other: RecordingRange) -> Bool {
        sameScope(other) && start <= other.start && other.end <= end
    }

    /// This range without `other`'s audio: nothing, one range, or two either side of it.
    public func subtracting(_ other: RecordingRange) -> [RecordingRange] {
        guard overlaps(other) else { return [self] }
        var parts: [RecordingRange] = []
        if start < other.start {
            parts.append(RecordingRange(device: device, session: session, epoch: epoch, start: start, end: other.start))
        }
        if other.end < end {
            parts.append(RecordingRange(device: device, session: session, epoch: epoch, start: other.end, end: end))
        }
        return parts
    }

    /// Whether the device and epoch are names Keeper writes (`PageScope`) and the range is not empty.
    public var isValid: Bool {
        func isName(_ part: String) -> Bool {
            !part.isEmpty && part.utf8.count <= 80 && part.utf8.allSatisfy {
                (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45
            }
        }
        return isName(device) && isName(epoch) && start < end
    }

    var scopeKey: String { "\(device):\(session):\(epoch)" }

    /// The same audio as the fewest ranges: overlapping or touching ranges in one scope are joined.
    public static func merged(_ ranges: some Sequence<RecordingRange>) -> Set<RecordingRange> {
        var result: Set<RecordingRange> = []
        for (_, scoped) in Dictionary(grouping: ranges, by: \.scopeKey) {
            let sorted = scoped.sorted { ($0.start, $0.end) < ($1.start, $1.end) }
            var current = sorted[0]
            for range in sorted.dropFirst() {
                if range.start <= current.end {
                    current = RecordingRange(device: current.device, session: current.session, epoch: current.epoch,
                                             start: current.start, end: max(current.end, range.end))
                } else {
                    result.insert(current)
                    current = range
                }
            }
            result.insert(current)
        }
        return result
    }
}

/// The owner's Private marks on days and recordings.
///
/// Stored in `Assistant Library/private-marks.json`, which is backed up with the rest of the folder.
/// A day mark keeps the interval it was listed with (`PrivateDayMark`). A recording mark is the page
/// range of the recording the owner marked (`recordingRanges`, kept as the fewest runs), so it covers the
/// same audio however Keeper groups recordings later. Turning a recording off removes only that
/// recording's pages. Changing a mark bumps `AssistantLibrary.settingsRevision`.
public struct PrivateMarkSet: Sendable, Equatable {
    /// Schema 4 stores recording marks as position ranges. Schemas 1 to 3 are still read.
    public static let schema = 4
    public var dayMarks: Set<PrivateDayMark>
    /// Marked audio, as the fewest ranges.
    public private(set) var recordingRanges: Set<RecordingRange>

    public init(dayMarks: Set<PrivateDayMark> = [], recordingRanges: [RecordingRange] = []) {
        self.dayMarks = dayMarks
        self.recordingRanges = RecordingRange.merged(recordingRanges)
    }

    /// Days with no zone, as a schema 1 file holds them.
    public init(days: Set<String>, recordingRanges: [RecordingRange] = []) {
        self.init(dayMarks: Set(days.map { PrivateDayMark(day: $0, timeZone: nil) }), recordingRanges: recordingRanges)
    }

    /// The marked day names, whatever interval each was marked with.
    public var days: Set<String> { Set(dayMarks.map(\.day)) }

    public var isEmpty: Bool { dayMarks.isEmpty && recordingRanges.isEmpty }

    /// Adds every mark of `other`.
    public mutating func formUnion(_ other: PrivateMarkSet) {
        dayMarks.formUnion(other.dayMarks)
        recordingRanges = RecordingRange.merged(recordingRanges.union(other.recordingRanges))
    }

    /// Marks a recording's audio.
    public mutating func mark(_ range: RecordingRange) {
        recordingRanges = RecordingRange.merged(recordingRanges.union([range]))
    }

    /// Removes exactly this audio from every recording mark; the rest stays marked, a shared page included.
    public mutating func unmark(_ range: RecordingRange) {
        recordingRanges = RecordingRange.merged(recordingRanges.flatMap { $0.subtracting(range) })
    }

    /// Whether this set already holds every mark of `other`: each day mark, and all of each range.
    public func contains(_ other: PrivateMarkSet) -> Bool {
        other.dayMarks.isSubset(of: dayMarks)
            && other.recordingRanges.allSatisfy { run in recordingRanges.contains { $0.contains(run) } }
    }

    /// Whether the day as it is listed (`shown`) is wholly covered by a mark on that day name. The
    /// Private switch shows this, so it is on exactly when the listed hours are covered.
    public func covers(day: String, shown: DateInterval) -> Bool {
        dayMarks.contains { Self.mark($0, onDay: day, covers: shown) }
    }

    /// Removes the marks on a day name that cover the day as listed (`shown`): the marks that make its
    /// switch show on. Marks on the same name made as listed in another zone stay.
    public mutating func unmarkDay(_ day: String, covering shown: DateInterval) {
        dayMarks = dayMarks.filter { !Self.mark($0, onDay: day, covers: shown) }
    }

    static func mark(_ mark: PrivateDayMark, onDay day: String, covers shown: DateInterval) -> Bool {
        mark.day == day && (mark.covered.map { $0.start <= shown.start && shown.end <= $0.end } ?? true)
    }

    /// Whether any marked audio lies in `range`.
    public func covers(range: RecordingRange) -> Bool {
        recordingRanges.contains { $0.overlaps(range) }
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
    /// is an unsigned 32-bit number, all written without signs, spaces or leading zeros. Anything else, a
    /// trailing space included, names no recording.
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
            && isCanonical(parts[3], as: UInt32.self) && isCanonical(parts[4], as: UInt32.self)
    }

    /// Whether a stored zone name has the shape of a time zone identifier: 1 to 64 ASCII letters,
    /// digits and `/ _ + -`. A well-formed name this iPhone does not know is still accepted, and its
    /// mark then covers the date in every zone unless it has an interval.
    public static func isTimeZoneID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 64
            && id.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "/_+-".unicodeScalars.contains($0)) }
    }

    /// Whether every day, zone, interval and range passes the rules the write API applies.
    public var isValid: Bool {
        dayMarks.allSatisfy { Self.isDay($0.day) && ($0.timeZone.map(Self.isTimeZoneID) ?? true) && $0.hasValidInterval }
            && recordingRanges.allSatisfy(\.isValid)
    }

    /// Every stretch of time the day marks cover. Nil when a mark cannot be read, which callers treat
    /// as covering everything. No time zone is read: each mark's stretch is fixed by what it stores.
    public var coveredIntervals: [DateInterval]? {
        var result: [DateInterval] = []
        for mark in dayMarks {
            guard let interval = mark.covered else { return nil }
            result.append(interval)
        }
        return result
    }
}

/// What a saved transcript says about its source: the archive audio it was made from
/// (`Transcript.knownSourceAudio`) and the span of its own times (`Transcript.coveredSpan`).
public struct TranscriptSource: Sendable, Equatable {
    /// The audio the transcript was made from. When `endKnown` is false, only its start is known.
    public var range: RecordingRange
    /// False for a transcript saved without its last page. Such a transcript counts as covering
    /// everything after its start in its session.
    public var endKnown: Bool
    public var span: DateInterval?

    public init(range: RecordingRange, endKnown: Bool, span: DateInterval?) {
        self.range = range
        self.endKnown = endKnown
        self.span = span
    }

    /// What the ID alone says, for a transcript that cannot be read: its start, end unknown.
    public static func unknown(_ id: String) -> TranscriptSource? {
        RecordingRange(recordingID: id).map { TranscriptSource(range: $0, endKnown: false, span: nil) }
    }
}

/// Reads what each saved transcript says about its source. Keeper's answer comes from the transcript
/// library. A transcript left out of the answer is judged by its ID alone (`TranscriptSource.unknown`).
public protocol TranscriptSourceReader: Sendable {
    func sources(of recordingIDs: Set<String>) async -> [String: TranscriptSource]
}

/// A fixed answer, for tests and previews.
public struct FixedTranscriptSources: TranscriptSourceReader {
    public var sources: [String: TranscriptSource]
    public init(_ sources: [String: TranscriptSource]) { self.sources = sources }
    public func sources(of recordingIDs: Set<String>) async -> [String: TranscriptSource] {
        sources.filter { recordingIDs.contains($0.key) }
    }
}

/// The wall-clock span of each archive page, from one scan of the archive (`Recording.pageSpans`).
public struct ArchivePageClock: Sendable {
    public struct Page: Sendable, Equatable {
        public var device: String
        public var session: UInt32
        public var epoch: String
        public var page: UInt32
        public var span: DateInterval

        public init(device: String, session: UInt32, epoch: String, page: UInt32, span: DateInterval) {
            self.device = device
            self.session = session
            self.epoch = epoch
            self.page = page
            self.span = span
        }
    }

    private struct Entry: Sendable {
        var page: UInt32
        var span: DateInterval
    }

    private var byScope: [String: [Entry]] = [:]

    public init(pages: [Page]) {
        for page in pages {
            byScope["\(page.device):\(page.session):\(page.epoch)", default: []].append(Entry(page: page.page, span: page.span))
        }
        for key in byScope.keys { byScope[key]?.sort { $0.page < $1.page } }
    }

    /// The span of every page holding audio of `range`, from the earliest start to the latest end. Nil unless the run's
    /// first and last pages are both in the archive: a transcript's pages were all present when it was
    /// made, so a missing end page means this scan cannot place it.
    public func span(of range: RecordingRange) -> DateInterval? {
        let first = range.firstPage
        let last = range.lastPage
        guard let entries = byScope[range.scopeKey], !entries.isEmpty else { return nil }
        var low = 0
        var high = entries.count
        while low < high {
            let middle = (low + high) / 2
            if entries[middle].page < first { low = middle + 1 } else { high = middle }
        }
        guard low < entries.count, entries[low].page == first else { return nil }
        var start = entries[low].span.start
        var end = entries[low].span.end
        var lastSeen = entries[low].page
        var index = low
        while index < entries.count, entries[index].page <= last {
            start = min(start, entries[index].span.start)
            end = max(end, entries[index].span.end)
            lastSeen = entries[index].page
            index += 1
        }
        guard lastSeen == last else { return nil }
        return DateInterval(start: start, end: end)
    }
}

/// The archive's page clock as of the latest scan, and whether it is current.
///
/// Each scan takes a number when it starts (`beginScan`), so a scan that started earlier can never
/// publish over one that started later. `archiveDidChange` marks the clock out of date at once; only a
/// scan that started after the last change makes it current again. A scan that fails or is cancelled
/// (`scanFailed`) drops any clock from an earlier scan, so a failure never leaves older data current.
/// Until a first scan has published, and whenever the clock is out of date, `current` is nil.
public final class ArchivePageIndex: @unchecked Sendable {
    public struct Scan: Sendable, Equatable {
        public let generation: UInt64
        let changes: UInt64
    }

    private let lock = NSLock()
    private var scans: UInt64 = 0
    private var changes: UInt64 = 0
    private var published: (scan: Scan, clock: ArchivePageClock)?
    /// Scans numbered up to here may no longer publish: a scan at least this new failed.
    private var failedThrough: UInt64 = 0

    public init() {}

    /// Call before a scan reads the archive.
    public func beginScan() -> Scan {
        lock.withLock {
            scans += 1
            return Scan(generation: scans, changes: changes)
        }
    }

    /// Call as soon as the archive is known to have changed.
    public func archiveDidChange() {
        lock.withLock { changes += 1 }
    }

    /// Publishes a scan's clock unless a scan that started later has already published. Returns
    /// whether it was taken.
    @discardableResult
    public func publish(_ clock: ArchivePageClock, from scan: Scan) -> Bool {
        lock.withLock {
            if scan.generation <= failedThrough { return false }
            if let published, published.scan.generation >= scan.generation { return false }
            published = (scan, clock)
            return true
        }
    }

    /// Call when a scan failed or was cancelled. A clock from an earlier scan is dropped, and no scan
    /// that started before this one may publish, so the index is not current until a later scan does.
    public func scanFailed(_ scan: Scan) {
        lock.withLock {
            failedThrough = max(failedThrough, scan.generation)
            if let published, published.scan.generation < scan.generation { self.published = nil }
        }
    }

    /// The clock, if a scan has published and the archive has not changed since that scan started.
    public var current: ArchivePageClock? {
        lock.withLock {
            guard let published, published.scan.changes == changes else { return nil }
            return published.clock
        }
    }
}

/// The marks as stored in Assistant Library, read again on every call so the answer is the marks as
/// they stand at that moment (§4.3), together with any mark the owner has made whose write has not
/// yet landed (`PendingPrivateMarks`).
///
/// A transcript is Private when its own source audio overlaps any marked range (when its end is not
/// known: when any marked range in its session reaches its first position or later), or when any day
/// is marked and the wall-clock span of its pages in the current archive index, joined with its own
/// times, overlaps a day mark's stretch. Whenever that span cannot be known (no current index, pages
/// the index does not hold, an unknown last page) and a day is marked, it is Private, and
/// `unavailable` tells callers to refuse with a message. An ID that is not a Keeper recording ID counts
/// as Private. A marks file that cannot be read makes every recording Private. No time zone is read.
public struct StoredPrivacyMarks: PrivacyMarks {
    public let library: AssistantLibrary
    public let transcripts: any TranscriptSourceReader
    public let archive: ArchivePageIndex
    public let pending: PendingPrivateMarks

    /// The refusal while the archive index is not current and a day is marked.
    public static let stillChecking = "Keeper is still checking new recordings. Try again in a moment."

    public init(library: AssistantLibrary, transcripts: any TranscriptSourceReader, archive: ArchivePageIndex,
                pending: PendingPrivateMarks = PendingPrivateMarks()) {
        self.library = library
        self.transcripts = transcripts
        self.archive = archive
        self.pending = pending
    }

    public func privateRecordings(among ids: Set<String>) async -> Set<String> {
        let invalid = ids.filter { !PrivateMarkSet.isRecordingID($0) }
        guard var marks = try? library.loadPrivateMarks() else { return ids }
        marks.formUnion(pending.snapshot)
        let valid = ids.subtracting(invalid)
        guard !marks.isEmpty, !valid.isEmpty else { return invalid }
        let sources = await transcripts.sources(of: valid)
        return Self.privateRecordings(among: valid, marks: marks, sources: sources, clock: archive.current).union(invalid)
    }

    public func unavailable() async -> String? {
        guard var marks = try? library.loadPrivateMarks() else { return nil }
        marks.formUnion(pending.snapshot)
        return !marks.dayMarks.isEmpty && archive.current == nil ? Self.stillChecking : nil
    }

    /// The check itself, on what was read. `clock` is nil when the archive index is not current.
    public static func privateRecordings(among ids: Set<String>, marks: PrivateMarkSet, sources: [String: TranscriptSource],
                                         clock: ArchivePageClock?) -> Set<String> {
        guard !marks.isEmpty else { return [] }
        let covered = marks.coveredIntervals
        var result: Set<String> = []
        for id in ids {
            guard let source = sources[id] ?? TranscriptSource.unknown(id) else {
                result.insert(id)
                continue
            }
            let range = source.endKnown ? source.range : source.range.throughEndOfSession
            if marks.covers(range: range) {
                result.insert(id)
                continue
            }
            guard !marks.dayMarks.isEmpty else { continue }
            guard source.endKnown, let covered, let clock, var span = clock.span(of: source.range) else {
                result.insert(id)
                continue
            }
            if let own = source.span {
                span = DateInterval(start: min(span.start, own.start), end: max(span.end, own.end))
            }
            if covered.contains(where: { overlaps(span, $0) }) { result.insert(id) }
        }
        return result
    }

    /// A span touching a day's stretch anywhere, its first instant included, overlaps it.
    static func overlaps(_ span: DateInterval, _ day: DateInterval) -> Bool {
        span.start < day.end && span.end >= day.start
    }

    /// The revision a gate decision and a model list are bound to: the persisted settings revision,
    /// which every write of the marks bumps. `AssistantLibrary.loadCatalog` stamps providers with the
    /// same value, so a mark change makes both stale together and they agree again after a reload.
    public var settingsRevision: @Sendable () -> UInt64 {
        { [library] in library.settingsRevision }
    }

    /// The revision hand-off text and Shortcuts results are bound to: the settings revision plus the
    /// generation of marks still being written, so text composed before a tap is stale at once. Never
    /// used for model lists or gate decisions, whose revision must match `loadCatalog`'s.
    public var handoffRevision: @Sendable () -> UInt64 {
        { [library, pending] in library.settingsRevision &+ pending.generation }
    }

    /// The outbound gate for these marks, bound to `settingsRevision`, with the generation of marks still
    /// being written as its holds counter, so a decision taken before a Private tap is no longer current.
    public func outboundGate(policies: @escaping @Sendable () async -> [Feature: FeaturePolicy]) -> OutboundGate {
        OutboundGate(policies: policies, marks: self, revision: settingsRevision, holds: { [pending] in pending.generation })
    }
}

/// Private marks the owner has made that the marks file may not hold. A tap queues the write; until it
/// lands, the file and the revision are unchanged. The app holds each new mark here, under a key for
/// the switch it came from, at the moment of the tap. A hold stays until a read of the file, started
/// after that switch's write finished, shows the file holds the mark (`settle`), or the owner turns the
/// switch off (`release`, `releaseDay`, `subtract`). A failed write keeps its hold for the rest of the
/// process, so the recording stays Private while the owner is told the mark was not saved. Holds are
/// never written anywhere: they end with the process. Only marking is held.
public final class PendingPrivateMarks: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: PrivateMarkSet] = [:]
    private var counter: UInt64 = 0

    public init() {}

    /// Holds marks under a switch's key, replacing any earlier hold under it.
    public func hold(_ marks: PrivateMarkSet, key: String) {
        lock.withLock {
            entries[key] = marks
            counter &+= 1
        }
    }

    /// Drops the hold under a key: the owner turned that switch off.
    public func release(key: String) {
        lock.withLock {
            guard entries.removeValue(forKey: key) != nil else { return }
            counter &+= 1
        }
    }

    /// Drops every held mark on a day name that covers the day as listed (`shown`): the owner turned
    /// that listing's switch off. Holds for the same name listed in another zone stay.
    public func releaseDay(_ day: String, covering shown: DateInterval) {
        lock.withLock {
            var changed = false
            for (key, held) in entries where held.covers(day: day, shown: shown) {
                var kept = held
                kept.unmarkDay(day, covering: shown)
                entries[key] = kept.isEmpty ? nil : kept
                changed = true
            }
            if changed { counter &+= 1 }
        }
    }

    /// Removes exactly this audio from every held recording mark: the owner turned off the switch of
    /// the recording made of it.
    public func subtract(_ range: RecordingRange) {
        lock.withLock {
            var changed = false
            for (key, held) in entries where held.covers(range: range) {
                var kept = held
                kept.unmark(range)
                entries[key] = kept.isEmpty ? nil : kept
                changed = true
            }
            if changed { counter &+= 1 }
        }
    }

    /// Drops every hold the file now holds, except those under `waiting`: the switches whose latest
    /// write had not finished when the file was read. Such a read can show an older state of the same
    /// mark (on, then off and on again), so it settles nothing for them. Protection does not change, so
    /// the generation does not move.
    public func settle(with stored: PrivateMarkSet, waiting: Set<String> = []) {
        lock.withLock {
            entries = entries.filter { waiting.contains($0.key) || !stored.contains($0.value) }
        }
    }

    public func isHeld(key: String) -> Bool { lock.withLock { entries[key] != nil } }

    /// Every held mark.
    public var snapshot: PrivateMarkSet {
        lock.withLock { entries.values.reduce(into: PrivateMarkSet()) { $0.formUnion($1) } }
    }

    /// Changes whenever a mark is held or released.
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
