import Foundation

extension JSONValue {
    public subscript(key: String) -> JSONValue? {
        if case .object(let object) = self { object[key] } else { nil }
    }

    public var stringValue: String? {
        if case .string(let value) = self { value } else { nil }
    }

    public var intValue: Int? {
        guard case .number(let value) = self, value.isFinite, value >= 0, value < 1e15 else { return nil }
        return Int(value)
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let value) = self { value } else { nil }
    }

    static func parse(_ text: String) throws -> JSONValue {
        do {
            return try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
        } catch {
            throw ModelError.invalidResponse
        }
    }

    static func parse(_ data: Data) -> JSONValue? { try? JSONDecoder().decode(JSONValue.self, from: data) }

    /// Compact JSON bytes with sorted keys, so request bodies are deterministic.
    var bodyData: Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(self)) ?? Data("{}".utf8)
    }
}

/// What a wire adapter needs to build a request: a path under the base URL, headers and a body.
/// The transport turns it into a network request; this module has no network types.
public struct WireRequest: Sendable, Equatable {
    public enum Method: String, Sendable { case get = "GET", post = "POST" }
    public var method: Method
    /// Appended to the provider's base URL, such as "v1/messages" or "chat/completions".
    public var path: String
    public var headers: [String: String]
    public var body: Data?
    /// The output cap the body sends, for a model request. The ledger reserves for exactly this.
    public var outputCap: Int?

    public init(method: Method, path: String, headers: [String: String] = [:], body: Data? = nil, outputCap: Int? = nil) {
        self.method = method
        self.path = path
        self.headers = headers
        self.body = body
        self.outputCap = outputCap
    }
}

/// Memory bounds for decoding one response.
public enum WireLimits {
    /// The most a decoder holds for tool calls still arriving: their text (ids, names and arguments)
    /// plus `pendingToolCallOverheadBytes` for each call. A response past it fails with
    /// `ModelError.responseTooLarge` and is stopped.
    public static let maximumToolCallBytes = 1 << 20
    /// The most tool calls a decoder holds while they are still arriving. A call takes memory even
    /// with every field empty and sends no event until it is complete, so nothing else bounds them.
    /// One more fails the response with `ModelError.responseTooLarge`.
    public static let maximumPendingToolCalls = 64
    /// What each pending tool call counts against `maximumToolCallBytes` besides its text: its slot
    /// and bookkeeping, so empty calls cannot fill memory for free.
    public static let pendingToolCallOverheadBytes = 256

    static func size(_ id: String, _ name: String, _ arguments: String) -> Int {
        id.utf8.count + name.utf8.count + arguments.utf8.count
    }
}

/// A tool call still arriving, as a decoder holds it.
protocol PendingToolCall: Sendable {
    /// The bytes of its text: id, name and arguments.
    var size: Int { get }
}

/// The tool calls a decoder holds while they arrive, by stream index, within
/// `WireLimits.maximumPendingToolCalls` calls and `WireLimits.maximumToolCallBytes` bytes, each call
/// counting `WireLimits.pendingToolCallOverheadBytes` besides its text.
struct PendingToolCalls<Call: PendingToolCall>: Sendable {
    private var calls: [Int: Call] = [:]
    /// The bytes held, overheads included.
    private(set) var heldBytes = 0

    var isEmpty: Bool { calls.isEmpty }
    var count: Int { calls.count }

    subscript(index: Int) -> Call? { calls[index] }

    private static func held(_ call: Call) -> Int { WireLimits.pendingToolCallOverheadBytes + call.size }

    /// Keeps `call` at `index`, replacing any call there. Throws `responseTooLarge`, holding nothing
    /// new, when that would pass either limit.
    mutating func hold(_ call: Call, at index: Int) throws {
        let previous = calls[index]
        if previous == nil, calls.count >= WireLimits.maximumPendingToolCalls {
            AILog.notice(.transport, "too many tool calls")
            throw ModelError.responseTooLarge
        }
        let total = heldBytes - (previous.map(Self.held) ?? 0) + Self.held(call)
        guard total <= WireLimits.maximumToolCallBytes else {
            AILog.notice(.transport, "tool call too large")
            throw ModelError.responseTooLarge
        }
        calls[index] = call
        heldBytes = total
    }

    mutating func remove(at index: Int) -> Call? {
        guard let call = calls.removeValue(forKey: index) else { return nil }
        heldBytes -= Self.held(call)
        return call
    }

    /// Every call, by index, and holds none.
    mutating func removeAll() -> [Call] {
        defer { calls.removeAll(); heldBytes = 0 }
        return calls.keys.sorted().map { calls[$0]! }
    }
}

/// Decodes one provider's event stream into model events.
public protocol ModelStreamDecoder: Sendable {
    mutating func decode(_ event: ServerSentEvent) throws -> [ModelEvent]
    /// Called when the byte stream ends. Returns any last events, or throws when the stream was cut short.
    mutating func finish() throws -> [ModelEvent]
    /// The usage the provider reported so far, for the ledger, even if the stream failed later.
    var reportedUsage: TokenUsage? { get }
    var isFinished: Bool { get }
}

