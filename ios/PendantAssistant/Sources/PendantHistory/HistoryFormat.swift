import Foundation

// The layout `api_export.py` writes (its module docstring and `export_lifelogs` / `export_audio`), read as
// a format reference only. Facts used here and where they come from:
//
//   lifelogs/YYYY-MM-DD/page-NNNN.json   each a raw API response, saved unmodified, numbered from 0001 in
//                                        request order. The next page's cursor is
//                                        `meta.lifelogs.nextCursor`; the last page has none.
//   lifelogs/YYYY-MM-DD/_complete.json   written once a past day is done: `day`, `lifelogs` (the count over
//                                        every page), `pages` ([{file, sha256}] in order) and `timezone`.
//                                        Today's day never gets one; its pages are refreshed on each run.
//   audio/YYYY-MM-DD/HHMM-HHMM.ogg       raw Ogg Opus, never overwritten; a second copy of a window is
//                                        `HHMM-HHMM.recheck-<unix seconds>.ogg`.
//   audio/YYYY-MM-DD/_windows.jsonl      one JSON object per line per window checked: `start_ms`,
//                                        `end_ms`, `checked`, `status` ("saved" with `file`, `bytes`,
//                                        `sha256`; or "empty" with `http`). A torn last line is possible.
//   *.part                               a file being written; never complete.
//
// The lifelog fields beyond `id`, `startTime` and `endTime` (which the exporter's tests use) follow the
// Limitless Developer API's documented lifelog shape: `title`, `markdown`, `updatedAt` and `contents`, a
// tree of nodes with `type` (heading1, heading2, heading3, blockquote, paragraph), `content`, `startTime`,
// `endTime`, `speakerName` and `children`. [Assumption, not verified against a real export here.] Every
// such field is optional and read leniently: a field of the wrong type is treated as missing, and a
// lifelog without a usable ID or times is skipped and counted, never guessed.

/// The `_complete.json` marker.
struct HistoryDayManifest: Decodable, Equatable {
    struct Page: Decodable, Equatable {
        var file: String
        var sha256: String
    }

    var day: String
    var lifelogs: Int
    var pages: [Page]
    var timezone: String?
}

/// One saved page of the lifelogs list.
struct HistoryLifelogPage {
    var lifelogs: [HistoryRawLifelog?]
    var nextCursor: String?

    /// Parses a page. Throws when the bytes are not JSON, nest deeper than `maximumDepth`, or are not a
    /// list response. A single lifelog that cannot be read is kept as nil, to be counted.
    static func parse(_ data: Data, maximumDepth: Int) throws -> HistoryLifelogPage {
        guard HistoryJSON.depth(of: data, atMost: maximumDepth) else { throw HistoryFormatError.tooDeep }
        let page = try JSONDecoder().decode(Wire.self, from: data)
        guard let lifelogs = page.data?.lifelogs else { throw HistoryFormatError.notAListResponse }
        let cursor = page.meta?.lifelogs?.nextCursor
        return HistoryLifelogPage(lifelogs: lifelogs.map(\.value),
                                  nextCursor: cursor.flatMap { $0.isEmpty ? nil : $0 })
    }

    private struct Wire: Decodable {
        struct DataPart: Decodable { var lifelogs: [Lenient<HistoryRawLifelog>]? }
        struct MetaPart: Decodable { var lifelogs: CursorPart? }
        struct CursorPart: Decodable {
            var nextCursor: String?
            init(from decoder: any Decoder) throws {
                let container = try decoder.container(keyedBy: Key.self)
                nextCursor = try? container.decodeIfPresent(String.self, forKey: .nextCursor)
            }
            enum Key: String, CodingKey { case nextCursor }
        }
        var data: DataPart?
        var meta: MetaPart?
    }
}

enum HistoryFormatError: Error { case tooDeep, notAListResponse }

