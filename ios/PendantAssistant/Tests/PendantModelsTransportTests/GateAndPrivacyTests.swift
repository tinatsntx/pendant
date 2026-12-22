import Foundation
import Testing
@testable import PendantModels
@testable import PendantModelsTransport

/// Every refusal here must happen before anything reaches the stub.
@Suite struct OutboundGateTransportTests {
    private func refused(_ request: ModelRequest, policies: [Feature: FeaturePolicy] = [.ask: FeaturePolicy(allowCloud: true)],
                         marks: any PrivacyMarks = FixedPrivacyMarks(privateIDs: []), spec: ((String) throws -> ProviderSpec)? = nil,
                         saveKeyFor keyOrigin: String? = nil, budget: Double? = 10) async throws -> (Error?, Rig) {
        let host = uniqueHost()
        let rig = Rig(host: host, replies: [.sse(try fixture("anthropic-text.sse"))], policies: policies, marks: marks, budget: budget)
        let savedFor = try #require(KeyOrigin(keyOrigin.map { $0.replacingOccurrences(of: "{host}", with: host) } ?? "https://\(host)"))
        try rig.credentials.save(try #require(APIKey(syntheticKey)), provider: "anthropic", origin: savedFor,
                                 accessibility: .whenUnlockedThisDeviceOnly)
        let providerSpec = try spec?(host) ?? anthropicSpec(host: host)
        let (_, error) = await drain(rig.provider(providerSpec).send(request))
        return (error, rig)
    }

    @Test func aPrivateRecordingNeverLeaves() async throws {
        let (error, rig) = try await refused(askRequest(sources: .recordings(["rec-1", "rec-2"])),
                                             marks: FixedPrivacyMarks(privateIDs: ["rec-2"]))
        #expect(error as? ModelError == .blocked(.privateMaterial))
        #expect(rig.server.requests.isEmpty)
        #expect(await rig.ledger.openReservationCount == 0)
        #expect(await rig.activity.entries().last?.outcome == .blocked(.privateMaterial))
    }

    @Test func cloudAllowedRecordingsGo() async throws {
        let (error, rig) = try await refused(askRequest(sources: .recordings(["rec-1"])), marks: FixedPrivacyMarks(privateIDs: ["rec-9"]))
        #expect(error == nil)
        #expect(rig.server.requests.count == 1)
    }

    @Test(arguments: [OutboundRefusal.privateMaterial, .insecureScheme])
    func macGateRefusalTakesPrecedenceOverAnOversizedGuard(expected: OutboundRefusal) async throws {
        let host = expected == .insecureScheme ? "[fd7a:115c:a1e0::9]" : uniqueHost("local")
        let rig = Rig(host: host, replies: [], marks: FixedPrivacyMarks(privateIDs: ["private-synthetic"]))
        let user = #"{"schema":1,"providers":[{"id":"mac","baseURL":"http://\#(host):11434/v1"}]}"#
        let catalog = try ModelCatalog.resolveShippedDefaults(user: Data(user.utf8), discovered: [
            "mac": [ModelEntry(id: "chat-model")]
        ])
        let spec = try #require(catalog.provider("mac"))
        let sources: TextSources = expected == .privateMaterial ? .recordings(["private-synthetic"]) : .ownerTextOnly
        var request = askRequest(model: "chat-model", sources: sources)
        request.system = String(repeating: markerSystem, count: 100)

        let (_, error) = await drain(rig.provider(spec).send(request))

        #expect(error as? ModelError == .blocked(expected))
        #expect(rig.server.requests.isEmpty)
        #expect(await rig.ledger.openReservationCount == 0)
        #expect(await rig.activity.entries().last?.outcome == .blocked(expected))
    }

    @Test func unknownOrEmptySourcesCountAsPrivate() async throws {
        for sources in [TextSources.unknown, .recordings([])] {
            let (error, rig) = try await refused(askRequest(sources: sources))
            #expect(error as? ModelError == .blocked(.privateMaterial))
            #expect(rig.server.requests.isEmpty)
        }
    }

    @Test func untilPhase2bEveryRecordingIsTreatedAsPrivate() async throws {
        let (error, rig) = try await refused(askRequest(sources: .recordings(["rec-1"])), marks: EveryRecordingPrivate())
        #expect(error as? ModelError == .blocked(.privateMaterial))
        #expect(rig.server.requests.isEmpty)
    }

    @Test func backgroundCloudNeedsItsSwitch() async throws {
        let (error, rig) = try await refused(askRequest(background: true))
        #expect(error as? ModelError == .blocked(.backgroundNotAllowed))
        #expect(rig.server.requests.isEmpty)
        let (allowed, allowedRig) = try await refused(askRequest(background: true),
                                                      policies: [.ask: FeaturePolicy(allowCloud: true, allowOffDeviceInBackground: true)])
        #expect(allowed == nil)
        #expect(allowedRig.server.requests.count == 1)
    }

