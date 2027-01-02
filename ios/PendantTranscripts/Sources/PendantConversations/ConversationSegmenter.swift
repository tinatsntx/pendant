import CryptoKit
import Foundation

/// A point in a recording to play from: the recording and the passage's start offset in it, the same
/// anchor a transcript passage tap seeks to.
public struct PassageAnchor: Codable, Hashable, Sendable {
    public let recordingID: String
    public let offset: TimeInterval

    public init(recordingID: String, offset: TimeInterval) {
        self.recordingID = recordingID
        self.offset = offset
    }
}

/// One transcript passage of a day, with where it starts and ends in its recording and on the clock.
public struct SpokenPassage: Codable, Equatable, Sendable {
    public let recordingID: String
    /// Start offset in the recording, the passage's playback anchor.
    public let offset: TimeInterval
    /// End offset in the recording. Never before `offset`.
    public let endOffset: TimeInterval
    /// When the passage starts, as the day listing places it.
    public let start: Date
    /// Whitespace already collapsed, as the day read gives it.
    public let text: String

    public init(recordingID: String, offset: TimeInterval, endOffset: TimeInterval, start: Date, text: String) {
        self.recordingID = recordingID
        self.offset = offset
        self.endOffset = max(offset, endOffset)
        self.start = start
        self.text = text
    }

    public var end: Date { start.addingTimeInterval(endOffset - offset) }
    public var anchor: PassageAnchor { PassageAnchor(recordingID: recordingID, offset: offset) }

    /// Join nearby seek points only when both the audio and wall clocks
    /// agree. Never bridge a long pause, a clock jump or a recording change.
    func continuesSpeech(after previous: SpokenPassage) -> Bool {
        recordingID == previous.recordingID && offset >= previous.offset &&
            abs(offset - previous.endOffset) <= 0.8 && abs(start.timeIntervalSince(previous.end)) <= 0.8
    }
}

/// Where a day is split into conversations (Phase 2a).
///
/// - `silenceGap`: no speech for this long ends a conversation. Ten minutes: a pause to think, look
///   something up or refill a cup stays inside one conversation, while a walk to the next meeting or a
///   break between calls ends it.
/// - `recordingGap`: where one recording ends and the next starts, a shorter gap between the recordings
///   themselves is enough. Two minutes: a recording split on the Pendant or by Keeper's hour limit continues
///   straight on (no gap between the recordings, whatever pause the talk had across the split), while a new
///   recording after the device stopped is usually a new conversation.
/// - `longestConversation`: a conversation is cut once it has run this long, so one card never covers a
///   whole afternoon and the model's input stays bounded. Two hours.
///
/// Changing a rule changes every conversation's fingerprint, so cached cards are regenerated.
public struct ConversationRules: Codable, Equatable, Sendable {
    public var silenceGap: TimeInterval
    public var recordingGap: TimeInterval
    public var longestConversation: TimeInterval

    public init(silenceGap: TimeInterval, recordingGap: TimeInterval, longestConversation: TimeInterval) {
        self.silenceGap = silenceGap
        self.recordingGap = recordingGap
        self.longestConversation = longestConversation
    }

    public static let standard = ConversationRules(silenceGap: 10 * 60, recordingGap: 2 * 60, longestConversation: 2 * 3600)
}

/// The part of one recording a conversation draws on.
public struct ConversationSource: Codable, Hashable, Sendable {
    public let recordingID: String
    /// The first passage's start offset in this recording.
    public let startOffset: TimeInterval
    /// The last passage's end offset in this recording.
    public let endOffset: TimeInterval

    public init(recordingID: String, startOffset: TimeInterval, endOffset: TimeInterval) {
        self.recordingID = recordingID
        self.startOffset = startOffset
        self.endOffset = endOffset
    }
}

/// One conversation of a day: consecutive passages with no long silence between them.
public struct ConversationSpan: Equatable, Sendable {
    public let day: String
    /// In time order. Never empty.
    public let passages: [SpokenPassage]
    /// True when any of its recordings is Private now. A Private conversation gets no model-written text
    /// and no extractive text: its card shows only its time range and duration.
    public let isPrivate: Bool
    /// Changes whenever its passages (text, offsets or times), its privacy, its day or the rules change.
    public let fingerprint: String

    init(day: String, passages: [SpokenPassage], isPrivate: Bool, rules: ConversationRules) {
        self.day = day
        self.passages = passages
        self.isPrivate = isPrivate
        fingerprint = ConversationFingerprint.span(day: day, passages: passages, isPrivate: isPrivate, rules: rules)
    }

    /// Stable while the conversation's first passage stays the same, so a regenerated card replaces its
    /// predecessor in place.
    public var id: String { "\(day)|\(firstPassage.recordingID)|\(firstPassage.offset)" }
    public var start: Date { passages[0].start }
    public var end: Date { passages.map(\.end).max() ?? start }
    public var firstPassage: PassageAnchor { passages[0].anchor }

