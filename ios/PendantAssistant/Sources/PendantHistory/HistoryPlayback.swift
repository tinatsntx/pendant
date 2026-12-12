import Foundation
import PendantModels

// Phase 6a-3 of the parity plan (docs/keeper-ai-design.md §22): playing imported Limitless audio on this iPhone. The
// store hands the app one verified, open file and nothing else: no URL, no path and no way to name another file.

// The C calls, under names no method here shadows.
private func posixReadAt(_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int, _ offset: Int64) -> Int {
    pread(descriptor, buffer, count, off_t(offset))
}
private func posixClose(_ descriptor: Int32) { _ = close(descriptor) }

/// Why a clip can't be played. Carries no path or content.
public enum HistoryPlaybackRefusal: Error, Sendable, Equatable, LocalizedError {
    /// The history no longer has audio for that window (a later import or a damaged store removed it).
    case gone
    /// The window now holds different audio than the page was opened for.
    case changed
    /// The file is missing, a link, the wrong size or its SHA-256 doesn't match.
    case damaged
    /// A read outside the file, or the file stopped short.
    case unreadable

    public var errorDescription: String? { message }

    public var message: String {
        switch self {
        case .gone: "This audio is no longer in your Limitless history. A later import may have replaced it."
        case .changed: "A later import changed the audio for this window. Go back and open it again."
        case .damaged: "Keeper's copy of this audio failed its check, so it won't be played. Import the export folder again to repair it."
        case .unreadable: "Keeper couldn't read its copy of this audio."
        }
    }
}

/// One verified audio file from the history, open for reading on this iPhone only. Only
/// `LimitlessHistoryStore.playbackAudio(for:)` makes one, after checking the window is still stored with this audio
/// and that the open file is a regular file of exactly that size and SHA-256, not a link. It reads that one open
/// file, in bounded pieces: it has no URL or path, can't name another file and is never written. The descriptor is
/// closed when the last reference goes, so a read that is under way never races a close.
public final class HistoryPlaybackAudio: @unchecked Sendable {
    /// The most one read returns.
    public static let maximumRead = 1 << 20

    /// The audio window the exporter asked for. The audio is not guaranteed to line up with speech or entries in it.
    public let start: Date
    public let end: Date
    /// The file's size, checked when it was opened.
    public let byteCount: Int64
    public var sourceLabel: String { ImportedHistorySource.label }

    // Immutable after init. `pread` takes its own offset, so concurrent reads are safe.
    private let descriptor: Int32

    init(start: Date, end: Date, byteCount: Int64, descriptor: Int32) {
        self.start = start
        self.end = end
        self.byteCount = byteCount
        self.descriptor = descriptor
    }

    deinit { posixClose(descriptor) }

    /// Up to `maximum` bytes (at most `maximumRead`) from `offset`. Fewer only at the end of the file; empty at
    /// its end. Throws for an offset outside the file, or when the file stops short of its checked size.
    public func read(at offset: Int64, maximum: Int) throws(HistoryPlaybackRefusal) -> Data {
        guard offset >= 0, offset <= byteCount, maximum > 0 else { throw .unreadable }
        let wanted = Int(min(Int64(min(maximum, Self.maximumRead)), byteCount - offset))
        guard wanted > 0 else { return Data() }
        var buffer = [UInt8](repeating: 0, count: wanted)
        var filled = 0
        while filled < wanted {
            let count = buffer.withUnsafeMutableBytes { raw in
                posixReadAt(descriptor, raw.baseAddress?.advanced(by: filled), wanted - filled, offset + Int64(filled))
            }
            if count < 0 {
                if errno == EINTR { continue }
                throw .unreadable
            }
            guard count > 0 else { throw .unreadable }
            filled += count
        }
        return Data(buffer)
    }
}

/// An audio window as the history pages list it: its own times, opened by its link. Rows are one per window, in time
/// order, so a window listed by two queries (a day and an entry, or two days it spans) is still one row, and two
/// windows with identical audio are still two rows.
public struct HistoryAudioRow: Sendable, Equatable, Identifiable {
    public let link: HistoryAudioLink
    public var id: HistoryAudioLink.Window { link.window }
    public var start: Date { link.start }
    public var end: Date { link.end }
    /// Whether the start must show its date: it falls on another local day than the page's.
    public let showsStartDate: Bool
    /// Whether the end must show its date: it falls on a later local day than the start (the window crosses midnight).
    public let showsEndDate: Bool
    public var sourceLabel: String { ImportedHistorySource.label }

    /// The rows for `clips` on a page about the local day containing `reference`, in `timeZone`.
    public static func rows(_ clips: [HistoryAudioClip], reference: Date, timeZone: TimeZone) -> [HistoryAudioRow] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var seen = Set<HistoryAudioLink.Window>()
        var rows: [HistoryAudioRow] = []
        let links = clips.compactMap(HistoryAudioLink.init).sorted {
            ($0.startMilliseconds, $0.endMilliseconds) < ($1.startMilliseconds, $1.endMilliseconds)
        }
        for link in links where seen.insert(link.window).inserted {
            rows.append(HistoryAudioRow(link: link,
                                        showsStartDate: !calendar.isDate(link.start, inSameDayAs: reference),
                                        showsEndDate: !calendar.isDate(link.start, inSameDayAs: link.end)))
        }
        return rows
    }
}