    @Test func aFeatureWithoutItsCloudSwitchStaysOnTheIPhone() async throws {
        let (error, rig) = try await refused(askRequest(), policies: [.ask: FeaturePolicy(allowHomeNetwork: true)])
        #expect(error as? ModelError == .blocked(.featureNotAllowed))
        #expect(rig.server.requests.isEmpty)
        let (other, otherRig) = try await refused(ModelRequest(model: "claude-sonnet-5-5", messages: [.user(markerPrompt)], maxOutputTokens: 10,
                                                               feature: .suggestions, sources: .ownerTextOnly))
        #expect(other as? ModelError == .blocked(.featureNotAllowed))
        #expect(otherRig.server.requests.isEmpty)
    }

    @Test func plainHTTPToACloudHostIsRefused() async throws {
        let (error, rig) = try await refused(askRequest(model: "chat-model"), spec: { host in
            try openAISpec(baseURL: "http://\(host)/v1")
        })
        #expect(error as? ModelError == .blocked(.insecureScheme))
        #expect(rig.server.requests.isEmpty)
    }

    @Test func aKeySavedForAnotherHostIsNeverSent() async throws {
        let (error, rig) = try await refused(askRequest(), saveKeyFor: "https://api.anthropic.com")
        #expect(error as? ModelError == .blocked(.keyNotForHost))
        #expect(rig.server.requests.isEmpty)
    }

    @Test func anUnpricedModelIsRefused() async throws {
        let (error, rig) = try await refused(askRequest(), spec: { host in try anthropicSpec(host: host, price: #""streaming": true"#) })
        #expect(error as? ModelError == .blocked(.priceUnknown))
        #expect(rig.server.requests.isEmpty)
    }

    @Test func aRequestOverBudgetIsRefused() async throws {
        let (error, rig) = try await refused(askRequest(maxOutput: 8000), budget: 0.01)
        #expect(error as? ModelError == .overBudget)
        #expect(rig.server.requests.isEmpty)
        #expect(await rig.activity.entries().last?.outcome == .overBudget)
    }

    @Test func theGateChecksTheEndpoint() async throws {
        let spec = try anthropicSpec(host: "api.example.invalid")
        let gate = OutboundGate(policies: { [.ask: FeaturePolicy(allowCloud: true)] }, marks: FixedPrivacyMarks(privateIDs: []))
        let purpose = OutboundGate.Purpose.feature(.ask, background: false, sources: .ownerTextOnly)
        #expect(await gate.check(provider: spec, url: URL(string: "https://api.example.invalid/v1/messages")!, purpose: purpose) == nil)
        for other in ["https://other.example.invalid/v1/messages", "http://api.example.invalid/v1/messages",
                      "https://api.example.invalid:8443/v1/messages", "https://user@api.example.invalid/v1/messages"] {
            #expect(await gate.check(provider: spec, url: URL(string: other)!, purpose: purpose) == .hostNotInConfig, "\(other)")
        }
    }
}

/// §4.5: no transcript text, prompt, answer or key reaches a log, the activity log or the ledger.
@Suite(.serialized) struct NoTextInLogsTests {
    @Test func logsHoldNoText() async throws {
        let lines = Recorder<String>()
        AILog.setTestSink { lines.append($0) }
        defer { AILog.setTestSink(nil) }

        let host = uniqueHost()
        let rig = Rig(host: host, replies: [
            .sse(try fixture("anthropic-text.sse")),
            .json(400, #"{"type":"error","error":{"type":"invalid_request_error","message":"echo: \#(markerPrompt)"}}"#),
            .sse(try fixture("anthropic-error.sse")),
        ])
        try rig.credentials.save(try #require(APIKey(syntheticKey)), provider: "anthropic", origin: try origin(host), accessibility: .whenUnlockedThisDeviceOnly)
        let provider = rig.provider(try anthropicSpec(host: host))
        _ = await drain(provider.send(askRequest()))
        _ = await drain(provider.send(askRequest()))
        _ = await drain(provider.send(askRequest()))
        _ = await drain(provider.send(askRequest(sources: .unknown)))

        let activity = try #require(try rig.storage.load(ActivityLog.fileName))
        let ledger = try #require(try rig.storage.load(UsageLedger.fileName))
        let everything = [String(decoding: activity, as: UTF8.self), String(decoding: ledger, as: UTF8.self)] + lines.values
        #expect(!lines.values.isEmpty)
        #expect(await rig.activity.entries().count == 4)
        for secret in [markerPrompt, "SYNTHETIC-PROMPT", markerSystem, "SYNTHETIC-SYSTEM", syntheticKey, "purple", "kite", "Partial synthetic", "echo"] {
            for text in everything {
                #expect(!text.contains(secret), "\(secret) appeared in a log")
            }
        }
        // The key's description never shows the key.
        let key = try #require(APIKey(syntheticKey))
        #expect(!"\(key)".contains("synthetic"))
        #expect(!String(reflecting: key).contains("synthetic"))
    }
}
