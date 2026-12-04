import Foundation

public struct DailyPassage: Codable, Equatable, Sendable {
    public let recordingID: String
    public let offset: TimeInterval
    public let date: Date
    public let text: String
}

public struct DailySummary: Codable, Equatable, Sendable {
    public enum Engine: String, Codable, Sendable {
        case foundationModels = "Apple Foundation Models (on device)"
        case extractive = "Extractive (on device)"
    }

    public let engine: Engine
    public let text: String
}

public struct TranscriptDay: Sendable {
    public let day: String
    public let passages: [DailyPassage]
    public let summary: DailySummary?
    let fingerprint: String
    /// The absolute stretch of time the passages were grouped by: the day from its first instant to
    /// the next day's, in `timeZoneIdentifier`, the zone the store named days in when it was read. A
    /// Private mark on the day as listed stores this interval. Nil only for a day that cannot be placed.
    public var shown: DateInterval?
    public var timeZoneIdentifier: String = ""
}

struct SavedDailySummary: Codable {
    let fingerprint: String
    let summary: DailySummary
}

public struct DailySummaryMatch: Identifiable, Sendable {
    public var id: String { day }
    public let day: String
    public let snippet: String
}
