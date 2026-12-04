import Foundation
import Testing
@testable import PendantModels

/// Feeds `bytes` in chunks of `size` and returns every event.
private func parse(_ bytes: [UInt8], chunk size: Int) throws -> [ServerSentEvent] {
    var parser = ServerSentEventParser()
    var events: [ServerSentEvent] = []
    var index = 0
    while index < bytes.count {
        events += try parser.feed(bytes[index..<min(index + size, bytes.count)])
        index += size
    }
    return events
}

private func decode<D: ModelStreamDecoder>(_ decoder: D, _ events: [ServerSentEvent]) throws -> [ModelEvent] {
    var decoder = decoder
    var output: [ModelEvent] = []
    for event in events { output += try decoder.decode(event) }
    output += try decoder.finish()
    return output
}

private func text(_ events: [ModelEvent]) -> String {
    events.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined()
}

@Suite struct ServerSentEventParserTests {
    @Test(arguments: ["anthropic-text.sse", "anthropic-tool.sse", "openai-text.sse", "openai-tool.sse"])
    func everyChunkSizeGivesTheSameEvents(_ name: String) throws {
        let bytes = Array(try fixture(name).utf8)
        let whole = try parse(bytes, chunk: bytes.count)
        #expect(!whole.isEmpty)
        // Every split point, including inside multibyte characters and between CR and LF.
        for size in [1, 2, 3, 5, 7, 13, 64] {
            #expect(try parse(bytes, chunk: size) == whole, "chunk size \(size)")
        }
    }

    @Test func multibyteCharactersSplitAcrossChunksSurvive() throws {
        let line = "data: café ☕ 日本語 🪁\n\n"
        let bytes = Array(line.utf8)
        for cut in 1..<bytes.count {
            var parser = ServerSentEventParser()
            let events = try parser.feed(bytes[..<cut]) + parser.feed(bytes[cut...])
            #expect(events == [ServerSentEvent(data: "café ☕ 日本語 🪁")], "cut at \(cut)")
        }
    }

    @Test func lineEndingsCommentsAndFields() throws {
        var parser = ServerSentEventParser()
        let crlf = try parser.feed(Array("event: a\r".utf8)) + parser.feed(Array("\ndata: one\r\ndata:two\r\n\r\n".utf8))
        #expect(crlf == [ServerSentEvent(event: "a", data: "one\ntwo")])
        let cr = try parser.feed(Array(": comment\rdata: x\r\rid: 7\rretry: 10\rdata\r\r".utf8))
        #expect(cr == [ServerSentEvent(data: "x"), ServerSentEvent(data: "")])
        // A blank line with no data dispatches nothing.
        #expect(try parser.feed(Array("event: lonely\n\n".utf8)).isEmpty)
    }

    @Test func aByteOrderMarkAtTheStartIsIgnored() throws {
        var parser = ServerSentEventParser()
        #expect(try parser.feed([0xEF, 0xBB, 0xBF] + Array("data: x\n\n".utf8)) == [ServerSentEvent(data: "x")])
    }

    @Test func anUnfinishedEventIsReportedAndNotDispatched() throws {
        var parser = ServerSentEventParser()
        #expect(try parser.feed(Array("data: half".utf8)).isEmpty)
        #expect(parser.hasPartialEvent)
    }

    @Test func anEndlessLineIsRefused() throws {
        var parser = ServerSentEventParser()
        #expect(throws: ServerSentEventParser.ParseError.lineTooLong) {
            _ = try parser.feed([UInt8](repeating: 0x61, count: ServerSentEventParser.maximumLineBytes + 1))
        }
    }
}

@Suite struct AnthropicStreamTests {
    @Test func textUsageAndStopReason() throws {
        let events = try decode(AnthropicStreamDecoder(), parse(Array(try fixture("anthropic-text.sse").utf8), chunk: 3))
        #expect(text(events) == "The synthetic kite is purple — café ☕ 日本語 🪁 [1].")
        #expect(events.suffix(2) == [.usage(TokenUsage(inputTokens: 1200, outputTokens: 42)), .finished(.complete)])
    }

