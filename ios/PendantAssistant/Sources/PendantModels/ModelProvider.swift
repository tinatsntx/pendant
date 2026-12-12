import Foundation

/// One model backend: Apple on device, a cloud API, or a server on the owner's Mac (§3.1).
///
/// `send` returns a stream. Cancelling the task that consumes it ends the stream, and the
/// provider must then stop its on-device session or network request.
public protocol ModelProvider: Sendable {
    var descriptor: ProviderDescriptor { get }
    /// The models from config, plus a live list where the provider allows discovery.
    func models() async throws -> [ModelDescriptor]
    /// Whether a request could start now. Network adapters may answer `.available` and report
    /// `ModelError.offline` from `send` instead.
    func availability() async -> ProviderAvailability
    func send(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error>
}

/// A feature that uses a model. Features are strings so a config can name one this build does not know.
public struct Feature: RawRepresentable, Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public var description: String { rawValue }

    public static let ask = Feature("ask")
    public static let suggestions = Feature("suggestions")
    public static let translate = Feature("translate")
    /// To-dos pulled from recordings on charge (parity plan Phase 4a-1). On device only, in the background:
    /// Keeper routes it as Private material with an on-device-only policy (`OnDeviceTodoModel`).
    public static let reminders = Feature("reminders")
}

/// Where text goes when a model runs. Ordered by distance from the phone.
public enum Locality: Int, Comparable, Codable, Sendable, CaseIterable {
    case onDevice = 0
    case homeNetwork = 1
    case cloud = 2

    public static func < (lhs: Locality, rhs: Locality) -> Bool { lhs.rawValue < rhs.rawValue }

    public var leavesPhone: Bool { self != .onDevice }
}

/// `provider/model`. The provider part never contains a slash; the model part may.
public struct ModelRef: Hashable, Codable, Sendable, CustomStringConvertible {
    public let provider: String
    public let model: String

    public init(provider: String, model: String) {
        self.provider = provider
        self.model = model
    }

    public init?(_ text: String) {
        guard let slash = text.firstIndex(of: "/") else { return nil }
        let provider = String(text[..<slash]), model = String(text[text.index(after: slash)...])
        guard ConfigRules.isValidIdentifier(provider), !model.isEmpty,
              !model.contains(where: \.isWhitespace) else { return nil }
        self.init(provider: provider, model: model)
    }

    public var description: String { "\(provider)/\(model)" }

    public init(from decoder: Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let ref = ModelRef(text) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "Expected provider/model, got \"\(text)\""))
        }
        self = ref
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}

public enum JSONSupport: String, Codable, Sendable, Comparable {
    case none, object, schema

    private var rank: Int { self == .none ? 0 : self == .object ? 1 : 2 }
    public static func < (lhs: JSONSupport, rhs: JSONSupport) -> Bool { lhs.rank < rhs.rank }
}

public struct ModelCapabilities: Codable, Sendable, Equatable {
    public var chat: Bool
    public var streaming: Bool
    public var tools: Bool
    public var embeddings: Bool
    public var json: JSONSupport
    public var contextTokens: Int
    public var maxOutputTokens: Int

    public init(chat: Bool = true, streaming: Bool = true, tools: Bool = false, embeddings: Bool = false,
                json: JSONSupport = .none, contextTokens: Int, maxOutputTokens: Int) {
        self.chat = chat
        self.streaming = streaming
        self.tools = tools
        self.embeddings = embeddings
        self.json = json
        self.contextTokens = contextTokens
        self.maxOutputTokens = maxOutputTokens
    }
}

/// US dollars per million tokens. An estimate from config, never a bill.
///
/// Some models charge more for a long request. A tier applies to the whole request once its input
/// passes the tier's threshold, as long-context pricing does.
public struct ModelPrice: Codable, Sendable, Equatable {
    public struct Tier: Codable, Sendable, Equatable {
        /// The tier applies when a request's input is larger than this many tokens.
        public var aboveInputTokens: Int
        public var input: Double
        public var output: Double

        public init(aboveInputTokens: Int, input: Double, output: Double) {
            self.aboveInputTokens = aboveInputTokens
            self.input = input
            self.output = output
        }

        enum CodingKeys: String, CodingKey { case aboveInputTokens, input = "in", output = "out" }
    }

    public var input: Double
    public var output: Double
    /// Higher prices for longer requests, in ascending order of threshold.
    public var tiers: [Tier]?

    public init(input: Double, output: Double, tiers: [Tier]? = nil) {
        self.input = input
        self.output = output
        self.tiers = tiers
    }

    enum CodingKeys: String, CodingKey { case input = "in", output = "out", tiers }

    /// The rates for a request with this much input.
    public func rates(inputTokens: Int) -> (input: Double, output: Double) {
        let tier = (tiers ?? []).filter { inputTokens > $0.aboveInputTokens }.max { $0.aboveInputTokens < $1.aboveInputTokens }
        return tier.map { ($0.input, $0.output) } ?? (input, output)
    }

    public func estimatedCost(_ usage: TokenUsage) -> Double {
        let rates = rates(inputTokens: usage.inputTokens)
        return (Double(usage.inputTokens) * rates.input + Double(usage.outputTokens) * rates.output) / 1_000_000
    }

    /// True when every rate, in every tier, is zero, as for a server the owner runs.
    public var isFree: Bool {
        input == 0 && output == 0 && (tiers ?? []).allSatisfy { $0.input == 0 && $0.output == 0 }
    }
}

