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
    /// The earliest and latest wall-clock instants the recorded audio maps to, from the recording's
    /// page clock (`Recording.wallClockSpan`), so gaps between pages are included. Absent from older
    /// transcripts and from saves that did not supply it.
    public internal(set) var wallClockBounds: DateInterval?
    /// The archive audio this transcript was made from (`TranscriptAudioRange`). Keeper saves it with
    /// every transcript of a recording; older transcripts have none, and `knownSourceAudio` then reads
    /// what it can from the recording ID and `sourceRevision`.
    public internal(set) var sourceAudio: TranscriptAudioRange?
    /// True when a saved `wallClockBounds` or `sourceAudio` is there but cannot be read or could not be
    /// checked first (`provenanceChecked`), or bounds that are not finite or end before they start. The transcript still reads, as on `main`, which ignores
    /// both fields; its provenance is untrusted, so Keeper never lets it leave
    /// (`TranscriptSource.checked`). Never saved, and `TranscriptStore.save` refuses a transcript that
    /// has it, so saving one again never clears it.
    public private(set) var provenanceUnreadable = false

    private enum CodingKeys: String, CodingKey {
        case recordingID, recordingStart, segments, engine, localeIdentifier, sourceRevision, wallClockBounds, sourceAudio
    }

    /// Set by `TranscriptStore` only once `JSONSerialization` has read the same bytes, so the objects
    /// inside them hold no control character or invalid UTF-8.
    static let provenanceChecked = CodingUserInfoKey(rawValue: "PendantTranscripts.provenanceChecked")!

    /// Decodes `main`'s fields exactly as `main` does. `wallClockBounds` and `sourceAudio`, which `main`
    /// does not have, never stop a read: one that is there but cannot be read is left out and marks
    /// the provenance unreadable. They are entered only when the decoder carries `provenanceChecked`:
    /// a key inside them with a control character or invalid UTF-8 traps the decoder (Swift 6.0,
    /// iOS 18) where no `catch` can stop it, and `main`, which never enters them, reads such a file.
    /// Without the check, either field being there marks the provenance unreadable.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        recordingID = try container.decode(String.self, forKey: .recordingID)
        recordingStart = try container.decode(Date.self, forKey: .recordingStart)
        segments = try container.decode([TranscriptSegment].self, forKey: .segments)
        engine = try container.decode(Engine.self, forKey: .engine)
        localeIdentifier = try container.decode(String.self, forKey: .localeIdentifier)
        sourceRevision = try container.decodeIfPresent(RecordingRevision.self, forKey: .sourceRevision)
        guard decoder.userInfo[Self.provenanceChecked] as? Bool == true else {
            if container.contains(.wallClockBounds) || container.contains(.sourceAudio) { provenanceUnreadable = true }
            return
        }
        do {
            if let bounds = try container.decodeIfPresent(SavedBounds.self, forKey: .wallClockBounds) {
                let end = bounds.start.addingTimeInterval(bounds.duration)
                if bounds.start.timeIntervalSinceReferenceDate.isFinite, bounds.duration.isFinite, bounds.duration >= 0,
                   end.timeIntervalSinceReferenceDate.isFinite {
                    wallClockBounds = DateInterval(start: bounds.start, duration: bounds.duration)
                } else {
                    provenanceUnreadable = true
                }
            }
        } catch {
            provenanceUnreadable = true
        }
        do {
            sourceAudio = try container.decodeIfPresent(TranscriptAudioRange.self, forKey: .sourceAudio)
        } catch {
            provenanceUnreadable = true
        }
    }

    /// `wallClockBounds` as `DateInterval` saves it, read without trusting it.
    private struct SavedBounds: Decodable {
        let start: Date
        let duration: TimeInterval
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
    /// the recording's start plus its start offset to plus its end offset; the recorded audio's start
    /// and end when the source is known; and the page clock's bounds (`wallClockBounds`). A span, not a
    /// list of days, so it holds silence before the first words and after the last, a passage that runs
    /// past midnight, gaps between pages, and any time zone. Keeper's Private days are judged against it.
    ///
    /// Keeper's privacy check takes a recording's span from the audio archive's page clock. It uses
    /// this span as well, and a transcript the archive cannot place counts as Private while any day is
    /// marked (`StoredPrivacyMarks` in PendantModels).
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
        if let bounds = wallClockBounds {
            include(bounds.start)
            include(bounds.end)
        }
        return DateInterval(start: earliest, end: latest)
    }

    /// The archive audio this transcript was made from: `sourceAudio` when saved, else the recording ID's
    /// start with the last page from `sourceRevision` (`first:last:pageCount`, as Keeper writes it, with
    /// a page count that matches) and no end packet, so the whole last page counts. Nil when neither
    /// says where the audio ends. Keeper's privacy check also checks saved audio against the ID and the
    /// revision (`TranscriptSource.checked` in PendantModels), and treats a contradiction as unknown.
    public var knownSourceAudio: TranscriptAudioRange? {
        if provenanceUnreadable { return nil }
        if let sourceAudio { return sourceAudio }
        let id = recordingID.split(separator: ":", omittingEmptySubsequences: false)
        guard id.count == 5, let session = UInt32(id[1]), let firstPage = UInt32(id[3]), let firstPacket = UInt32(id[4]),
              let revision = sourceRevision?.revision.split(separator: ":", omittingEmptySubsequences: false),
              revision.count == 3, UInt32(revision[0]) == firstPage, let lastPage = UInt32(revision[1]), lastPage >= firstPage,
              let count = UInt32(revision[2]), UInt64(count) == UInt64(lastPage) - UInt64(firstPage) + 1
        else { return nil }
        return TranscriptAudioRange(device: String(id[0]), session: session, epoch: String(id[2]), firstPage: firstPage,
                                    firstPacket: firstPacket, lastPage: lastPage, endPacket: nil)
    }

    /// No audio offset beyond this is accepted on save: about three years.
    public static let maximumOffset: TimeInterval = 100_000_000

    /// Whether every segment's offsets are finite, from zero to `maximumOffset`, and end at or after
    /// they start, and the recording's start and any wall-clock times are finite. A transcript that
    /// fails this is refused on save; a saved one is read as `main` reads it.
    public var isWellFormed: Bool {
        guard !recordingID.isEmpty, recordingStart.timeIntervalSinceReferenceDate.isFinite else { return false }
        return segments.allSatisfy {
            $0.startOffset.isFinite && $0.endOffset.isFinite && $0.startOffset >= 0 && $0.endOffset >= $0.startOffset
                && $0.endOffset <= Self.maximumOffset && ($0.confidence?.isFinite ?? true)
                && ($0.wallClockStart?.timeIntervalSinceReferenceDate.isFinite ?? true)
        }
    }

    /// The segments a search hit's match covers, from the segment it starts in to the one it ends in.
    /// A phrase can run across a segment boundary, so the starting segment alone may not hold all of it.
    public func segments(for hit: TranscriptSearchHit) -> [TranscriptSegment] {
        let last = max(hit.offsetSeconds, hit.endOffsetSeconds)
        return segments.filter { $0.startOffset >= hit.offsetSeconds && $0.startOffset <= last }
    }
}

/// Where a transcript's audio sits in the archive: one device session and epoch, from a first position
/// (page, packet) to a last page and the packet just after its last one. Positions never change when
/// recordings are regrouped, so Keeper's Private marks judge a transcript by them.
public struct TranscriptAudioRange: Codable, Equatable, Sendable {
    public let device: String
    public let session: UInt32
    public let epoch: String
    public let firstPage: UInt32
    public let firstPacket: UInt32
    public let lastPage: UInt32
    /// The packet just after the last one on `lastPage`. Nil when not known: the whole page counts.
    public let endPacket: UInt32?

    public init(device: String, session: UInt32, epoch: String, firstPage: UInt32, firstPacket: UInt32,
                lastPage: UInt32, endPacket: UInt32?) {
        self.device = device
        self.session = session
        self.epoch = epoch
        self.firstPage = firstPage
        self.firstPacket = firstPacket
        self.lastPage = lastPage
        self.endPacket = endPacket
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