/// Maps HTTP statuses and error payloads to `ModelError`. Error bodies may echo input, so they are
/// read only to choose an error type and never logged or stored.
public enum ProviderErrors {
    /// Request parameters the config may not override. The output cap in particular must stay the
    /// one the ledger reserved for.
    public static let reservedParameters: Set<String> = [
        "model", "messages", "system", "stream", "stream_options", "max_tokens", "max_completion_tokens",
        "max_output_tokens", "tools", "tool_choice", "output_config", "response_format", "n",
    ]

    public static func error(status: Int, retryAfter: TimeInterval?, body: Data?) -> ModelError {
        switch status {
        case 401, 403: return .unauthorized
        case 413: return .contextTooLong
        case 429: return .rateLimited(retryAfter: retryAfter)
        case 400, 422:
            if let body, let json = JSONValue.parse(body), payloadSaysTooLong(json) { return .contextTooLong }
            return .server(status: status)
        default: return .server(status: status)
        }
    }

    /// An error object inside a stream (Anthropic's `error` event, or an OpenAI-compatible chunk with `error`).
    public static func error(payload: JSONValue) -> ModelError {
        let error = payload["error"] ?? payload
        let type = error["type"]?.stringValue ?? error["code"]?.stringValue ?? ""
        if payloadSaysTooLong(payload) { return .contextTooLong }
        switch type {
        case "rate_limit_error", "rate_limit_exceeded", "insufficient_quota": return .rateLimited(retryAfter: nil)
        case "overloaded_error": return .server(status: 529)
        case "authentication_error", "permission_error", "invalid_api_key": return .unauthorized
        case "request_too_large": return .contextTooLong
        case "invalid_request_error": return .server(status: 400)
        case "api_error", "server_error": return .server(status: 500)
        default: return .server(status: 500)
        }
    }

    static func payloadSaysTooLong(_ payload: JSONValue) -> Bool {
        let error = payload["error"] ?? payload
        if error["code"]?.stringValue == "context_length_exceeded" { return true }
        if error["type"]?.stringValue == "request_too_large" { return true }
        let message = error["message"]?.stringValue?.lowercased() ?? ""
        return message.contains("prompt is too long") || message.contains("context length") || message.contains("context window")
    }

    /// `retry-after` as seconds or an HTTP date.
    public static func retryAfter(_ header: String?, now: Date = Date()) -> TimeInterval? {
        guard let header = header?.trimmingCharacters(in: .whitespaces), !header.isEmpty else { return nil }
        if let seconds = Double(header), seconds.isFinite, seconds >= 0 { return min(seconds, maximumRetryAfter) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = formatter.date(from: header) else { return nil }
        return min(max(0, date.timeIntervalSince(now)), maximumRetryAfter)
    }

    /// "in 30 seconds", "in 5 minutes", "in 2 hours", for a wait of any size: never traps.
    public static func waitDescription(_ seconds: TimeInterval) -> String {
        let clamped = seconds.isFinite ? min(max(seconds, 0), maximumRetryAfter) : maximumRetryAfter
        let whole = Int(clamped.rounded(.up))
        if whole < 120 { return "in \(whole) second\(whole == 1 ? "" : "s")" }
        if whole < 7_200 { return "in \((whole + 59) / 60) minutes" }
        return "in \((whole + 3_599) / 3_600) hours"
    }

    /// The longest `retry-after` Keeper keeps: a day. Anything larger is clamped, so a hostile value
    /// cannot overflow a conversion later.
    public static let maximumRetryAfter: TimeInterval = 86_400
}

/// Model-list parsing shared by both wire formats.
public enum ModelListParser {
    /// Ids that name embedding, audio, image or moderation models rather than chat models.
    static let nonChatMarkers = ["embed", "tts", "whisper", "dall-e", "image", "audio", "realtime", "moderation",
                                 "transcribe", "sora", "speech"]

    /// `{ "data": [{ "id": … }] }`, as OpenAI, Ollama and Anthropic return it. Context sizes are kept
    /// when the list gives them. Prices never come from a live list (§4.6).
    public static func parse(_ data: Data) throws -> [ModelEntry] {
        guard let json = JSONValue.parse(data), let items = json["data"]?.arrayValue else { throw ModelError.invalidResponse }
        var seen: Set<String> = []
        return items.compactMap { item in
            guard let id = item["id"]?.stringValue, !id.isEmpty, id.utf8.count <= 200,
                  !id.contains(where: \.isWhitespace), seen.insert(id).inserted else { return nil }
            let lower = id.lowercased()
            guard !nonChatMarkers.contains(where: { lower.contains($0) }) else { return nil }
            let context = item["max_input_tokens"]?.intValue ?? item["context_window"]?.intValue
            let output = item["max_tokens"]?.intValue
            return ModelEntry(id: id, name: item["display_name"]?.stringValue, context: context.flatMap { $0 > 0 ? $0 : nil },
                              maxOutput: output.flatMap { $0 > 0 ? $0 : nil })
        }
    }
}

extension ModelRequest {
    /// The config's parameters without the keys this layer owns.
    var passThroughParameters: [String: JSONValue] {
        parameters.filter { !ProviderErrors.reservedParameters.contains($0.key) }
    }

    var jsonInstruction: String? {
        guard case .json(let schema) = output else { return nil }
        if let schema { return "Reply with one JSON object that matches this JSON schema, and nothing else: \(schema.jsonText)" }
        return "Reply with one JSON object and nothing else."
    }
}