public struct ProviderDescriptor: Sendable, Equatable {
    public var id: String
    public var name: String
    public var kind: String
    public var locality: Locality
    /// The host text leaves for, or nil for on-device providers.
    public var host: String?

    public init(id: String, name: String, kind: String, locality: Locality, host: String?) {
        self.id = id
        self.name = name
        self.kind = kind
        self.locality = locality
        self.host = host
    }
}

public struct ModelDescriptor: Sendable, Equatable, Identifiable {
    public var ref: ModelRef
    public var name: String
    public var capabilities: ModelCapabilities
    public var price: ModelPrice?
    public var parameters: [String: JSONValue]

    public var id: ModelRef { ref }

    public init(ref: ModelRef, name: String, capabilities: ModelCapabilities, price: ModelPrice? = nil,
                parameters: [String: JSONValue] = [:]) {
        self.ref = ref
        self.name = name
        self.capabilities = capabilities
        self.price = price
        self.parameters = parameters
    }
}

public enum ProviderAvailability: Sendable, Equatable {
    case available
    case unavailable(String)
}

// MARK: - Requests

public enum ModelRole: String, Codable, Sendable {
    case user, assistant
}

public enum ModelPart: Sendable, Equatable {
    case text(String)
    case toolCall(id: String, name: String, argumentsJSON: String)
    case toolResult(id: String, content: String)
}

public struct ModelMessage: Sendable, Equatable {
    public var role: ModelRole
    public var parts: [ModelPart]

    public init(role: ModelRole, parts: [ModelPart]) {
        self.role = role
        self.parts = parts
    }

    public static func user(_ text: String) -> ModelMessage { ModelMessage(role: .user, parts: [.text(text)]) }
    public static func assistant(_ text: String) -> ModelMessage { ModelMessage(role: .assistant, parts: [.text(text)]) }

    public var text: String {
        parts.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined()
    }
}

/// Tools are part of the protocol, but v1 gives models none (§3.1).
public struct ToolSpec: Sendable, Equatable {
    public var name: String
    public var description: String
    public var inputSchema: JSONValue

    public init(name: String, description: String, inputSchema: JSONValue) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
    }
}

public enum OutputFormat: Sendable, Equatable {
    case text
    /// JSON output. A nil schema asks for any JSON object.
    case json(schema: JSONValue?)
}

public struct ModelRequest: Sendable, Equatable {
    public var model: String
    public var system: String?
    public var messages: [ModelMessage]
    public var tools: [ToolSpec]
    public var output: OutputFormat
    public var maxOutputTokens: Int
    /// From config, passed through to the adapter.
    public var parameters: [String: JSONValue]
    /// For consent and the activity log.
    public var feature: Feature
    /// True when no one is looking at the screen, such as the charging task. Off-phone models need
    /// the feature's "Allow cloud in background" switch, and get no retries (§4.3, §4.6).
    public var background: Bool
    /// The recordings behind the text in this request. The outbound gate reads their Private marks
    /// at send time. The default, `.unknown`, counts as Private, so a request that does not say
    /// where its text came from never leaves the phone (§4.3).
    public var sources: TextSources
    /// How many passages the request carries, for the activity log. No text is logged.
    public var passageCount: Int

    public init(model: String, system: String? = nil, messages: [ModelMessage], tools: [ToolSpec] = [],
                output: OutputFormat = .text, maxOutputTokens: Int, parameters: [String: JSONValue] = [:],
                feature: Feature, background: Bool = false, sources: TextSources = .unknown, passageCount: Int = 0) {
        self.model = model
        self.system = system
        self.messages = messages
        self.tools = tools
        self.output = output
        self.maxOutputTokens = maxOutputTokens
        self.parameters = parameters
        self.feature = feature
        self.background = background
        self.sources = sources
        self.passageCount = passageCount
    }
}

/// Where the text in a request came from (§4.3).
public enum TextSources: Sendable, Equatable {
    /// Only text the owner typed or Keeper wrote, with nothing from a recording.
    case ownerTextOnly
    /// Text taken or derived from these recordings.
    case recordings(Set<String>)
    /// Not known. Counts as Private.
    case unknown
}

public struct TokenUsage: Sendable, Equatable, Codable {
    public var inputTokens: Int
    public var outputTokens: Int

    public init(inputTokens: Int, outputTokens: Int) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
    }
}

public enum StopReason: String, Sendable, Equatable {
    case complete, length, toolUse, refused
}

public enum ModelEvent: Sendable, Equatable {
    case text(String)
    case toolCall(id: String, name: String, argumentsJSON: String)
    case usage(TokenUsage)
    case finished(StopReason)

    /// Text or a tool call. Fallback is allowed only before the first of these (§3.3).
    var isOutput: Bool {
        switch self {
        case .text, .toolCall: true
        case .usage, .finished: false
        }
    }
}

public enum ModelError: Error, Sendable, Equatable {
    case notConfigured
    case unauthorized
    case rateLimited(retryAfter: TimeInterval?)
    case overBudget
    case offline
    case contextTooLong
    case server(status: Int)
    case invalidResponse
    /// The response held more than Keeper keeps in memory for one request: a body far ahead of its
    /// reader, or tool-call arguments past their cap. The request is stopped.
    case responseTooLarge
    /// An on-device model that is not ready, not enabled or not supported on this device. It may pass.
    case unavailable(String)
    /// The model does not support the language or locale of the request's text. Unlike `unavailable`,
    /// the same request meets it again however often it is retried.
    case unsupportedLanguage(String)
    /// The outbound gate or the usage ledger refused the request before anything was sent (§4.1, §4.3, §4.6).
    case blocked(OutboundRefusal)
}