/// A value that decodes to nil instead of failing its container.
struct Lenient<Value: Decodable>: Decodable {
    var value: Value?
    init(from decoder: any Decoder) throws { value = try? Value(from: decoder) }
}

/// A lifelog as the export holds it, every field optional.
struct HistoryRawLifelog: Decodable {
    var id: String?
    var title: String?
    var markdown: String?
    var startTime: String?
    var endTime: String?
    var updatedAt: String?
    var contents: [HistoryRawContent]?

    enum Key: String, CodingKey { case id, title, markdown, startTime, endTime, updatedAt, contents }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        id = try? container.decodeIfPresent(String.self, forKey: .id)
        title = try? container.decodeIfPresent(String.self, forKey: .title)
        markdown = try? container.decodeIfPresent(String.self, forKey: .markdown)
        startTime = try? container.decodeIfPresent(String.self, forKey: .startTime)
        endTime = try? container.decodeIfPresent(String.self, forKey: .endTime)
        updatedAt = try? container.decodeIfPresent(String.self, forKey: .updatedAt)
        contents = (try? container.decodeIfPresent([Lenient<HistoryRawContent>].self, forKey: .contents))?.compactMap(\.value)
    }
}

/// One node of a lifelog's `contents`.
struct HistoryRawContent: Decodable {
    var type: String?
    var content: String?
    var startTime: String?
    var endTime: String?
    var speakerName: String?
    var children: [HistoryRawContent]?

    enum Key: String, CodingKey { case type, content, startTime, endTime, speakerName, children }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        type = try? container.decodeIfPresent(String.self, forKey: .type)
        content = try? container.decodeIfPresent(String.self, forKey: .content)
        startTime = try? container.decodeIfPresent(String.self, forKey: .startTime)
        endTime = try? container.decodeIfPresent(String.self, forKey: .endTime)
        speakerName = try? container.decodeIfPresent(String.self, forKey: .speakerName)
        children = (try? container.decodeIfPresent([Lenient<HistoryRawContent>].self, forKey: .children))?.compactMap(\.value)
    }
}

/// One line of `_windows.jsonl`.
struct HistoryWindowRecord: Decodable, Equatable {
    var startMilliseconds: Int64
    var endMilliseconds: Int64
    var status: String
    var file: String?
    var bytes: Int64?
    var sha256: String?

    enum Key: String, CodingKey {
        case startMilliseconds = "start_ms", endMilliseconds = "end_ms", status, file, bytes, sha256
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        startMilliseconds = try container.decode(Int64.self, forKey: .startMilliseconds)
        endMilliseconds = try container.decode(Int64.self, forKey: .endMilliseconds)
        status = try container.decode(String.self, forKey: .status)
        file = try? container.decodeIfPresent(String.self, forKey: .file)
        bytes = try? container.decodeIfPresent(Int64.self, forKey: .bytes)
        sha256 = try? container.decodeIfPresent(String.self, forKey: .sha256)
    }
}

enum HistoryJSON {
    /// Whether the JSON text nests no deeper than `limit` objects and arrays, counted without parsing,
    /// so a hostile file is refused before any decoder recurses into it.
    static func depth(of data: Data, atMost limit: Int) -> Bool {
        var depth = 0
        var inString = false
        var escaped = false
        for byte in data {
            if inString {
                if escaped { escaped = false } else if byte == 0x5C { escaped = true } else if byte == 0x22 { inString = false }
                continue
            }
            switch byte {
            case 0x22: inString = true
            case 0x7B, 0x5B:
                depth += 1
                if depth > limit { return false }
            case 0x7D, 0x5D: depth -= 1
            default: break
            }
        }
        return true
    }
}

