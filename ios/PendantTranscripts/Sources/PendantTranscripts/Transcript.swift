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
