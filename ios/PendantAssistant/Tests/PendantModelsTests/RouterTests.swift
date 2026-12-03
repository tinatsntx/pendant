import Foundation
import Testing
@testable import PendantModels
import PendantModelsTesting

private let openEverything = RoutingState(
    policies: [.ask: FeaturePolicy(allowHomeNetwork: true, allowCloud: true), .suggestions: FeaturePolicy(allowCloud: true)],
    savedCredentials: ["cloud"])

@Test func everyFeatureStartsOnDevice() async throws {
    let decision = await router(try catalog()).decide(RoutingContext(feature: .ask))
    #expect(decision.selected?.ref == ref("apple/system"))
    #expect(decision.skipped == [.init(ref: ref("cloud/big"), reason: .notConfigured),
                                 .init(ref: ref("mac/llama"), reason: .localityNotAllowed(.homeNetwork))])
}

@Test func theFirstUsableModelWins() async throws {
    let decision = await router(try catalog(), state: openEverything).decide(RoutingContext(feature: .ask))
    #expect(decision.candidates.map(\.ref) == [ref("cloud/big"), ref("mac/llama"), ref("apple/system")])
    #expect(decision.selected?.locality == .cloud)
}

@Test func cloudNeedsItsOwnSwitchAndAKey() async throws {
    var state = openEverything
    state.policies[.ask]?.allowCloud = false
    var decision = await router(try catalog(), state: state).decide(RoutingContext(feature: .ask))
    #expect(decision.selected?.ref == ref("mac/llama"))
    #expect(decision.skipped == [.init(ref: ref("cloud/big"), reason: .localityNotAllowed(.cloud))])

    state = openEverything
    state.savedCredentials = []
    decision = await router(try catalog(), state: state).decide(RoutingContext(feature: .ask))
    #expect(decision.skipped.first == .init(ref: ref("cloud/big"), reason: .notConfigured))
}

@Test func fallbackNeverMovesAwayFromThePhone() async throws {
    // Suggestions are set to on device. Even with cloud allowed and Apple unavailable, nothing else is tried.
    let user = #"{ "schema": 1, "routes": { "suggestions": ["apple/system", "mac/llama", "cloud/big"] } }"#
    let decision = await router(try catalog(user: user), state: openEverything,
                                unavailable: ["apple": "Apple Intelligence is off"]).decide(RoutingContext(feature: .suggestions))
    #expect(decision.candidates.isEmpty)
    #expect(decision.skipped == [.init(ref: ref("apple/system"), reason: .unreachable("Apple Intelligence is off")),
                                 .init(ref: ref("mac/llama"), reason: .awayFromPhone),
                                 .init(ref: ref("cloud/big"), reason: .awayFromPhone)])

    // A Mac-first route can fall back to the phone but never up to the cloud.
    let macFirst = #"{ "schema": 1, "routes": { "ask": ["mac/llama", "cloud/big", "apple/system"] } }"#
    let ask = await router(try catalog(user: macFirst), state: openEverything).decide(RoutingContext(feature: .ask))
    #expect(ask.candidates.map(\.ref) == [ref("mac/llama"), ref("apple/system")])
    #expect(ask.skipped == [.init(ref: ref("cloud/big"), reason: .awayFromPhone)])
}

@Test func privateMaterialStaysOnThePhone() async throws {
    let decision = await router(try catalog(), state: openEverything)
        .decide(RoutingContext(feature: .ask, includesPrivateMaterial: true))
    #expect(decision.candidates.map(\.ref) == [ref("apple/system")])
    #expect(decision.skipped.map(\.reason) == [.privateMaterial, .privateMaterial])
}

@Test func backgroundWorkStaysOnThePhoneUnlessSwitchedOn() async throws {
    let background = RoutingContext(feature: .ask, background: true)
    var decision = await router(try catalog(), state: openEverything).decide(background)
    #expect(decision.selected?.ref == ref("apple/system"))
    #expect(decision.skipped.map(\.reason) == [.backgroundNotAllowed, .backgroundNotAllowed])

    var state = openEverything
    state.policies[.ask]?.allowOffDeviceInBackground = true
    decision = await router(try catalog(), state: state).decide(background)
    #expect(decision.selected?.ref == ref("cloud/big"))
}

@Test func capabilityAndBudgetChecks() async throws {
    let user = #"{ "schema": 1, "routes": { "ask": ["cloud/plain", "cloud/big", "apple/system"] } }"#
    let needsJSON = RoutingContext(feature: .ask, requirements: ModelRequirements(json: .schema))
    var decision = await router(try catalog(user: user), state: openEverything).decide(needsJSON)
    #expect(decision.selected?.ref == ref("cloud/big"))
    #expect(decision.skipped == [.init(ref: ref("cloud/plain"), reason: .notCapable("No structured output")),
                                 .init(ref: ref("apple/system"), reason: .notCapable("No structured output"))])

    let bigContext = RoutingContext(feature: .ask, requirements: ModelRequirements(minContextTokens: 100_000))
    decision = await router(try catalog(), state: openEverything).decide(bigContext)
    #expect(decision.candidates.map(\.ref) == [ref("cloud/big")])

    var state = openEverything
    state.monthlySpendUSD = ["cloud": 10]
    decision = await router(try catalog(), state: state).decide(RoutingContext(feature: .ask))
    #expect(decision.selected?.ref == ref("mac/llama"))
    #expect(decision.skipped == [.init(ref: ref("cloud/big"), reason: .overBudget)])
    state.budgetOverrides = ["cloud"]
    decision = await router(try catalog(), state: state).decide(RoutingContext(feature: .ask))
    #expect(decision.selected?.ref == ref("cloud/big"))
    // A model known to be free (on device, or priced at zero) is never stopped by a budget.
    state = openEverything
    state.monthlySpendUSD = ["mac": 1_000, "apple": 1_000]
    decision = await router(try catalog(), state: state).decide(RoutingContext(feature: .ask))
    #expect(decision.candidates.count == 3)
}