/// Strict times and day names. No `DateFormatter` or locale is involved, so the result is the same on
/// every device and in every time zone.
enum HistoryTime {
    /// An ISO 8601 date and time with seconds and an explicit offset: `2026-10-01T09:00:00-05:00`,
    /// `…:00.123Z` or `…:00+0530`. A time without an offset is refused, since its instant is unknown.
    static func parse(_ text: String) -> Date? {
        let bytes = Array(text.utf8)
        guard bytes.count >= 20, bytes.count <= 40 else { return nil }
        func number(_ range: Range<Int>) -> Int? {
            guard range.upperBound <= bytes.count else { return nil }
            var value = 0
            for index in range {
                let byte = bytes[index]
                guard (48...57).contains(byte) else { return nil }
                value = value * 10 + Int(byte - 48)
            }
            return value
        }
        guard bytes[4] == 45, bytes[7] == 45, bytes[10] == 84 || bytes[10] == 116, bytes[13] == 58, bytes[16] == 58,
              let year = number(0..<4), let month = number(5..<7), let day = number(8..<10),
              let hour = number(11..<13), let minute = number(14..<16), let second = number(17..<19),
              isDate(year: year, month: month, day: day), hour < 24, minute < 60, second < 60 else { return nil }
        var index = 19
        var fraction = 0.0
        if index < bytes.count, bytes[index] == 46 {
            index += 1
            let start = index
            var scale = 0.1
            while index < bytes.count, (48...57).contains(bytes[index]) {
                fraction += Double(bytes[index] - 48) * scale
                scale /= 10
                index += 1
            }
            guard index > start, index - start <= 9 else { return nil }
        }
        guard index < bytes.count else { return nil }
        var offset = 0
        switch bytes[index] {
        case 90, 122:
            guard index + 1 == bytes.count else { return nil }
        case 43, 45:
            let sign = bytes[index] == 45 ? -1 : 1
            let rest = bytes.count - index - 1
            let hours: Int?
            let minutes: Int?
            if rest == 5, bytes[index + 3] == 58 {
                hours = number((index + 1)..<(index + 3))
                minutes = number((index + 4)..<(index + 6))
            } else if rest == 4 {
                hours = number((index + 1)..<(index + 3))
                minutes = number((index + 3)..<(index + 5))
            } else {
                return nil
            }
            guard let hours, let minutes, hours <= 18, minutes < 60 else { return nil }
            offset = sign * (hours * 3600 + minutes * 60)
        default:
            return nil
        }
        let days = daysFromCivil(year: year, month: month, day: day)
        let seconds = Double(days * 86_400 + hour * 3600 + minute * 60 + second - offset) + fraction
        return Date(timeIntervalSince1970: seconds)
    }

    /// Whether `name` is a real calendar date written `yyyy-MM-dd`.
    static func isDayName(_ name: String) -> Bool {
        components(ofDay: name) != nil
    }

    /// Year, month and day of a `yyyy-MM-dd` name, when it is a real date from 1970 to 9999.
    static func components(ofDay name: String) -> (year: Int, month: Int, day: Int)? {
        let bytes = Array(name.utf8)
        guard bytes.count == 10, bytes[4] == 45, bytes[7] == 45 else { return nil }
        var parts: [Int] = []
        for range in [0..<4, 5..<7, 8..<10] {
            var value = 0
            for index in range {
                guard (48...57).contains(bytes[index]) else { return nil }
                value = value * 10 + Int(bytes[index] - 48)
            }
            parts.append(value)
        }
        guard parts[0] >= 1970, isDate(year: parts[0], month: parts[1], day: parts[2]) else { return nil }
        return (parts[0], parts[1], parts[2])
    }

    /// The interval `day` covers in `timeZone`: from its first instant to the next day's (23, 24 or 25
    /// hours across a clock change).
    static func interval(ofDay day: String, in timeZone: TimeZone) -> DateInterval? {
        guard let parts = components(ofDay: day) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        guard let start = calendar.date(from: DateComponents(year: parts.year, month: parts.month, day: parts.day)),
              calendar.component(.day, from: start) == parts.day else { return nil }
        // A clock change can skip midnight. Adding a day to 01:00 would include an hour of tomorrow.
        return calendar.dateInterval(of: .day, for: start)
    }

