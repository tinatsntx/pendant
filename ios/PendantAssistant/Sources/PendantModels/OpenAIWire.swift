import Foundation

/// OpenAI-compatible chat completions: `POST …/chat/completions` with server-sent events (§3.2).
/// OpenAI, Ollama, LM Studio and llama.cpp's server speak it.
public enum OpenAIChatWire {
    public static func chatRequest(_ request: ModelRequest, headers: [String: String], maxTokensField: String?) -> WireRequest {
        var body: [String: JSONValue] = request.passThroughParameters
        body["model"] = .string(request.model)
        body["stream"] = .bool(true)
        // Ask for a final usage chunk. Servers that ignore it report no usage, and the ledger then
        // keeps the reservation's worst case.
        body["stream_options"] = .object(["include_usage": .bool(true)])
        // Exactly one output cap, in a field these servers honor: the ledger reserved for this value.
        let cap = max(1, request.maxOutputTokens)
        body[OutputCapField.field(kind: ProviderKind.openAIChatCompletions, configured: maxTokensField)] = .number(Double(cap))
        var messages: [JSONValue] = []
        var system = request.system
        switch request.output {
        case .text: break
        case .json(let schema?):
            body["response_format"] = .object([
                "type": .string("json_schema"),
                "json_schema": .object(["name": .string("keeper_output"), "schema": schema, "strict": .bool(true)]),
            ])
        case .json(nil):
            body["response_format"] = .object(["type": .string("json_object")])
            system = [system, request.jsonInstruction].compactMap { $0 }.joined(separator: "\n\n")
        }
        if let system, !system.isEmpty { messages.append(.object(["role": .string("system"), "content": .string(system)])) }
        for message in request.messages { messages.append(contentsOf: Self.messages(message)) }
        body["messages"] = .array(messages)
        if !request.tools.isEmpty {
            body["tools"] = .array(request.tools.map { tool in
                .object(["type": .string("function"),
                         "function": .object(["name": .string(tool.name), "description": .string(tool.description),
                                              "parameters": tool.inputSchema])])
            })
        }
        var allHeaders = headers
        allHeaders["content-type"] = "application/json"
        allHeaders["accept"] = "text/event-stream"
        return WireRequest(method: .post, path: "chat/completions", headers: allHeaders, body: JSONValue.object(body).bodyData,
                           outputCap: cap)
    }

    public static func modelsRequest(headers: [String: String]) -> WireRequest {
        WireRequest(method: .get, path: "models", headers: headers.merging(["accept": "application/json"]) { $1 })
    }

    static func messages(_ message: ModelMessage) -> [JSONValue] {
        var result: [JSONValue] = []
        var text = ""
        var calls: [JSONValue] = []
        for part in message.parts {
            switch part {
            case .text(let value): text += value
            case .toolCall(let id, let name, let arguments):
                calls.append(.object(["id": .string(id), "type": .string("function"),
                                      "function": .object(["name": .string(name), "arguments": .string(arguments)])]))
            case .toolResult(let id, let content):
                result.append(.object(["role": .string("tool"), "tool_call_id": .string(id), "content": .string(content)]))
            }
        }
        if !text.isEmpty || !calls.isEmpty || result.isEmpty {
            var object: [String: JSONValue] = ["role": .string(message.role.rawValue), "content": text.isEmpty && !calls.isEmpty ? .null : .string(text)]
            if !calls.isEmpty { object["tool_calls"] = .array(calls) }
            result.insert(.object(object), at: 0)
        }
        return result
    }
}

/// Turns chat-completion chunks into model events. `[DONE]` ends the stream.
public struct OpenAIStreamDecoder: ModelStreamDecoder {
    private struct ToolCall: Sendable {
        var id = ""; var name = ""; var arguments = ""
        var size: Int { WireLimits.size(id, name, arguments) }
    }

    private var calls: [Int: ToolCall] = [:]
    /// The size of every tool call still arriving, held within `WireLimits.maximumToolCallBytes`.
    private var toolBytes = 0
    private var usage: TokenUsage?
    private var stopReason: StopReason?
    public private(set) var isFinished = false

    public init() {}

    public var reportedUsage: TokenUsage? { usage }

    public mutating func decode(_ event: ServerSentEvent) throws -> [ModelEvent] {
        guard !isFinished else { return [] }
        let data = event.data.trimmingCharacters(in: .whitespaces)
        if data == "[DONE]" { return complete() }
        let json = try JSONValue.parse(data)
        if json["error"] != nil || event.event == "error" { throw ProviderErrors.error(payload: json) }
        if let reported = json["usage"], case .object = reported,
           let input = reported["prompt_tokens"]?.intValue, let output = reported["completion_tokens"]?.intValue {
            usage = TokenUsage(inputTokens: input, outputTokens: output)
        }
        var events: [ModelEvent] = []
        for choice in json["choices"]?.arrayValue ?? [] where (choice["index"]?.intValue ?? 0) == 0 {
            let delta = choice["delta"]
            if let text = delta?["content"]?.stringValue, !text.isEmpty { events.append(.text(text)) }
            for call in delta?["tool_calls"]?.arrayValue ?? [] {
                let index = call["index"]?.intValue ?? 0
                var current = calls[index] ?? ToolCall()
                if let id = call["id"]?.stringValue { current.id = id }
                if let name = call["function"]?["name"]?.stringValue { current.name += name }
                if let arguments = call["function"]?["arguments"]?.stringValue { current.arguments += arguments }
                let total = toolBytes - (calls[index]?.size ?? 0) + current.size
                guard total <= WireLimits.maximumToolCallBytes else {
                    AILog.notice(.transport, "tool call too large")
                    throw ModelError.responseTooLarge
                }
                calls[index] = current
                toolBytes = total
            }
            if let reason = choice["finish_reason"]?.stringValue {
                stopReason = Self.stopReason(reason)
                events += flushToolCalls()
            }
        }
        return events
    }

    public mutating func finish() throws -> [ModelEvent] {
        if isFinished { return [] }
        // Some compatible servers close the stream after the finish reason without `[DONE]`.
        guard stopReason != nil else { throw ModelError.invalidResponse }
        return complete()
    }

    private mutating func complete() -> [ModelEvent] {
        isFinished = true
        let pendingCalls = !calls.isEmpty
        var events = flushToolCalls()
        if let usage { events.append(.usage(usage)) }
        events.append(.finished(stopReason ?? (pendingCalls ? .toolUse : .complete)))
        return events
    }

    private mutating func flushToolCalls() -> [ModelEvent] {
        defer { calls.removeAll(); toolBytes = 0 }
        return calls.keys.sorted().compactMap { index in
            let call = calls[index]!
            guard !call.name.isEmpty else { return nil }
            return .toolCall(id: call.id, name: call.name, argumentsJSON: call.arguments.isEmpty ? "{}" : call.arguments)
        }
    }

    static func stopReason(_ text: String) -> StopReason {
        switch text {
        case "length": .length
        case "tool_calls", "function_call": .toolUse
        case "content_filter": .refused
        default: .complete
        }
    }
}
