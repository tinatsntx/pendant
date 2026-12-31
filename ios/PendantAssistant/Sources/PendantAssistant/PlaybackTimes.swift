import Foundation

/// Owner-designated time windows, with separate, bounded on-device hints.
/// No playback history, app names or audio are read from other apps.
/// Read once per search or board refresh. A missed stop must not suppress the next day's work.
public struct PlaybackTimes: Codable, Equatable, Sendable {
    private static let key = "keeper.playbackTimes.v1"
    private var ranges: [DateInterval] = []
    private var started: Date?
    private enum CodingKeys: String, CodingKey { case ranges, started }

    // A classifier guess must never extend or turn on the owner’s TV mode.
    // No audio, words, titles, file names or recording IDs are stored here.
    private static let hintsKey = "keeper.playbackHints.v1"
    private static let lock = NSLock()
    private struct Hints: Codable {
        var recordingStart: Date
        var windows: [DateInterval]
    }
    private var detected: [DateInterval] = []

    private static func hints(_ defaults: UserDefaults) -> [Hints] {
        guard let data = defaults.data(forKey: hintsKey), data.count <= 256 * 1024 else { return [] }
        return (try? JSONDecoder().decode([Hints].self, from: data)) ?? []
    }

    @discardableResult
    public static func replaceDetections(for start: Date, with intervals: [DateInterval],
                                         defaults: UserDefaults = .standard) -> Bool {
        guard start.timeIntervalSince1970.isFinite else { return false }
        return lock.withLock {
            var saved = hints(defaults)
            let prior = saved.count
            saved.removeAll { $0.recordingStart == start }
            let valid = intervals.filter {
                $0.start >= start && $0.duration > 0 && $0.duration <= 30 &&
                $0.end.timeIntervalSince(start) <= 24 * 3600
            }
            if !valid.isEmpty { saved.append(Hints(recordingStart: start, windows: Array(valid.prefix(3)))) }
            else if saved.count == prior { return false }
            // Keep the newest recordings even during an older catch-up pass.
            saved.sort { $0.recordingStart > $1.recordingStart }
            if let data = try? JSONEncoder().encode(Array(saved.prefix(512))) {
                defaults.set(data, forKey: hintsKey)
                return true
            }
            return false
        }
    }

    public init() {}

    public static var saved: Self {
        get {
            load(.standard)
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: key) }
    }

    static func load(_ defaults: UserDefaults) -> Self {
        var value = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? Self()
        let intervals = hints(defaults).flatMap(\.windows).sorted { $0.start < $1.start }
        // Merge intersecting intervals so passage lookups can use binary search.
        for window in intervals where window.duration > 0 && window.duration <= 30 {
            if let last = value.detected.last, last.end >= window.start {
                value.detected[value.detected.count - 1] = DateInterval(start: last.start, end: max(window.end, last.end))
            } else { value.detected.append(window) }
        }
        return value
    }

    public func detectedPlayback(at date: Date) -> Bool {
        var lo = 0
        var hi = detected.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if detected[mid].end <= date { lo = mid + 1 }
            else { hi = mid }
        }
        return lo < detected.count && detected[lo].start <= date
    }

    private var running: DateInterval? {
        started.map { DateInterval(start: $0, duration: 4 * 3600) }
    }

    public func watching(at date: Date) -> Bool {
        guard let running else { return false }
        return running.start <= date && date < running.end
    }

    public mutating func setWatching(_ on: Bool, at date: Date) {
        if let running {
            if on && watching(at: date) { return }
            let end = min(date, running.end)
            if running.start < end { ranges.append(DateInterval(start: running.start, end: end)) }
            ranges = Array(ranges.suffix(200))
        }
        started = on ? date : nil
    }

    public func contains(_ date: Date) -> Bool {
        detectedPlayback(at: date) || watching(at: date) || ranges.contains { $0.start <= date && date < $0.end }
    }

    public func overlaps(from start: Date, through end: Date) -> Bool {
        ownerMarked(from: start, through: end) || detected.contains { start < $0.end && end >= $0.start }
    }

    public func ownerMarked(from start: Date, through end: Date) -> Bool {
        func overlaps(_ interval: DateInterval) -> Bool { start < interval.end && end >= interval.start }
        return running.map(overlaps) == true || ranges.contains(where: overlaps)
    }
}