    static func isDate(year: Int, month: Int, day: Int) -> Bool {
        guard (1...12).contains(month), day >= 1 else { return false }
        let leap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
        let lengths = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        return day <= lengths[month - 1]
    }

    /// Days since 1970-01-01 in the proleptic Gregorian calendar.
    static func daysFromCivil(year: Int, month: Int, day: Int) -> Int {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yearOfEra = y - era * 400
        let dayOfYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146_097 + dayOfEra - 719_468
    }
}

/// Turns a raw lifelog into an entry, or says why it cannot.
enum HistoryEntryBuilder {
    enum Outcome {
        case entry(HistoryEntry, truncated: Bool)
        case unusable
    }

    static func build(_ raw: HistoryRawLifelog, day: String, timeZone: String?, complete: Bool,
                      limits: HistoryLimits) -> Outcome {
        guard let lifelogID = raw.id, !lifelogID.isEmpty, lifelogID.utf8.count <= limits.maximumIDBytes,
              let start = raw.startTime.flatMap(HistoryTime.parse), let end = raw.endTime.flatMap(HistoryTime.parse),
              end >= start, end.timeIntervalSince(start) <= limits.maximumEntrySpan else { return .unusable }
        let id = HistoryIdentifiers.entryID(lifelogID: lifelogID)
        var truncated = false
        func clip(_ text: String, _ limit: Int) -> String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.utf8.count > limit else { return trimmed }
            truncated = true
            var result = ""
            var used = 0
            for character in trimmed {
                let size = character.utf8.count
                guard used + size <= limit else { break }
                result.append(character)
                used += size
            }
            return result
        }
        let title = clip(raw.title ?? "", limits.maximumTitleBytes)
        var segments: [HistorySegment] = []
        if !title.isEmpty { segments.append(HistorySegment(ordinal: 0, kind: .title, text: title)) }
        func add(_ kind: HistorySegmentKind, depth: Int, text: String, speaker: String?, start: Date?, end: Date?) {
            guard segments.count < limits.maximumSegmentsPerEntry else {
                truncated = true
                return
            }
            let body = clip(text, limits.maximumSegmentBytes)
            guard !body.isEmpty else { return }
            let name = speaker.map { clip($0, 256) }.flatMap { $0.isEmpty ? nil : $0 }
            segments.append(HistorySegment(ordinal: segments.count, kind: kind, depth: depth, text: body, speaker: name,
                                           start: start, end: end))
        }
        if let contents = raw.contents, !contents.isEmpty {
            // Depth first, in the export's order. An explicit stack, so no nesting can overflow the call stack.
            var stack: [(node: HistoryRawContent, depth: Int)] = contents.reversed().map { (node: $0, depth: 0) }
            while let item = stack.popLast() {
                let node = item.node
                add(kind(node.type), depth: item.depth, text: node.content ?? "", speaker: node.speakerName,
                    start: node.startTime.flatMap(HistoryTime.parse), end: node.endTime.flatMap(HistoryTime.parse))
                if let children = node.children { stack += children.reversed().map { (node: $0, depth: item.depth + 1) } }
                if segments.count >= limits.maximumSegmentsPerEntry {
                    if !stack.isEmpty { truncated = true }
                    break
                }
            }
        } else if let markdown = raw.markdown {
            add(.markdown, depth: 0, text: markdown, speaker: nil, start: nil, end: nil)
        }
        let entry = HistoryEntry(id: id, title: title, start: start, end: end, sourceDay: day, timeZone: timeZone,
                                 complete: complete, updated: raw.updatedAt.flatMap(HistoryTime.parse), segments: segments)
        return .entry(entry, truncated: truncated)
    }

    static func kind(_ type: String?) -> HistorySegmentKind {
        switch type {
        case "heading1": .heading1
        case "heading2": .heading2
        case "heading3": .heading3
        case "blockquote": .blockquote
        case "paragraph": .paragraph
        default: .other
        }
    }
}
