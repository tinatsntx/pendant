/// What Today shows for a day reached by the date picker or a day swipe, not from a listed row.
public enum TodayDayStatus: Sendable, Hashable {
    /// A day Today lists: `main`'s full day, or one listed only for the host's notes (`TodayListing.content`).
    case listed(TodayDayContent)
    /// Transcribed recordings whose daily note isn't ready yet.
    case awaitingNote
    /// No transcribed recordings at all.
    case noRecordings
}

/// Every day Today knows about, unfiltered by any search, for moving between days.
public struct TodayCalendar: Sendable, Hashable {
    public var qualifying: Set<String>
    public var noteDays: Set<String>
    /// Days with transcripts but no summary yet.
    public var awaitingSummary: Set<String>

    public init(qualifying: Set<String> = [], noteDays: Set<String> = [], awaitingSummary: Set<String> = []) {
        self.qualifying = qualifying
        self.noteDays = noteDays
        self.awaitingSummary = awaitingSummary
    }

    /// A listed day keeps `TodayListing`'s decision, so a day listed only for notes still reads nothing else.
    public func status(for day: String) -> TodayDayStatus {
        if qualifying.contains(day) || noteDays.contains(day) {
            return .listed(TodayListing.content(for: day, qualifying: qualifying, noteDays: noteDays))
        }
        return awaitingSummary.contains(day) ? .awaitingNote : .noRecordings
    }

    /// The days Today lists, oldest first.
    public var listedDays: [String] { TodayListing.days(qualifying: Array(qualifying), noteDays: Array(noteDays)).reversed() }

    /// `listedDays.first` without sorting every listed day: one pass over each set.
    public var earliestDay: String? {
        [qualifying.min(), noteDays.min()].compactMap { $0 }.min()
    }
}

/// The day pager's pages: one per calendar day, consecutive, so a day's position is arithmetic, not a search.
/// Built only when stale (`isStale`), never per view update.
public struct TodayDayPages: Sendable, Equatable {
    public let days: [String]
    public let limit: Int
    private let firstSerial: Int?

    /// At most `limit` days from `earliest` (or `anchor`, if earlier) to `today` (or `anchor`, if later), always
    /// including `anchor` (`TodayDayNavigation.pages`).
    public init(around anchor: String, earliest: String?, today: String, limit: Int = 1_100) {
        days = TodayDayNavigation.pages(opened: anchor, earliest: earliest, today: today, limit: limit)
        self.limit = limit
        firstSerial = days.first.flatMap(TodayDayNavigation.parse).map(TodayDayNavigation.serial)
    }

    public func index(of day: String) -> Int? {
        guard let firstSerial, let parsed = TodayDayNavigation.parse(day) else { return nil }
        let index = TodayDayNavigation.serial(parsed) - firstSerial
        return days.indices.contains(index) ? index : nil
    }

    /// Rebuild around `selected` when it is no longer a page, or when more days exist past an edge it can reach:
    /// a midnight that adds a day after the last page, or an older listed day before the first. A window that holds
    /// fewer than `limit` days grows; a full one moves only once `selected` reaches its edge.
    public func isStale(selected: String, earliest: String?, today: String) -> Bool {
        guard let index = index(of: selected),
              let first = days.first.flatMap(TodayDayNavigation.parse),
              let last = days.last.flatMap(TodayDayNavigation.parse) else { return true }
        let full = days.count >= limit
        if let end = TodayDayNavigation.parse(today), end > last, !full || index == days.count - 1 { return true }
        if let start = earliest.flatMap(TodayDayNavigation.parse), start < first, !full || index == 0 { return true }
        return false
    }
}

/// Calendar arithmetic on Today's `yyyy-MM-dd` day names. Pure proleptic Gregorian dates, no time zone: a day name
/// is already the day in the store's zone, so moving by one day never crosses a clock change.
public enum TodayDayNavigation {
    public struct Day: Sendable, Hashable, Comparable {
        public let year: Int
        public let month: Int
        public let day: Int