    @Test func toolUseIsAssembledFromPartialJSON() throws {
        let events = try decode(AnthropicStreamDecoder(), parse(Array(try fixture("anthropic-tool.sse").utf8), chunk: 11))
        #expect(events.contains(.toolCall(id: "toolu_synthetic_1", name: "search_transcripts", argumentsJSON: #"{"query": "kite", "days": 7}"#)))
        #expect(events.last == .finished(.toolUse))
    }

    @Test func anErrorEventMidStreamThrowsAndKeepsReportedUsage() throws {
        var decoder = AnthropicStreamDecoder()
        var output: [ModelEvent] = []
        #expect(throws: ModelError.server(status: 529)) {
            for event in try parse(Array(try fixture("anthropic-error.sse").utf8), chunk: 4) { output += try decoder.decode(event) }
        }
        #expect(text(output) == "Partial synthetic")
        #expect(decoder.reportedUsage == TokenUsage(inputTokens: 500, outputTokens: 1))
    }

    @Test func aStreamWithoutMessageStopIsInvalid() throws {
        var decoder = AnthropicStreamDecoder()
        let events = try parse(Array(try fixture("anthropic-text.sse").utf8), chunk: 50)
        for event in events.dropLast() { _ = try decoder.decode(event) }
        #expect(throws: ModelError.invalidResponse) { try decoder.finish() }
    }

    @Test func errorTypesMapToModelErrors() {
        #expect(ProviderErrors.error(payload: .object(["error": .object(["type": .string("rate_limit_error")])])) == .rateLimited(retryAfter: nil))
        #expect(ProviderErrors.error(payload: .object(["error": .object(["type": .string("authentication_error")])])) == .unauthorized)
        #expect(ProviderErrors.error(payload: .object(["error": .object(["type": .string("invalid_request_error"),
                                                                         "message": .string("prompt is too long: 1200000 tokens")])])) == .contextTooLong)
    }
}

@Suite struct OpenAIStreamTests {
    @Test func textUsageAndDone() throws {
        let crlf = try fixture("openai-text.sse").replacingOccurrences(of: "\n", with: "\r\n")
        let events = try decode(OpenAIStreamDecoder(), parse(Array(crlf.utf8), chunk: 5))
        #expect(text(events) == "The synthetic kite is purple — café ☕ 日本語 🪁.")
        #expect(events.suffix(2) == [.usage(TokenUsage(inputTokens: 900, outputTokens: 30)), .finished(.complete)])
    }

    @Test func toolCallsAreAssembled() throws {
        let events = try decode(OpenAIStreamDecoder(), parse(Array(try fixture("openai-tool.sse").utf8), chunk: 9))
        #expect(events == [.toolCall(id: "call_synthetic_1", name: "search_transcripts", argumentsJSON: #"{"query": "kite"}"#),
                           .finished(.toolUse)])
    }

    @Test func anErrorChunkThrows() throws {
        #expect(throws: ModelError.server(status: 500)) {
            _ = try decode(OpenAIStreamDecoder(), parse(Array(try fixture("openai-error.sse").utf8), chunk: 6))
        }
    }

    @Test func aTruncatedStreamIsInvalid() throws {
        #expect(throws: ModelError.invalidResponse) {
            _ = try decode(OpenAIStreamDecoder(), parse(Array(try fixture("openai-truncated.sse").utf8), chunk: 6))
        }
    }

    @Test func eventsAfterDoneAreIgnored() throws {
        var decoder = OpenAIStreamDecoder()
        #expect(try decoder.decode(ServerSentEvent(data: "[DONE]")) == [.finished(.complete)])
        #expect(try decoder.decode(ServerSentEvent(data: #"{"choices":[{"index":0,"delta":{"content":"late"}}]}"#)).isEmpty)
    }
}

