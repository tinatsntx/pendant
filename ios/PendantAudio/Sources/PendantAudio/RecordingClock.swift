import Foundation

/// One timestamp per included page slice, keyed by its offset in the exported audio.
struct RecordingClock: Sendable {
    private struct Anchor: Sendable {
        let offset: TimeInterval
        let date: Date
    }

    let packetsPerSecond: Int
    private var anchors: [Anchor] = []
    private(set) var packetCount = 0

    init(packetsPerSecond: Int) { self.packetsPerSecond = packetsPerSecond }

    // Every published recording has at least one nonempty page slice.
    var start: Date { anchors[0].date }
    var duration: TimeInterval { seconds(packetCount) }

    mutating func append(pageStart: Date, packets: Range<Int>) {
        let date = pageStart.addingTimeInterval(seconds(packets.lowerBound))
        anchors.append(Anchor(offset: duration, date: date))
        packetCount += packets.count
    }

    func date(at offset: TimeInterval) -> Date? {
        guard offset.isFinite, offset >= 0, offset <= duration, !anchors.isEmpty else { return nil }
        // Find the last anchor at or before the offset. At an exact join the new
        // page owns the timestamp, even if the wall clock jumped between pages.
        var lower = 0
        var upper = anchors.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if anchors[middle].offset <= offset {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        let anchor = anchors[lower - 1]
        return anchor.date.addingTimeInterval(offset - anchor.offset)
    }

    /// The earliest and latest wall-clock instants any part of the audio maps to. Each page slice runs
    /// from its anchor's date for its own length, so a gap between pages (or a clock that steps back)
    /// is accounted for: the span is the union of every slice's start and end, not start plus duration.
    var wallClockSpan: DateInterval? {
        let spans = sliceSpans
        guard let first = spans.first else { return nil }
        var earliest = first.start
        var latest = first.end
        for span in spans {
            earliest = min(earliest, span.start)
            latest = max(latest, span.end)
        }
        return DateInterval(start: earliest, end: latest)
    }

    /// Each page slice's wall-clock span, in the order the slices were appended: from its anchor's
    /// date for its own length.
    var sliceSpans: [DateInterval] {
        anchors.enumerated().map { index, anchor in
            let nextOffset = index + 1 < anchors.count ? anchors[index + 1].offset : duration
            return DateInterval(start: anchor.date, duration: max(0, nextOffset - anchor.offset))
        }
    }

    private func seconds(_ count: Int) -> TimeInterval {
        Double(count) / Double(packetsPerSecond)
    }
}
