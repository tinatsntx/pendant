import Foundation

public struct Transcript: Codable, Equatable, Sendable {
    public enum Engine: String, Codable, Sendable {
        case speechAnalyzer
        case speechRecognizer
    }

    public let recordingID: String
    public let recordingStart: Date
    public private(set) var segments: [TranscriptSegment]
    public let engine: Engine
    public let localeIdentifier: String
    /// Absent from older transcripts and from saves without a source snapshot.
    public internal(set) var sourceRevision: RecordingRevision?

    /// The export check also validates the page numbers and count against the ID in TranscriptSource.checked.
    /// Never infer the end from a legacy revision alone, even on a later save of the same words.
    public func hasVerifiedCoverage(for id: String) -> Bool {
        guard recordingID == id, let sourceRevision, sourceRevision.start == recordingStart,
              let end = sourceRevision.archiveEnd else { return false }
        let fields = sourceRevision.revision.split(separator: ":", omittingEmptySubsequences: false)
        return fields.count == 3 && end == "\(id):\(fields[1])"
    }

    public init(
        recordingID: String,
        recordingStart: Date,
        segments: [TranscriptSegment],
        engine: Engine,
        localeIdentifier: String
    ) {
        self.recordingID = recordingID
        self.recordingStart = recordingStart
        self.segments = segments.sorted { $0.startOffset < $1.startOffset }
        self.engine = engine
        self.localeIdentifier = localeIdentifier
    }

    func mappingWallClock(_ dateAtOffset: @Sendable (TimeInterval) -> Date) throws -> Self {
        var mapped = self
        for index in segments.indices {
            let date = dateAtOffset(segments[index].startOffset)
            guard date.timeIntervalSinceReferenceDate.isFinite else {
                throw CocoaError(.fileWriteInapplicableStringEncoding)
            }
            mapped.segments[index].wallClockStart = date
        }
        return mapped
    }

    func startDate(for segment: TranscriptSegment) -> Date {
        segment.wallClockStart ?? recordingStart.addingTimeInterval(segment.startOffset)
    }

    /// Every instant this recording may cover, as one absolute span from its earliest to its latest:
    /// the recording's start; each segment from its wall-clock start to that plus its length, and from
    /// the recording's start plus its start offset to plus its end offset; and the recorded audio's start
    /// and end when the source is known. A span, not a list of days, so it holds silence before the
    /// first words and after the last, a passage that runs past midnight, and any time zone. Keeper's
    /// Private days are judged against it.
    ///
    /// Keeper's privacy check takes a recording's span, gaps between pages included, from the audio
    /// archive's page clock. It uses this span as well, and a transcript the archive cannot place counts
    /// as Private while any day is marked (`StoredPrivacyMarks` in PendantModels).
    public var coveredSpan: DateInterval {
        var earliest = recordingStart
        var latest = recordingStart
        func include(_ date: Date) {
            guard date.timeIntervalSinceReferenceDate.isFinite else { return }
            earliest = min(earliest, date)
            latest = max(latest, date)
        }
        for segment in segments {
            let length = max(0, segment.endOffset - segment.startOffset)
            let start = startDate(for: segment)
            include(start)
            include(start.addingTimeInterval(length))
            include(recordingStart.addingTimeInterval(segment.startOffset))
            include(recordingStart.addingTimeInterval(max(segment.startOffset, segment.endOffset)))
        }
        if let source = sourceRevision {
            include(source.start)
            include(source.start.addingTimeInterval(max(0, source.duration)))
        }
        return DateInterval(start: earliest, end: latest)
    }

    /// The segments a search hit's match covers, from the segment it starts in to the one it ends in.
    /// A phrase can run across a segment boundary, so the starting segment alone may not hold all of it.
    public func segments(for hit: TranscriptSearchHit) -> [TranscriptSegment] {
        let last = max(hit.offsetSeconds, hit.endOffsetSeconds)
        return segments.filter { $0.startOffset >= hit.offsetSeconds && $0.startOffset <= last }
    }
}

public struct TranscriptSegment: Codable, Equatable, Sendable {
    public let startOffset: TimeInterval
    public let endOffset: TimeInterval
    public let text: String
    public let confidence: Double?
    /// Absolute start supplied by the recording's wall-clock mapping, when available.
    public fileprivate(set) var wallClockStart: Date?

    public init(startOffset: TimeInterval, endOffset: TimeInterval, text: String, confidence: Double? = nil) {
        self.startOffset = startOffset
        self.endOffset = endOffset
        self.text = text
        self.confidence = confidence
    }
}

public enum TranscriptionResult: Sendable {
    case transcribed(Transcript)
    case unavailable(reason: String)
}

public protocol Transcriber: Sendable {
    /// Progress is a fraction in 0...1.
    /// Implementations can call progress off the main actor. Cancellation throws CancellationError.
    func transcribe(
        audioURL: URL,
        recordingID: String,
        recordingStart: Date,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> TranscriptionResult
}
