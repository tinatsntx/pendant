import Foundation

/// One outbound request, as the activity log keeps it (§4.2). It holds no transcript text, prompt,
/// answer, key or provider error body: only identifiers from the config, counts and outcomes.
public struct ActivityEntry: Codable, Sendable, Equatable, Identifiable {
    public enum Purpose: String, Codable, Sendable, Equatable {
        /// A model request for a feature.
        case feature
        /// Listing models or testing a key, from AI settings.
        case setup
    }

    public enum Outcome: Codable, Sendable, Equatable {
        case completed(StopReasonKind)
        case cancelled
        case failed(AILog.ErrorKind, httpStatus: Int?)
        /// Stopped by the gate or the ledger before anything was sent.
        case blocked(OutboundRefusal)
        case overBudget
    }

    /// `StopReason` as a Codable value.
    public enum StopReasonKind: String, Codable, Sendable, Equatable {
        case complete, length, toolUse, refused
        public init(_ reason: StopReason) { self = StopReasonKind(rawValue: reason.rawValue) ?? .complete }
    }

    public var id: UUID
    public var time: Date
    public var provider: String
    public var host: String?
    public var model: String?
    public var feature: String
    public var purpose: Purpose
    public var locality: Locality
    public var background: Bool
    /// 1 for the first try, 2 and 3 for retries.
    public var attempt: Int
    public var passageCount: Int
    public var inputTokens: Int?
    public var outputTokens: Int?
    /// Tokens × the config's price. An estimate, never a bill.
    public var costUSD: Double?
    /// True when the provider reported no usage and the reservation's worst case was counted.
    public var costIsWorstCase: Bool
    public var outcome: Outcome

    public init(id: UUID = UUID(), time: Date, provider: String, host: String?, model: String?, feature: String,
                purpose: Purpose, locality: Locality, background: Bool, attempt: Int, passageCount: Int,
                inputTokens: Int? = nil, outputTokens: Int? = nil, costUSD: Double? = nil, costIsWorstCase: Bool = false,
                outcome: Outcome) {
        self.id = id
        self.time = time
        self.provider = provider
        self.host = host
        self.model = model
        self.feature = feature
        self.purpose = purpose
        self.locality = locality
        self.background = background
        self.attempt = attempt
        self.passageCount = passageCount
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.costUSD = costUSD
        self.costIsWorstCase = costIsWorstCase
        self.outcome = outcome
    }
}

/// The activity log: every outbound request, newest last, without text (§4.2). It keeps the most
/// recent entries and lives in `Assistant Library/activity-log.json` until `assistant.sqlite3` (3b).
public actor ActivityLog {
    public static let fileName = "activity-log.json"
    public static let limit = 1_000

    struct File: Codable {
        var schema: Int
        var entries: [ActivityEntry]
    }

    private let storage: any UsageStorage
    private var file: File

    public init(storage: any UsageStorage) {
        self.storage = storage
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let data = try? storage.load(Self.fileName), let decoded = try? decoder.decode(File.self, from: data), decoded.schema == 1 {
            file = decoded
        } else {
            file = File(schema: 1, entries: [])
        }
    }

    public func record(_ entry: ActivityEntry) {
        file.entries.append(entry)
        if file.entries.count > Self.limit { file.entries.removeFirst(file.entries.count - Self.limit) }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        do {
            try storage.save(try encoder.encode(file), name: Self.fileName)
        } catch {
            AILog.notice(.ledger, "activity log not saved")
        }
    }

    public func entries() -> [ActivityEntry] { file.entries }

    /// Requests and estimated cost since `start`, for "42 requests this month · ≈$1.90".
    public func summary(since start: Date) -> (requests: Int, costUSD: Double) {
        let recent = file.entries.filter { $0.time >= start }
        return (recent.count, recent.compactMap(\.costUSD).reduce(0, +))
    }
}
