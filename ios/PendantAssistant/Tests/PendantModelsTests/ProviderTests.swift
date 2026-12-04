import Foundation
import Testing
@testable import PendantModels
import PendantModelsTesting

@Test func theFakeProviderStreamsItsScript() async throws {
    let provider = ScriptedModelProvider(script: [
        .text("Synthetic"), .pause(milliseconds: 5), .text(" reply"),
        .event(.toolCall(id: "t1", name: "search_transcripts", argumentsJSON: #"{"q":"kite"}"#)),
        .event(.usage(TokenUsage(inputTokens: 12, outputTokens: 3))), .event(.finished(.toolUse)),
    ])
    var events: [ModelEvent] = []
    for try await event in provider.send(syntheticRequest) { events.append(event) }
    #expect(events == [.text("Synthetic"), .text(" reply"),
                       .toolCall(id: "t1", name: "search_transcripts", argumentsJSON: #"{"q":"kite"}"#),
                       .usage(TokenUsage(inputTokens: 12, outputTokens: 3)), .finished(.toolUse)])
    #expect(provider.probe.completions == 1)
    #expect(provider.probe.cancellations == 0)
    #expect(try await provider.models().map(\.ref) == [ModelRef(provider: "fake", model: "scripted")])
}

@Test func theFakeProviderReportsRefusalsAndErrors() async throws {
    var events: [ModelEvent] = []
    for try await event in ScriptedModelProvider(script: [.event(.finished(.refused))]).send(syntheticRequest) {
        events.append(event)
    }
    #expect(events == [.finished(.refused)])
    await #expect(throws: ModelError.rateLimited(retryAfter: 30)) {
        for try await _ in ScriptedModelProvider(script: [.fail(.rateLimited(retryAfter: 30))]).send(syntheticRequest) {}
    }
}

@Test func cancellingTheConsumerStopsTheProvider() async throws {
    let probe = ScriptProbe()
    let provider = ScriptedModelProvider(script: [.text("first"), .hang, .text("never")], probe: probe)
    let consumer = Task {
        var received: [ModelEvent] = []
        do {
            for try await event in provider.send(syntheticRequest) { received.append(event) }
        } catch {}
        return received
    }
    try await waitUntil { probe.requests.count == 1 }
    try await Task.sleep(nanoseconds: 20_000_000)
    consumer.cancel()
    let received = await consumer.value
    #expect(!received.contains(.text("never")))
    try await waitUntil { probe.cancellations == 1 }
    #expect(probe.completions == 0)
}

@Test func cancellingARoutedStreamStopsTheModel() async throws {
    let probe = ScriptProbe()
    let routed = router(try catalog(), scripts: ["apple": [.text("first"), .hang]], probe: probe)
    let consumer = Task {
        var received: [RoutedEvent] = []
        do {
            for try await event in routed.stream(syntheticRequest, context: RoutingContext(feature: .ask)) {
                received.append(event)
            }
        } catch {}
        return received
    }
    try await waitUntil { probe.requests.count == 1 }
    try await Task.sleep(nanoseconds: 20_000_000)
    consumer.cancel()
    let received = await consumer.value
    #expect(received.allSatisfy { if case .fellBack = $0 { false } else { true } })
    try await waitUntil { probe.cancellations == 1 }
    #expect(probe.completions == 0)
}

@Test func appleProviderPromptsAndChecks() async throws {
    var request = syntheticRequest
    request.messages = [.user("First synthetic question"), .assistant("First synthetic answer"), .user("Follow-up")]
    request.output = .json(schema: .object(["type": .string("object")]))
    #expect(AppleOnDeviceProvider.prompt(for: request.messages) ==
            "Earlier conversation:\nUser: First synthetic question\nAssistant: First synthetic answer\n\nCurrent message:\nFollow-up")
    #expect(AppleOnDeviceProvider.prompt(for: [.user("Only")]) == "Only")
    let instructions = try #require(AppleOnDeviceProvider.instructions(for: request))
    #expect(instructions.hasPrefix("Answer from the synthetic notes.\n\nReply with one JSON object only"))
    #expect(instructions.hasSuffix(#"{"type":"object"}"#))
    #expect(try AppleOnDeviceProvider.validatedJSON("```json\n{\"a\": 1}\n```") == #"{"a": 1}"#)
    #expect(throws: ModelError.invalidResponse) { try AppleOnDeviceProvider.validatedJSON("Sure! {a:1}") }

    let spec = try #require(try catalog().provider("apple"))
    let provider = AppleOnDeviceProvider(spec: spec)
    #expect(provider.descriptor.locality == .onDevice)
    #expect(provider.descriptor.host == nil)
    #expect(try await provider.models().map(\.ref) == [ModelRef(provider: "apple", model: "system")])
    // Availability depends on the machine. It must answer without crashing either way.
    _ = await provider.availability()

    var withTools = syntheticRequest
    withTools.tools = [ToolSpec(name: "t", description: "synthetic", inputSchema: .object([:]))]
    await #expect(throws: ModelError.self) { for try await _ in provider.send(withTools) {} }
    #if !canImport(FoundationModels)
    #expect(await provider.availability() != .available)
    await #expect(throws: ModelError.self) { for try await _ in provider.send(syntheticRequest) {} }
    #endif
}

/// Waits for a condition, up to `seconds`. The deadline only matters when the test fails, so it is
/// generous: a loaded machine can take seconds to schedule a task.
func waitUntil(_ condition: @Sendable () -> Bool, seconds: Double = 30) async throws {
    let deadline = Date().addingTimeInterval(seconds)
    while !condition() {
        guard Date() < deadline else { throw CancellationError() }
        try await Task.sleep(nanoseconds: 5_000_000)
    }
}

// Review finding (Codex bot, PR #14): a snapshot that extends the last character must still stream its text.
@Test func streamDeltasFollowUnicodeScalarsNotCharacters() {
    // A combining acute accent extends "e" without adding a character.
    let accent = AppleOnDeviceProvider.streamDelta(emitted: "cafe", snapshot: "cafe\u{301}")
    #expect(accent == "\u{301}")
    #expect("cafe" + (accent ?? "") == "cafe\u{301}")
    // A zero-width joiner and a second emoji extend one emoji cluster.
    let family = AppleOnDeviceProvider.streamDelta(emitted: "hi \u{1F469}", snapshot: "hi \u{1F469}\u{200D}\u{1F467}")
    #expect(family == "\u{200D}\u{1F467}")
    // Plain growth, no growth, and a revision that does not extend what was sent.
    #expect(AppleOnDeviceProvider.streamDelta(emitted: "Hel", snapshot: "Hello") == "lo")
    #expect(AppleOnDeviceProvider.streamDelta(emitted: "Hello", snapshot: "Hello") == nil)
    #expect(AppleOnDeviceProvider.streamDelta(emitted: "Hello", snapshot: "Help me") == nil)
}