@Test func aModelWithoutAnAdapterIsSkipped() async throws {
    // The shipped 1a registry has only the Apple adapter.
    let registry = ModelRegistry(catalog: try catalog())
    #expect(registry.entries.map(\.hasAdapter) == [true, false, false])
    let decision = await ModelRouter(registry: registry, state: openEverything).decide(RoutingContext(feature: .ask))
    #expect(decision.skipped.prefix(2) == [.init(ref: ref("cloud/big"), reason: .noAdapter),
                                           .init(ref: ref("mac/llama"), reason: .noAdapter)])
}

@Test func aOneChatOverrideGoesFirstAndKeepsTheRouteAsFallback() async throws {
    let context = RoutingContext(feature: .ask, override: ref("mac/llama"))
    let decision = await router(try catalog(), state: openEverything).decide(context)
    #expect(decision.route == [ref("mac/llama"), ref("cloud/big"), ref("apple/system")])
    #expect(decision.candidates.map(\.ref) == [ref("mac/llama"), ref("apple/system")])
    #expect(decision.skipped == [.init(ref: ref("cloud/big"), reason: .awayFromPhone)])
}

@Test func streamingFallsBackBeforeTheFirstTokenOnly() async throws {
    let probe = ScriptProbe()
    let scripts: [String: [ScriptStep]] = [
        "cloud": [.event(.usage(TokenUsage(inputTokens: 1, outputTokens: 0))), .fail(.offline)],
        "mac": [.fail(.server(status: 503))],
        "apple": [.text("A synthetic "), .text("answer."), .finish],
    ]
    let routed = router(try catalog(), state: openEverything, scripts: scripts, probe: probe)
    let (events, error) = await collect(routed.stream(syntheticRequest, context: RoutingContext(feature: .ask)))
    #expect(error == nil)
    #expect(events == [.fellBack(from: ref("cloud/big"), error: .offline),
                       .fellBack(from: ref("mac/llama"), error: .server(status: 503)),
                       .answeredBy(ref("apple/system"), .onDevice),
                       .event(.text("A synthetic ")), .event(.text("answer.")), .event(.finished(.complete))])
    // Each request names its own model, caps output to that model and carries config parameters.
    #expect(probe.requests.map(\.model) == ["big", "llama", "system"])
    #expect(probe.requests.map(\.maxOutputTokens) == [8_192, 4_096, 512])
    #expect(probe.requests.first?.parameters == ["top_k": .number(5)])
    #expect(probe.requests.allSatisfy { $0.feature == .ask && $0.messages == syntheticRequest.messages })
}

@Test func anErrorAfterTheFirstTokenIsNotRetriedElsewhere() async throws {
    let probe = ScriptProbe()
    let scripts: [String: [ScriptStep]] = ["cloud": [.text("Partial"), .fail(.server(status: 500))]]
    let routed = router(try catalog(), state: openEverything, scripts: scripts, probe: probe)
    let (events, error) = await collect(routed.stream(syntheticRequest, context: RoutingContext(feature: .ask)))
    #expect(events == [.answeredBy(ref("cloud/big"), .cloud), .event(.text("Partial"))])
    #expect(error as? ModelError == .server(status: 500))
    #expect(probe.requests.count == 1)
}

@Test func noUsableModelIsReportedWithReasons() async throws {
    let routed = router(try catalog(), unavailable: ["apple": "Apple Intelligence is off"])
    let (events, error) = await collect(routed.stream(syntheticRequest, context: RoutingContext(feature: .ask)))
    #expect(events.isEmpty)
    guard case .noModel(let skipped) = error as? RoutingError else {
        Issue.record("Expected noModel, got \(String(describing: error))")
        return
    }
    #expect(skipped.map(\.reason) == [.notConfigured, .localityNotAllowed(.homeNetwork), .unreachable("Apple Intelligence is off")])
}

@Test func whenEveryModelFailsTheLastErrorIsThrown() async throws {
    let scripts: [String: [ScriptStep]] = ["apple": [.fail(.contextTooLong)]]
    let (events, error) = await collect(router(try catalog(), scripts: scripts)
        .stream(syntheticRequest, context: RoutingContext(feature: .suggestions)))
    #expect(events == [.fellBack(from: ref("apple/system"), error: .contextTooLong)])
    #expect(error as? ModelError == .contextTooLong)
}
