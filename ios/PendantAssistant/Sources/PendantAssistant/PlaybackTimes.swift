import Foundation

/// Only owner-designated time windows. No playback history, app names or audio are read from other apps.
/// Read once per search or board refresh. A missed stop must not suppress the next day's work.
public struct PlaybackTimes: Codable, Equatable, Sendable {
    private static let key = "keeper.playbackTimes.v1"
    private var ranges: [DateInterval] = []
    private var started: Date?

    public init() {}

    public static var saved: Self {
        get {
            guard let data = UserDefaults.standard.data(forKey: key),
                  let value = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
            return value
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: key) }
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
        watching(at: date) || ranges.contains { $0.start <= date && date < $0.end }
    }

    public func overlaps(from start: Date, through end: Date) -> Bool {
        func overlaps(_ interval: DateInterval) -> Bool { start < interval.end && end >= interval.start }
        return running.map(overlaps) == true || ranges.contains(where: overlaps)
    }
}
