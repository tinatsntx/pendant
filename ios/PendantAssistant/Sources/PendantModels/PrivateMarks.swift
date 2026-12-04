import Foundation

// The Private marks (docs/keeper-ai-design.md §4.3, phase 2b).
//
// The check compares stable inputs only: absolute times stored with each day mark, the archive's page
// numbers stored with each recording mark, and each recording's coverage as the audio archive reports
// it when the check runs. It never reads the iPhone's time zone, the transcript store's zone, or
// anything a screen happens to show at that moment.

/// One Private day: the absolute stretch of time the owner saw listed under that day, with the day's
/// name and time zone for display.
///
/// Keeper stores `start` and `end`, the interval the day's passages were grouped by when the owner
/// turned the switch on, so the mark keeps covering exactly those hours wherever the iPhone is later.
/// Older marks have no interval: a mark with a zone covers the day in that zone, and a mark with no
/// zone (schema 1) or a zone this iPhone does not know covers the date in every zone in use, from
/// 14 hours before its UTC start to 14 hours after its UTC end.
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

    /// The listed interval, if this mark has one that is usable.
    public var shown: DateInterval? {
        guard let start, let end, start.timeIntervalSinceReferenceDate.isFinite, end.timeIntervalSinceReferenceDate.isFinite,
              end > start, end.timeIntervalSince(start) <= Self.longestDay,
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

    /// Whether the stored interval, if any, is well formed: both ends or neither, and a usable interval.
    var hasValidInterval: Bool {
        switch (start, end) {
        case (nil, nil): true
        case (.some, .some): shown != nil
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

/// A run of archive pages in one device session: what a recording is made of. Keeper's recording IDs
/// (`PendantAudio.Recording.id`, `device:session:epoch:page:packet`) name the first page, and the
/// archive knows the last. Pages, unlike IDs, survive regrouping: when a missing page arrives and two
/// recordings become one under the first one's ID, the pages of both are still the same pages.
public struct RecordingPages: Hashable, Sendable {
    public let device: String
    public let session: UInt32
    public let epoch: String
    public let first: UInt32
    public let last: UInt32

    public init(device: String, session: UInt32, epoch: String, first: UInt32, last: UInt32) {
        self.device = device
        self.session = session
        self.epoch = epoch
        self.first = min(first, last)
        self.last = max(first, last)
    }

    /// The pages a recording ID names: its first page, through `lastPage` when known. Nil for an ID
    /// that is not a Keeper recording ID.
    public init?(recordingID id: String, lastPage: UInt32? = nil) {
        guard PrivateMarkSet.isRecordingID(id) else { return nil }
        let parts = id.split(separator: ":", omittingEmptySubsequences: false)
        guard let session = UInt32(parts[1]), let first = UInt32(parts[3]) else { return nil }
        self.init(device: String(parts[0]), session: session, epoch: String(parts[2]), first: first, last: max(first, lastPage ?? first))
    }

    public func sameScope(_ other: RecordingPages) -> Bool {
        device == other.device && session == other.session && epoch == other.epoch
    }

    public func overlaps(_ other: RecordingPages) -> Bool {
        sameScope(other) && first <= other.last && other.first <= last
    }

    public func contains(_ page: UInt32, of scope: RecordingPages) -> Bool {
        sameScope(scope) && first <= page && page <= last
    }

    /// Both runs as one, from the first page of either to the last. Only for runs in the same scope.
    public func union(_ other: RecordingPages) -> RecordingPages {
        RecordingPages(device: device, session: session, epoch: epoch, first: min(first, other.first), last: max(last, other.last))
    }
}

/// The owner's Private marks on days and recordings.
///
/// Stored in `Assistant Library/private-marks.json`, which is backed up with the rest of the folder.
/// A day mark keeps the interval it was listed with (`PrivateDayMark`). A recording mark is the
/// recording's Keeper ID with the last archive page it had when marked (`lastPages`), so the mark keeps
/// covering those pages after Keeper regroups recordings. Changing a mark bumps
/// `AssistantLibrary.settingsRevision`, so a gate decision or a hand-off composed before the change is
/// no longer current.
public struct PrivateMarkSet: Sendable, Equatable {
    /// Schema 3 stores each day with its listed interval and each recording with its last page.
    /// Schema 1 (bare day names) and schema 2 (days with zones) files are still read.
    public static let schema = 3
    public var dayMarks: Set<PrivateDayMark>
    /// Marked recording IDs.
    public var recordings: Set<String>
    /// The last archive page of a marked recording when it was marked. Absent for marks from older files.
    public var lastPages: [String: UInt32]

    public init(dayMarks: Set<PrivateDayMark> = [], recordings: Set<String> = [], lastPages: [String: UInt32] = [:]) {
        self.dayMarks = dayMarks
        self.recordings = recordings
        self.lastPages = lastPages
    }

    /// Days with no zone, as a schema 1 file holds them.
    public init(days: Set<String>, recordings: Set<String> = []) {
        self.init(dayMarks: Set(days.map { PrivateDayMark(day: $0, timeZone: nil) }), recordings: recordings)
    }

    /// The marked day names, whatever interval each was marked with.
    public var days: Set<String> { Set(dayMarks.map(\.day)) }

    public var isEmpty: Bool { dayMarks.isEmpty && recordings.isEmpty }

    /// Adds every mark of `other`. A recording marked in both keeps the later last page.
    public mutating func formUnion(_ other: PrivateMarkSet) {
        dayMarks.formUnion(other.dayMarks)
        recordings.formUnion(other.recordings)
        lastPages.merge(other.lastPages) { max($0, $1) }
    }

    /// Whether this set already holds every mark of `other`: each day mark, and each recording with at
    /// least the pages `other` gives it.
    public func contains(_ other: PrivateMarkSet) -> Bool {
        other.dayMarks.isSubset(of: dayMarks) && other.recordings.isSubset(of: recordings)
            && other.lastPages.allSatisfy { id, last in (lastPages[id] ?? 0) >= last }
    }

    /// The pages each recording mark covers: from its ID's first page to its stored last page.
    public var markedPages: [RecordingPages] {
        recordings.compactMap { RecordingPages(recordingID: $0, lastPage: lastPages[$0]) }
    }

    /// Whether the day as it is listed now (`shown`) is wholly covered by a mark on that day name. The
    /// Private switch shows this, so it is on exactly when the listed hours are covered.
    public func covers(day: String, shown: DateInterval) -> Bool {
        dayMarks.contains { $0.day == day && ($0.covered.map { $0.start <= shown.start && shown.end <= $0.end } ?? true) }
    }

    /// Whether a recording is marked: by its ID, or because one of its pages is in a marked recording's
    /// pages. The Private switch shows this.
    public func covers(recording id: String, pages: RecordingPages?) -> Bool {
        if recordings.contains(id) { return true }
        let own = pages ?? RecordingPages(recordingID: id)
        guard let own else { return true }
        return markedPages.contains { $0.overlaps(own) }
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
    /// mark then covers the date in every zone unless it has an interval.
    public static func isTimeZoneID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 64
            && id.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "/_+-".unicodeScalars.contains($0)) }
    }

    /// Whether every day, zone, interval, recording and last page passes the rules the write API applies.
    public var isValid: Bool {
        dayMarks.allSatisfy { Self.isDay($0.day) && ($0.timeZone.map(Self.isTimeZoneID) ?? true) && $0.hasValidInterval }
            && recordings.allSatisfy(Self.isRecordingID)
            && lastPages.allSatisfy { id, last in
                recordings.contains(id) && (RecordingPages(recordingID: id).map { last >= $0.first } ?? false)
            }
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

/// What a recording covers when the check runs: every wall-clock instant its audio may map to, and the
/// archive pages it is made of. Either may be unknown.
public struct RecordingCoverage: Sendable, Equatable {
    public var span: DateInterval?
    public var pages: RecordingPages?

    public init(span: DateInterval?, pages: RecordingPages? = nil) {
        self.span = span
        self.pages = pages
    }
}

/// Answers what each recording covers now. Keeper's answer comes from the audio archive, falling back
/// to the transcript library (`RecordingCoverageResolver`). A recording left out of the answer counts
/// as Private whenever any day is marked.
public protocol RecordingCoverageSource: Sendable {
    func coverage(of recordingIDs: Set<String>) async -> [String: RecordingCoverage]
}

/// A fixed answer, for tests and previews.
public struct FixedRecordingCoverage: RecordingCoverageSource {
    public var coverage: [String: RecordingCoverage]
    public init(coverage: [String: RecordingCoverage]) { self.coverage = coverage }
    /// Spans only, with each recording's pages taken from its ID.
    public init(_ spans: [String: DateInterval]) {
        coverage = spans.reduce(into: [:]) { $0[$1.key] = RecordingCoverage(span: $1.value) }
    }
    public func coverage(of recordingIDs: Set<String>) async -> [String: RecordingCoverage] {
        coverage.filter { recordingIDs.contains($0.key) }
    }
}

/// One recording as the audio archive lists it now: its ID, its pages, and the wall-clock span of its
/// audio from the page clock (`Recording.wallClockSpan`), gaps between pages included.
public struct ArchivedRecording: Sendable, Equatable {
    public var id: String
    public var pages: RecordingPages
    public var span: DateInterval

    public init(id: String, pages: RecordingPages, span: DateInterval) {
        self.id = id
        self.pages = pages
        self.span = span
    }
}

/// What a saved transcript says about the audio it came from: the span of its own times
/// (`Transcript.coveredSpan`) and the last archive page it was made from, when recorded.
public struct TranscriptExtent: Sendable, Equatable {
    public var span: DateInterval
    public var lastPage: UInt32?

    public init(span: DateInterval, lastPage: UInt32? = nil) {
        self.span = span
        self.lastPage = lastPage
    }
}

/// Works out what each recording covers from the audio archive as it stands, with the transcript as a
/// fallback. Pure, so the rules are tested without an archive.
///
/// - A recording the archive lists covers its archive span and pages, joined with what its transcript
///   says (a transcript made before pages vanished can name more).
/// - An ID the archive no longer lists, because a missing page arrived and its recording was merged
///   into an earlier one, takes the coverage of every recording now holding its first page.
/// - When the archive is unavailable, or holds no page of the recording, the transcript's span is
///   used with its end widened by `unknownAudioAllowance`: the audio may have run on past what the
///   transcript knows (gaps between pages, growth after it was made). Its pages run from the ID's first
///   page to the transcript's last page, or to the first page alone when that is not recorded.
/// - With no archive entry and no transcript, the span is unknown and the pages are the ID's first page.
public enum RecordingCoverageResolver {
    /// How far past a transcript's last known instant a recording the archive cannot place may run.
    public static let unknownAudioAllowance: TimeInterval = 24 * 3600

    public static func coverage(of ids: Set<String>, archive: [ArchivedRecording]?,
                                transcripts: [String: TranscriptExtent]) -> [String: RecordingCoverage] {
        var byID: [String: ArchivedRecording] = [:]
        var byScope: [String: [ArchivedRecording]] = [:]
        for recording in archive ?? [] {
            byID[recording.id] = recording
            byScope[scopeKey(recording.pages), default: []].append(recording)
        }
        var result: [String: RecordingCoverage] = [:]
        for id in ids {
            guard let own = RecordingPages(recordingID: id, lastPage: transcripts[id]?.lastPage) else { continue }
            let transcript = transcripts[id]
            var current: [ArchivedRecording] = []
            if let listed = byID[id] {
                current = [listed]
            } else {
                current = (byScope[scopeKey(own)] ?? []).filter { $0.pages.contains(own.first, of: own) }
            }
            if current.isEmpty {
                let span = transcript.map {
                    DateInterval(start: $0.span.start, end: $0.span.end.addingTimeInterval(unknownAudioAllowance))
                }
                result[id] = RecordingCoverage(span: span, pages: own)
                continue
            }
            var span = current[0].span
            var pages = own
            for recording in current {
                span = join(span, recording.span)
                pages = pages.union(recording.pages)
            }
            if let transcript { span = join(span, transcript.span) }
            result[id] = RecordingCoverage(span: span, pages: pages)
        }
        return result
    }

    private static func scopeKey(_ pages: RecordingPages) -> String {
        "\(pages.device):\(pages.session):\(pages.epoch)"
    }

    private static func join(_ a: DateInterval, _ b: DateInterval) -> DateInterval {
        DateInterval(start: min(a.start, b.start), end: max(a.end, b.end))
    }
}

/// The marks as stored in Assistant Library, read again on every call so the answer is the marks as
/// they stand at that moment (§4.3), together with any mark the owner has made whose write has not
/// yet landed (`PendingPrivateMarks`).
///
/// A recording is Private when its ID is marked; when any of its current pages is in a marked
/// recording's pages; or when any day is marked and its coverage span overlaps a day mark's stretch,
/// or its span is unknown. An ID that is not a Keeper recording ID counts as Private. A marks file
/// that cannot be read makes every recording Private, so a damaged file never lets text out. Coverage
/// is read on every call too, so a recording that grew past midnight, or merged with another, after a
/// hand-off was composed is judged as it is when the hand-off is released. No time zone is read.
public struct StoredPrivacyMarks: PrivacyMarks {
    public let library: AssistantLibrary
    public let coverage: any RecordingCoverageSource
    public let pending: PendingPrivateMarks

    public init(library: AssistantLibrary, coverage: any RecordingCoverageSource, pending: PendingPrivateMarks = PendingPrivateMarks()) {
        self.library = library
        self.coverage = coverage
        self.pending = pending
    }

    public func privateRecordings(among ids: Set<String>) async -> Set<String> {
        let invalid = ids.filter { !PrivateMarkSet.isRecordingID($0) }
        guard var marks = try? library.loadPrivateMarks() else { return ids }
        marks.formUnion(pending.snapshot)
        let found = await Self.privateRecordings(among: ids.subtracting(invalid), marks: marks, coverage: coverage)
        return found.union(invalid)
    }

    static func privateRecordings(among ids: Set<String>, marks: PrivateMarkSet,
                                  coverage source: any RecordingCoverageSource) async -> Set<String> {
        var result = ids.intersection(marks.recordings)
        let rest = ids.subtracting(result)
        guard !rest.isEmpty, !(marks.dayMarks.isEmpty && marks.recordings.isEmpty) else { return result }
        let covered = marks.coveredIntervals
        let marked = marks.markedPages
        let known = await source.coverage(of: rest)
        for id in rest {
            let coverage = known[id]
            let own = RecordingPages(recordingID: id)
            let pages = [coverage?.pages, own].compactMap { $0 }
            if pages.contains(where: { page in marked.contains { $0.overlaps(page) } }) {
                result.insert(id)
                continue
            }
            guard !marks.dayMarks.isEmpty else { continue }
            guard let covered, let span = coverage?.span else {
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

    /// The outbound gate for these marks, bound to `settingsRevision`.
    public func outboundGate(policies: @escaping @Sendable () async -> [Feature: FeaturePolicy]) -> OutboundGate {
        OutboundGate(policies: policies, marks: self, revision: settingsRevision)
    }
}

/// Private marks the owner has made that the marks file may not hold yet. A tap queues the write; until
/// it lands, the file and the revision are unchanged. The app holds each new mark here, under a key for
/// the switch it came from, at the moment of the tap. A hold stays until a read of the file shows it
/// holds the mark (`settle`), or the owner turns the same switch off (`release`). A failed write keeps
/// its hold, so the recording stays Private while the owner is shown the error. Only marking is held:
/// a hold can only make more recordings Private, never fewer.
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

    /// Drops every held recording mark whose pages overlap `pages`: the owner turned off the switch of a
    /// recording those marks would keep Private.
    public func releaseRecordings(overlapping pages: RecordingPages) {
        lock.withLock {
            let before = entries.count
            entries = entries.filter { _, held in
                held.dayMarks.isEmpty == false || !held.markedPages.contains { $0.overlaps(pages) }
            }
            if entries.count != before { counter &+= 1 }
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
