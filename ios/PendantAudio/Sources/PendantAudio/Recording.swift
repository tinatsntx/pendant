import CryptoKit
import Foundation
import PendantCore

/// A contiguous run of archived audio within one device, session, and sequence epoch.
public struct Recording: Identifiable, Sendable {
    /// Stable across refreshes and app launches while the recording's first packet remains the same.
    public let id: String

    public let scope: PageScope
    public var firstIndex: UInt32 { slices[0].entry.index }
    public var lastIndex: UInt32 { slices[slices.count - 1].entry.index }
    /// Only trusted recordings belong on a calendar. For unknown dates the
    /// playback clock is relative to zero and must never be displayed as a date.
    public let hasTrustedDate: Bool
    public var calendarStart: Date? { hasTrustedDate ? start : nil }
    public static let unknownDateLabel = "Date unknown"

    /// Start time of the first included page, adjusted for a split within that page.
    public var start: Date { clock.start }
    /// Encoded audio duration, in seconds.
    public var duration: TimeInterval { clock.duration }
    /// Page-anchored wall clock for a position in the concatenated audio, including
    /// its end. Returns nil for nonfinite positions and positions outside the recording.
    public func wallClockDate(atAudioOffset offset: TimeInterval) -> Date? { clock.date(at: offset) }
    /// Every wall-clock instant the audio covers, from the earliest page start to the latest page end.
    /// With gaps between pages this ends later than `start + duration`.
    public var wallClockSpan: DateInterval { clock.wallClockSpan ?? DateInterval(start: start, duration: duration) }
    public var pageCount: Int { slices.count }
    /// The packet the recording starts at on its first page (the last part of `id`).
    public var firstPacket: Int { slices[0].packets.lowerBound }
    /// The packet just after the recording's last one, on its last page. A recording split mid-page
    /// shares that page with the next one, which starts at this packet.
    public var endPacket: Int { slices[slices.count - 1].packets.upperBound }
    /// Whether the recording holds the rest of its last page: no later recording starts on that page.
    /// False only for a recording split mid-page at its length limit.
    public var ownsRestOfLastPage: Bool { slices[slices.count - 1].reachesPageEnd }
    /// The wall-clock span of the recording's audio on each of its pages, in page order.
    public var pageSpans: [RecordingPageSpan] {
        zip(slices, clock.sliceSpans).map { RecordingPageSpan(page: $0.entry.index, span: $1) }
    }
    public var inICloudDrive: Bool { slices.contains(where: \.inCloud) }
    /// Gaps or unavailable pages bordering this recording within the same scope.
    public internal(set) var issues: [RecordingIssue] = []

    let archiveRoot: URL
    let slices: [PageSlice]
    let clock: RecordingClock
    var packetCount: Int { clock.packetCount }

    package struct PlaybackRevision: Hashable, Sendable {
        let archive: URL
        let digest: String
    }
    package let playbackRevision: PlaybackRevision

    init(scope: PageScope, issues: [RecordingIssue], archiveRoot: URL, slices: [PageSlice], clock: RecordingClock, hasTrustedDate: Bool) {
        self.hasTrustedDate = hasTrustedDate
        self.scope = scope
        self.issues = issues
        self.archiveRoot = archiveRoot
        self.slices = slices
        self.clock = clock
        let first = slices[0]
        id = "\(scope.device):\(scope.session):\(scope.epoch):\(first.entry.index):\(first.packets.lowerBound)"
        // Compute once during indexing. Growth and same-length content changes must
        // invalidate both playback state and derived files while the list ID stays stable.
        var digest = SHA256()
        digest.update(data: Data("PendantAudio export v2\n\(id)\n".utf8))
        for slice in slices {
            let identity = "\(slice.entry.sha256):\(slice.packets.lowerBound):\(slice.packets.upperBound)\n"
            digest.update(data: Data(identity.utf8))
        }
        playbackRevision = PlaybackRevision(archive: archiveRoot, digest: hexDigest(digest.finalize()))
    }
}

/// The wall-clock span of one page's audio in a recording.
public struct RecordingPageSpan: Hashable, Sendable {
    public let page: UInt32
    public let span: DateInterval
}

/// Missing or unusable source indices discovered during a refresh.
public struct RecordingIssue: Identifiable, Hashable, Sendable {
    public enum Reason: String, Sendable {
        case missingPages, unreadablePage, hashMismatch, malformedPage, identityMismatch, encryptedPage, unsupportedPackets
        case unrecognizedData, unavailableAudio
    }

    public var id: Self { self }
    public let scope: PageScope
    public let indices: ClosedRange<UInt32>
    public let reason: Reason

    /// Display only. Keep the original per-page reports intact for the privacy index.
    package static func groupedForDisplay(_ issues: [Self]) -> [Self] {
        var groups: [Self] = []
        for issue in issues {
            if let last = groups.last, last.scope == issue.scope, last.reason == issue.reason,
               last.indices.upperBound < issue.indices.lowerBound,
               issue.indices.lowerBound - last.indices.upperBound == 1 {
                groups[groups.count - 1] = Self(scope: issue.scope,
                                                indices: last.indices.lowerBound...issue.indices.upperBound,
                                                reason: issue.reason)
            } else {
                groups.append(issue)
            }
        }
        return groups
    }
}

struct PageSlice: Sendable {
    let entry: LedgerEntry
    let packets: Range<Int>
    var inCloud = false
    /// Whether the slice runs to the last packet of its page.
    var reachesPageEnd = true
}

enum PendantOpus {
    // omi@fab07e226686d94f8ae506f5f83c64de947f53b6
    // app/ios/Runner/Batch/LimitlessBatchAudioWriter.swift:28,91-95 (50 fps, 16000 Hz, mono).
    static let sampleRate = 16_000
    static let packetsPerSecond = 50
    static let maximumDuration: TimeInterval = 60 * 60

    // Match PendantCore.OggOpus.mux and the 20 ms subset of FlashPage's TOC heuristic.
    // omi at the revision above, app/ios/Runner/Limitless/LimitlessProtocol.swift:408-426.
    static func supports(_ packet: Data) -> Bool {
        guard let toc = packet.first else { return false }
        return toc == 0xb8 || toc == 0x78 || toc == 0xf8
    }
}

enum AudioError: LocalizedError {
    case unsafeLocation
    case incompatibleRecording
    case pageUnavailable(UInt32, RecordingIssue.Reason)
    case invalidSampleRate
    case codecUnavailable
    case decodingFailed
    case tooManyDamagedPackets

    var errorDescription: String? {
        switch self {
        case .unsafeLocation: "Choose a local derived-data directory outside the archive."
        case .incompatibleRecording: "This recording belongs to a different archive."
        case let .pageUnavailable(index, reason): "Archived page \(index) cannot be read (\(reason.rawValue))."
        case .invalidSampleRate: "Choose a WAV sample rate of 16,000 or 22,050 Hz."
        case .codecUnavailable: "The system audio converter is unavailable."
        case .decodingFailed: "The Opus stream could not be decoded to its expected duration."
        case .tooManyDamagedPackets: "Too many Opus packets are damaged to export playable audio."
        }
    }
}
