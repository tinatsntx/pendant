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
