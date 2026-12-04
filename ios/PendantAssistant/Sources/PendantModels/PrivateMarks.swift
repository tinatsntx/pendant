import Foundation

/// The owner's Private marks on days and recordings (docs/keeper-ai-design.md §4.3, phase 2b).
///
/// Stored in `Assistant Library/private-marks.json`, which is backed up with the rest of the folder.
/// A day is a `yyyy-MM-dd` string in the iPhone's time zone, as `TranscriptStore` names days. A
/// recording is its stable Keeper ID. Changing a mark bumps `AssistantLibrary.settingsRevision`, so a
/// gate decision or a hand-off composed before the change is no longer current.
public struct PrivateMarkSet: Codable, Sendable, Equatable {
    public static let schema = 1
    public var schema: Int
    public var days: Set<String>
    public var recordings: Set<String>

    public init(days: Set<String> = [], recordings: Set<String> = []) {
        schema = Self.schema
        self.days = days
        self.recordings = recordings
    }

    public var isEmpty: Bool { days.isEmpty && recordings.isEmpty }

    /// Whether a day name is one Keeper writes: four, two and two digits.
    public static func isDay(_ day: String) -> Bool {
        let parts = day.split(separator: "-", omittingEmptySubsequences: false)
        return parts.map(\.count) == [4, 2, 2] && parts.allSatisfy { $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }
    }

    /// Recording IDs are opaque, but a mark is never empty or longer than any ID Keeper makes.
    public static func isRecordingID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 512 && !id.contains(where: \.isNewline)
    }
}

/// Which days each recording's transcript covers, in the iPhone's time zone. Keeper answers from
/// the transcript library. A recording it cannot place is left out of the answer, and the source
/// check then counts it as Private whenever any day is marked.
public protocol RecordingDays: Sendable {
    func days(of recordingIDs: Set<String>) async -> [String: Set<String>]
}

/// A fixed answer, for tests and previews.
public struct FixedRecordingDays: RecordingDays {
    public var days: [String: Set<String>]
    public init(_ days: [String: Set<String>]) { self.days = days }
    public func days(of recordingIDs: Set<String>) async -> [String: Set<String>] { days.filter { recordingIDs.contains($0.key) } }
}

/// The marks as stored in Assistant Library, read again on every call so the answer is the marks as
/// they stand at that moment (§4.3). Replaces 1b's `EveryRecordingPrivate` in the app's gate.
///
/// A recording is Private when it is marked, or when any day its transcript covers is marked. When
/// any day is marked, a recording whose days are unknown counts as Private. A marks file that cannot
/// be read makes every recording Private, so a damaged file never lets text out.
public struct StoredPrivacyMarks: PrivacyMarks {
    public let library: AssistantLibrary
    public let recordingDays: any RecordingDays

    public init(library: AssistantLibrary, recordingDays: any RecordingDays) {
        self.library = library
        self.recordingDays = recordingDays
    }

    public func privateRecordings(among ids: Set<String>) async -> Set<String> {
        guard let marks = try? library.loadPrivateMarks() else { return ids }
        return await Self.privateRecordings(among: ids, marks: marks, recordingDays: recordingDays)
    }

    static func privateRecordings(among ids: Set<String>, marks: PrivateMarkSet, recordingDays: any RecordingDays) async -> Set<String> {
        var result = ids.intersection(marks.recordings)
        let rest = ids.subtracting(result)
        guard !marks.days.isEmpty, !rest.isEmpty else { return result }
        let known = await recordingDays.days(of: rest)
        for id in rest {
            guard let days = known[id], !days.isEmpty else {
                result.insert(id)
                continue
            }
            if !days.isDisjoint(with: marks.days) { result.insert(id) }
        }
        return result
    }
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

    public static func filter<Value: Sendable>(_ items: [SourcedItem<Value>], marks: any PrivacyMarks) async -> Result<Value> {
        let everySource = items.reduce(into: Set<String>()) { $0.formUnion($1.sources) }
        let privateIDs = everySource.isEmpty ? [] : await marks.privateRecordings(among: everySource)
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
