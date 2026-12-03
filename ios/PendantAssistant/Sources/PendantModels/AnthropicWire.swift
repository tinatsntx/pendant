import Foundation

/// The Anthropic Messages API: `POST v1/messages` with server-sent events (§3.2).
public enum AnthropicMessagesWire {
    /// The request body. Current Claude models reject sampling parameters, so none are added here;
    /// the config's own `parameters` pass through, except the keys this layer owns.
    public static func messagesRequest(_ request: ModelRequest, headers: [String: String]) -> WireRequest {
        var body: [String: JSONValue] = request.passThroughParameters
        body["model"] = .string(request.model)
        let cap = max(1, request.maxOutputTokens)
        body["max_tokens"] = .number(Double(cap))
        body["stream"] = .bool(true)
        body["messages"] = .array(request.messages.map(message))
        var system = request.system
        switch request.output {
        case .text: break
        case .json(let schema?):
            body["output_config"] = .object(["format": .object(["type": .string("json_schema"), "schema": schema])])
        case .json(nil):
            system = [system, request.jsonInstruction].compactMap { $0 }.joined(separator: "\n\n")
        }
        if let system, !system.isEmpty { body["system"] = .string(system) }
        if !request.tools.isEmpty {
            body["tools"] = .array(request.tools.map { tool in
                .object(["name": .string(tool.name), "description": .string(tool.description), "input_schema": tool.inputSchema])
            })
        }
        var allHeaders = headers
        allHeaders["content-type"] = "application/json"
        allHeaders["accept"] = "text/event-stream"
        return WireRequest(method: .post, path: "v1/messages", headers: allHeaders, body: JSONValue.object(body).bodyData,
                           outputCap: cap)
    }

    public static func modelsRequest(headers: [String: String]) -> WireRequest {
        WireRequest(method: .get, path: "v1/models", headers: headers.merging(["accept": "application/json"]) { $1 })
    }

    static func message(_ message: ModelMessage) -> JSONValue {
        let blocks: [JSONValue] = message.parts.map { part in
            switch part {
            case .text(let text):
                return .object(["type": .string("text"), "text": .string(text)])
            case .toolCall(let id, let name, let arguments):
                let input = (try? JSONValue.parse(arguments)) ?? .object([:])
                return .object(["type": .string("tool_use"), "id": .string(id), "name": .string(name), "input": input])
            case .toolResult(let id, let content):
                return .object(["type": .string("tool_result"), "tool_use_id": .string(id), "content": .string(content)])
            }
        }
        return .object(["role": .string(message.role.rawValue), "content": .array(blocks)])
    }
}

/// Turns Anthropic stream events into model events. Thinking blocks and unknown events are skipped.
public struct AnthropicStreamDecoder: ModelStreamDecoder {
    private struct ToolBlock: Sendable {
        var id: String; var name: String; var json: String
        var size: Int { WireLimits.size(id, name, json) }
    }

    private var tools: [Int: ToolBlock] = [:]
    /// The size of every tool block still arriving.
    private var toolBytes = 0
    private var inputTokens: Int?
    private var outputTokens = 0
    private var stopReason: StopReason?
    public private(set) var isFinished = false

    public init() {}

    public var reportedUsage: TokenUsage? {
        inputTokens.map { TokenUsage(inputTokens: $0, outputTokens: outputTokens) }
    }

    public mutating func decode(_ event: ServerSentEvent) throws -> [ModelEvent] {
        guard !isFinished else { return [] }
        let type = event.event
        if type == "ping" { return [] }
        let json = try JSONValue.parse(event.data)
        switch type ?? json["type"]?.stringValue {
        case "error":
            throw ProviderErrors.error(payload: json)
        case "message_start":
            let usage = json["message"]?["usage"]
            inputTokens = Self.inputTokens(usage)
            outputTokens = usage?["output_tokens"]?.intValue ?? 0
            return []
        case "content_block_start":
            let index = json["index"]?.intValue ?? 0
            let block = json["content_block"]
            switch block?["type"]?.stringValue {
            case "tool_use":
                guard let id = block?["id"]?.stringValue, let name = block?["name"]?.stringValue else { throw ModelError.invalidResponse }
                try hold(ToolBlock(id: id, name: name, json: ""), at: index)
                return []
            case "text":
                if let text = block?["text"]?.stringValue, !text.isEmpty { return [.text(text)] }
                return []
            default:
                return []
            }
        case "content_block_delta":
            let index = json["index"]?.intValue ?? 0
            let delta = json["delta"]
            switch delta?["type"]?.stringValue {
            case "text_delta":
                guard let text = delta?["text"]?.stringValue else { throw ModelError.invalidResponse }
                return text.isEmpty ? [] : [.text(text)]
            case "input_json_delta":
                guard var tool = tools[index] else { return [] }
                tool.json += delta?["partial_json"]?.stringValue ?? ""
                try hold(tool, at: index)
                return []
            default:
                return []
            }
        case "content_block_stop":
            let index = json["index"]?.intValue ?? 0
            guard let tool = tools.removeValue(forKey: index) else { return [] }
            toolBytes -= tool.size
            return [.toolCall(id: tool.id, name: tool.name, argumentsJSON: tool.json.isEmpty ? "{}" : tool.json)]
        case "message_delta":
            if let reason = json["delta"]?["stop_reason"]?.stringValue { stopReason = Self.stopReason(reason) }
            if let usage = json["usage"] {
                if let output = usage["output_tokens"]?.intValue { outputTokens = output }
                if let input = Self.inputTokens(usage) { inputTokens = input }
            }
            return []
        case "message_stop":
            isFinished = true
            var events: [ModelEvent] = []
            if let usage = reportedUsage { events.append(.usage(usage)) }
            events.append(.finished(stopReason ?? .complete))
            return events
        default:
            return []
        }
    }

    /// Keeps a tool block that is still arriving, within `WireLimits.maximumToolCallBytes` for all of
    /// them together.
    private mutating func hold(_ tool: ToolBlock, at index: Int) throws {
        let total = toolBytes - (tools[index]?.size ?? 0) + tool.size
        guard total <= WireLimits.maximumToolCallBytes else {
            AILog.notice(.transport, "tool call too large")
            throw ModelError.responseTooLarge
        }
        tools[index] = tool
        toolBytes = total
    }

    public mutating func finish() throws -> [ModelEvent] {
        guard isFinished else { throw ModelError.invalidResponse }
        return []
    }

    /// Input tokens including any cache reads and writes, which are billed input too.
    private static func inputTokens(_ usage: JSONValue?) -> Int? {
        guard let usage, let input = usage["input_tokens"]?.intValue else { return nil }
        return input + (usage["cache_creation_input_tokens"]?.intValue ?? 0) + (usage["cache_read_input_tokens"]?.intValue ?? 0)
    }

    static func stopReason(_ text: String) -> StopReason {
        switch text {
        case "max_tokens", "model_context_window_exceeded": .length
        case "tool_use": .toolUse
        case "refusal": .refused
        default: .complete
        }
    }
}