    /// Each recording it draws on, in order of first appearance.
    public var sources: [ConversationSource] {
        var order: [String] = []
        var ranges: [String: (TimeInterval, TimeInterval)] = [:]
        for passage in passages {
            if let range = ranges[passage.recordingID] {
                ranges[passage.recordingID] = (min(range.0, passage.offset), max(range.1, passage.endOffset))
            } else {
                order.append(passage.recordingID)
                ranges[passage.recordingID] = (passage.offset, passage.endOffset)
            }
        }
        return order.map { ConversationSource(recordingID: $0, startOffset: ranges[$0]!.0, endOffset: ranges[$0]!.1) }
    }
}

/// Splits a day's passages into conversations. Pure and deterministic: the same passages, marks and rules
/// always give the same conversations, whatever order the passages arrive in.
public enum ConversationSegmenter {
    /// `passages` are one day's, as the day listing groups them (`TranscriptStore.daySnapshot`), so a
    /// conversation never crosses midnight in the store's time zone: like the daily note, a talk that runs
    /// past midnight continues on the next day's cards. Blank passages are dropped.
    ///
    /// A new conversation starts at a passage when:
    /// - the silence before it, measured from the latest end of every passage so far in the current
    ///   conversation, is at least `rules.silenceGap`;
    /// - it comes from another recording than the passage before it, and the gap between the two recordings
    ///   (the earlier one's end to the later one's start, from `recordings`) is at least `rules.recordingGap`.
    ///   A recording missing from `recordings` counts as ending with its last words and starting with its
    ///   first;
    /// - the current conversation has already run `rules.longestConversation`; or
    /// - its recording's privacy differs from the current conversation's, so Private and other passages
    ///   never share a card.
    public static func split(_ passages: [SpokenPassage], day: String, privateRecordings: Set<String>,
                             recordings: [String: DateInterval] = [:],
                             rules: ConversationRules = .standard) -> [ConversationSpan] {
        let ordered = passages
            .filter { $0.text.contains { !$0.isWhitespace } }
            .sorted { ($0.start, $0.recordingID, $0.offset, $0.text) < ($1.start, $1.recordingID, $1.offset, $1.text) }
        var spans: [ConversationSpan] = []
        var current: [SpokenPassage] = []
        var currentPrivate = false
        var latestEnd = Date.distantPast
        func close() {
            guard !current.isEmpty else { return }
            spans.append(ConversationSpan(day: day, passages: current, isPrivate: currentPrivate, rules: rules))
            current = []
        }
        for passage in ordered {
            let isPrivate = privateRecordings.contains(passage.recordingID)
            if let last = current.last {
                let silence = passage.start.timeIntervalSince(latestEnd)
                var recordingGap: TimeInterval?
                if passage.recordingID != last.recordingID {
                    let previousEnd = recordings[last.recordingID]?.end ?? latestEnd
                    let nextStart = recordings[passage.recordingID]?.start ?? passage.start
                    recordingGap = nextStart.timeIntervalSince(previousEnd)
                }
                if silence >= rules.silenceGap
                    || (recordingGap.map { $0 >= rules.recordingGap } ?? false)
                    || passage.start.timeIntervalSince(current[0].start) >= rules.longestConversation
                    || isPrivate != currentPrivate {
                    close()
                }
            }
            if current.isEmpty {
                currentPrivate = isPrivate
                latestEnd = passage.end
            } else {
                latestEnd = max(latestEnd, passage.end)
            }
            current.append(passage)
        }
        close()
        return spans
    }
}

enum ConversationFingerprint {
    private struct SpanInput: Encodable {
        /// 2: the recording-gap rule measures the gap between recordings (review round 1).
        let version = 2
        let rules: ConversationRules
        let day: String
        let isPrivate: Bool
        let passages: [SpokenPassage]
    }

    private struct DayInput: Encodable {
        let version = 2
        let day: String
        let timeZone: String
        let spans: [String]
    }

    static func span(day: String, passages: [SpokenPassage], isPrivate: Bool, rules: ConversationRules) -> String {
        digest(SpanInput(rules: rules, day: day, isPrivate: isPrivate, passages: passages))
    }

    /// The whole day: its zone and every conversation's fingerprint, in order.
    static func day(_ day: String, timeZone: String, spans: [ConversationSpan]) -> String {
        digest(DayInput(day: day, timeZone: timeZone, spans: spans.map(\.fingerprint)))
    }

    private static func digest(_ value: some Encodable) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        // Encoding plain structs of strings, numbers and dates cannot fail.
        let data = (try? encoder.encode(value)) ?? Data()
        return Data(SHA256.hash(data: data)).base64EncodedString()
    }
}