        public static func < (lhs: Day, rhs: Day) -> Bool {
            (lhs.year, lhs.month, lhs.day) < (rhs.year, rhs.month, rhs.day)
        }
    }

    /// The parts of a valid day name, or nil.
    public static func parse(_ name: String) -> Day? {
        let parts = name.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              parts.allSatisfy({ $0.allSatisfy { $0 >= "0" && $0 <= "9" } }),
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]) else { return nil }
        return make(year: year, month: month, day: day)
    }

    /// A valid date's parts, or nil (month 13, 30 February, year 0 and so on).
    public static func make(year: Int, month: Int, day: Int) -> Day? {
        guard (1...9999).contains(year), (1...12).contains(month), (1...daysIn(month: month, year: year)).contains(day)
        else { return nil }
        return Day(year: year, month: month, day: day)
    }

    /// The day name Today uses, zero-padded, or nil for an invalid date.
    public static func name(year: Int, month: Int, day: Int) -> String? {
        guard let valid = make(year: year, month: month, day: day) else { return nil }
        return name(valid)
    }

    public static func name(_ day: Day) -> String {
        pad(day.year, 4) + "-" + pad(day.month, 2) + "-" + pad(day.day, 2)
    }

    /// The day `offset` days after `name` (before, if negative), or nil for an invalid name or a result
    /// outside years 1...9999.
    public static func shifted(_ name: String, by offset: Int) -> String? {
        guard let day = parse(name) else { return nil }
        let (number, overflow) = serial(day).addingReportingOverflow(offset)
        guard !overflow, let moved = civil(number) else { return nil }
        return Self.name(moved)
    }

    /// The days a day's pages cover, oldest first, one calendar day apart: from the earliest listed day (or
    /// `opened`, if earlier) through `today` (or `opened`, if later). At most `limit` days, always including
    /// `opened`; a longer span keeps the days nearest `opened`. Empty only for an invalid `opened`.
    public static func pages(opened: String, earliest: String?, today: String, limit: Int = 1_100) -> [String] {
        guard let open = parse(opened), limit > 0 else { return [] }
        var first = open
        if let earliest, let day = parse(earliest), day < first { first = day }
        var last = open
        if let end = parse(today), end > last { last = end }
        let start = serial(first), end = serial(last), at = serial(open)
        var lower = start, upper = end
        if upper - lower + 1 > limit {
            // Keep `opened` inside: as much of the span after it as fits, the rest before it.
            upper = min(end, at + (limit - 1) / 2)
            lower = max(start, upper - (limit - 1))
            upper = min(end, lower + (limit - 1))
        }
        return (lower...upper).compactMap { number in civil(number).map { day in name(day) } }
    }

    private static func pad(_ value: Int, _ width: Int) -> String {
        let digits = String(value)
        return String(repeating: "0", count: max(0, width - digits.count)) + digits
    }

    private static func isLeap(_ year: Int) -> Bool { year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) }

    private static func daysIn(month: Int, year: Int) -> Int {
        switch month {
        case 2: return isLeap(year) ? 29 : 28
        case 4, 6, 9, 11: return 30
        default: return 31
        }
    }

    // Days since 1970-01-01 and back (Howard Hinnant's civil-date algorithms).
    static func serial(_ date: Day) -> Int {
        let y = date.month <= 2 ? date.year - 1 : date.year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let mp = (date.month + 9) % 12
        let doy = (153 * mp + 2) / 5 + date.day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    private static func civil(_ serial: Int) -> Day? {
        guard serial > Int.min / 2, serial < Int.max / 2 else { return nil }
        let z = serial + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = doy - (153 * mp + 2) / 5 + 1
        let month = mp < 10 ? mp + 3 : mp - 9
        let year = yoe + era * 400 + (month <= 2 ? 1 : 0)
        return make(year: year, month: month, day: day)
    }
}