@Suite struct WireRequestTests {
    @Test func anthropicBodyKeepsTheOutputCapAndDropsReservedParameters() throws {
        var request = askRequest()
        request.parameters = ["max_tokens": .number(999_999), "top_k": .number(5), "stream": .bool(false)]
        let wire = AnthropicMessagesWire.messagesRequest(request, headers: ["anthropic-version": "2023-06-01"])
        let body = try JSONDecoder().decode(JSONValue.self, from: try #require(wire.body))
        #expect(wire.path == "v1/messages")
        #expect(body["max_tokens"] == .number(1000))
        #expect(body["stream"] == .bool(true))
        #expect(body["top_k"] == .number(5))
        #expect(body["system"] == .string(markerSystem))
        #expect(body["messages"] == .array([.object(["role": .string("user"),
                                                      "content": .array([.object(["type": .string("text"), "text": .string(markerPrompt)])])])]))
        #expect(body["temperature"] == nil)
        #expect(wire.headers["anthropic-version"] == "2023-06-01")
    }

    @Test func anthropicJSONSchemaUsesOutputConfig() throws {
        var request = askRequest()
        request.output = .json(schema: .object(["type": .string("object")]))
        let body = try JSONDecoder().decode(JSONValue.self, from: try #require(AnthropicMessagesWire.messagesRequest(request, headers: [:]).body))
        #expect(body["output_config"]?["format"]?["type"] == .string("json_schema"))
    }

    @Test func openAIBodyUsesTheConfiguredMaxTokensFieldAndAsksForUsage() throws {
        let wire = OpenAIChatWire.chatRequest(askRequest(model: "chat-model"), headers: [:], maxTokensField: "max_completion_tokens")
        let body = try JSONDecoder().decode(JSONValue.self, from: try #require(wire.body))
        #expect(wire.path == "chat/completions")
        #expect(body["max_completion_tokens"] == .number(1000))
        #expect(body["max_tokens"] == nil)
        #expect(body["stream_options"]?["include_usage"] == .bool(true))
        #expect(body["messages"]?.arrayValue?.first?["role"] == .string("system"))
        let ollama = try JSONDecoder().decode(JSONValue.self, from: try #require(OpenAIChatWire.chatRequest(askRequest(), headers: [:], maxTokensField: nil).body))
        #expect(ollama["max_tokens"] == .number(1000))
    }

    @Test func retryAfterReadsSecondsAndDates() {
        let now = Date(timeIntervalSince1970: 1_764_720_000)
        #expect(ProviderErrors.retryAfter("7", now: now) == 7)
        #expect(ProviderErrors.retryAfter("Wed, 03 Dec 2025 00:00:30 GMT", now: now) == 30)
        #expect(ProviderErrors.retryAfter("soon", now: now) == nil)
        #expect(ProviderErrors.error(status: 429, retryAfter: 3, body: nil) == .rateLimited(retryAfter: 3))
        #expect(ProviderErrors.error(status: 401, retryAfter: nil, body: nil) == .unauthorized)
        #expect(ProviderErrors.error(status: 400, retryAfter: nil,
                                     body: Data(#"{"error":{"code":"context_length_exceeded","message":"x"}}"#.utf8)) == .contextTooLong)
        #expect(ProviderErrors.error(status: 503, retryAfter: nil, body: nil) == .server(status: 503))
    }

    @Test func modelListsSkipNonChatModelsAndDuplicates() throws {
        let openAI = try ModelListParser.parse(Data(try fixture("models-openai.json").utf8))
        #expect(openAI.map(\.id) == ["chat-model", "llama-synthetic:8b"])
        #expect(openAI.allSatisfy { $0.price == nil })
        let anthropic = try ModelListParser.parse(Data(try fixture("models-anthropic.json").utf8))
        #expect(anthropic.first?.context == 1_000_000)
        #expect(throws: ModelError.invalidResponse) { try ModelListParser.parse(Data("[]".utf8)) }
    }
}
