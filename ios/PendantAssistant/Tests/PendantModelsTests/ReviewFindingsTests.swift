import Foundation
import Testing
@testable import PendantModels
import PendantModelsTesting

// Repros for the PR #14 review of c541cf6. Synthetic data only.

private func temporarySupport() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: "assistant-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private let shippedOpen = RoutingState(policies: [.ask: FeaturePolicy(allowHomeNetwork: true, allowCloud: true)],
                                       savedCredentials: ["anthropic", "openai"])

// MARK: Finding 1: an unresolved model still lowers the locality ceiling

@Test func anUnresolvedModelStillLowersTheLocalityCeiling() async throws {
    // Discovery for the Mac is pending, so mac/pending is not listed yet. Its provider and locality are known.
    let user = #"{ "schema": 1, "routes": { "ask": ["mac/pending", "anthropic/claude-sonnet-5-5", "apple/system"] } }"#
    let catalog = try ModelCatalog.resolveShippedDefaults(user: Data(user.utf8))
    #expect(catalog.userLayer == .applied)
    let decision = await router(catalog, state: shippedOpen).decide(RoutingContext(feature: .ask))
    #expect(decision.candidates.map(\.ref) == [ref("apple/system")])
    #expect(decision.skipped.map(\.ref) == [ref("mac/pending"), ref("anthropic/claude-sonnet-5-5")])
    #expect(decision.skipped.last?.reason == .awayFromPhone)
}

@Test func anUnknownProviderIsTreatedAsTheNearestDestination() async throws {
    // A stale one-chat choice names a provider that no longer exists. Where it would have sent text is
    // unknown, so nothing after it may be farther than the phone.
    // The shipped Ask route is on device only (owner decision 2026-12-04), so the owner's layer puts a
    // cloud model first to show it is skipped after the unknown one.
    let user = Data(#"{ "schema": 1, "routes": { "ask": ["anthropic/claude-sonnet-5-5", "apple/system"] } }"#.utf8)
    let context = RoutingContext(feature: .ask, override: ref("gone/model"))
    let decision = await router(try ModelCatalog.resolveShippedDefaults(user: user), state: shippedOpen).decide(context)
    #expect(decision.candidates.map(\.ref) == [ref("apple/system")])
    #expect(decision.skipped.map(\.ref) == [ref("gone/model"), ref("anthropic/claude-sonnet-5-5")])
}

// MARK: Finding 2: settings never overwrite a file the catalog rejected

@Test func aRejectedUserFileIsKeptByteForByte() throws {
    let support = try temporarySupport()
    defer { try? FileManager.default.removeItem(at: support) }
    let library = AssistantLibrary(support: support)
    try FileManager.default.createDirectory(at: library.directory, withIntermediateDirectories: true)

    // Valid JSON, but `routes` is an array, so the catalog rejects it.
    let arrayRoutes = Data(#"{"schema":1,"routes":["retained-owner-route"]}"#.utf8)
    try arrayRoutes.write(to: library.userConfigURL)
    guard case .rejected = try library.loadCatalog().userLayer else {
        Issue.record("The array-valued routes file was accepted")
        return
    }
    #expect(throws: (any Error).self) { try library.saveRoute([ref("apple/system")], for: .ask) }
    #expect(throws: (any Error).self) { try library.resetRoute(for: .ask) }
    #expect(try Data(contentsOf: library.userConfigURL) == arrayRoutes)

    // A newer schema is refused, never downgraded.
    let future = Data(#"{"schema":2,"routes":{"ask":["apple/system"]},"future":{"kept":true}}"#.utf8)
    try future.write(to: library.userConfigURL)
    #expect(throws: (any Error).self) { try library.saveRoute([ref("apple/system")], for: .suggestions) }
    #expect(throws: (any Error).self) { try library.resetRoute(for: .ask) }
    #expect(try Data(contentsOf: library.userConfigURL) == future)
}

@Test func aRouteThatWouldBeRejectedIsNotSaved() throws {
    let support = try temporarySupport()
    defer { try? FileManager.default.removeItem(at: support) }
    let library = AssistantLibrary(support: support)
    let accepted = #"{ "schema": 1, "note": "synthetic", "routes": { "suggestions": ["apple/system"] } }"#
    try FileManager.default.createDirectory(at: library.directory, withIntermediateDirectories: true)
    try Data(accepted.utf8).write(to: library.userConfigURL)
    // Claude does not list its models live, so an unknown Claude model would make the whole file rejected.
    #expect(throws: (any Error).self) { try library.saveRoute([ref("anthropic/claude-unlisted")], for: .ask) }
    #expect(try Data(contentsOf: library.userConfigURL) == Data(accepted.utf8))
    #expect(try library.loadCatalog().userLayer == .applied)
}

@Test func featureSettingsFromANewerSchemaAreNeverDowngraded() throws {
    let support = try temporarySupport()
    defer { try? FileManager.default.removeItem(at: support) }
    let library = AssistantLibrary(support: support)
    try FileManager.default.createDirectory(at: library.directory, withIntermediateDirectories: true)

    let future = Data(#"{"schema":2,"features":{"future":{"important":true}}}"#.utf8)
    try future.write(to: library.featureSettingsURL)
    #expect(library.loadPolicies().isEmpty)
    #expect(throws: (any Error).self) { try library.savePolicies([.ask: FeaturePolicy(allowHomeNetwork: true)]) }
    #expect(try Data(contentsOf: library.featureSettingsURL) == future)

    let garbage = Data("not json".utf8)
    try garbage.write(to: library.featureSettingsURL)
    #expect(throws: (any Error).self) { try library.savePolicies([.ask: FeaturePolicy(allowHomeNetwork: true)]) }
    #expect(try Data(contentsOf: library.featureSettingsURL) == garbage)
}

@Test func changingOneSwitchKeepsEveryOtherSetting() throws {
    let support = try temporarySupport()
    defer { try? FileManager.default.removeItem(at: support) }
    let library = AssistantLibrary(support: support)
    try FileManager.default.createDirectory(at: library.directory, withIntermediateDirectories: true)
    let written = """
        { "schema": 1, "note": "synthetic",
          "features": {
            "ask": { "allowHomeNetwork": false, "allowCloud": true, "allowOffDeviceInBackground": false, "futureKey": 3 },
            "translate": { "allowHomeNetwork": true, "allowCloud": false, "allowOffDeviceInBackground": false } } }
        """
    try Data(written.utf8).write(to: library.featureSettingsURL)
    try library.savePolicies([.suggestions: FeaturePolicy(allowHomeNetwork: true)])

    let object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: library.featureSettingsURL)) as? [String: Any])
    #expect(object["note"] as? String == "synthetic")
    let features = try #require(object["features"] as? [String: Any])
    #expect((features["ask"] as? [String: Any])?["futureKey"] as? Int == 3)
    #expect(features["translate"] != nil)
    #expect(library.loadPolicies() == [.ask: FeaturePolicy(allowCloud: true), .translate: FeaturePolicy(allowHomeNetwork: true),
                                       .suggestions: FeaturePolicy(allowHomeNetwork: true)])
}

// MARK: Finding 3: reads and writes stay inside the container

@Test func aSymlinkedLibraryFolderIsNeitherReadNorWritten() throws {
    let support = try temporarySupport()
    let outside = try temporarySupport()
    defer {
        try? FileManager.default.removeItem(at: support)
        try? FileManager.default.removeItem(at: outside)
    }
    let planted = Data(#"{ "schema": 1, "routes": { "ask": ["mac/llama", "apple/system"] } }"#.utf8)
    try planted.write(to: outside.appending(path: "providers.user.json"))
    let cloudOn = Data(#"{"schema":1,"features":{"ask":{"allowHomeNetwork":true,"allowCloud":true,"allowOffDeviceInBackground":true}}}"#.utf8)
    try cloudOn.write(to: outside.appending(path: "feature-settings.json"))
    let library = AssistantLibrary(support: support)
    try FileManager.default.createSymbolicLink(at: library.directory, withDestinationURL: outside)

    guard case .rejected = try library.loadCatalog(defaults: Data(tieredConfig.utf8)).userLayer else {
        Issue.record("A file behind a symlinked folder was read")
        return
    }
    #expect(library.loadPolicies().isEmpty)
    #expect(throws: (any Error).self) { try library.saveRoute([ref("apple/system")], for: .suggestions) }
    #expect(throws: (any Error).self) { try library.savePolicies([.ask: .onDeviceOnly]) }
    #expect(try Data(contentsOf: outside.appending(path: "providers.user.json")) == planted)
    #expect(try Data(contentsOf: outside.appending(path: "feature-settings.json")) == cloudOn)
}

@Test func symlinkedOrLinkedFilesAreNotFollowed() throws {
    let support = try temporarySupport()
    let outside = try temporarySupport()
    defer {
        try? FileManager.default.removeItem(at: support)
        try? FileManager.default.removeItem(at: outside)
    }
    let library = AssistantLibrary(support: support)
    try FileManager.default.createDirectory(at: library.directory, withIntermediateDirectories: true)
    let target = outside.appending(path: "elsewhere.json")
    let cloudOn = Data(#"{"schema":1,"features":{"ask":{"allowHomeNetwork":true,"allowCloud":true,"allowOffDeviceInBackground":true}}}"#.utf8)
    try cloudOn.write(to: target)

    try FileManager.default.createSymbolicLink(at: library.featureSettingsURL, withDestinationURL: target)
    #expect(library.loadPolicies().isEmpty)
    #expect(throws: (any Error).self) { try library.savePolicies([.ask: .onDeviceOnly]) }
    try FileManager.default.removeItem(at: library.featureSettingsURL)

    // A hard link to a file outside the folder is refused too.
    try FileManager.default.linkItem(at: target, to: library.featureSettingsURL)
    #expect(library.loadPolicies().isEmpty)
    #expect(try Data(contentsOf: target) == cloudOn)

    let planted = Data(#"{ "schema": 1, "routes": { "ask": ["apple/system"] } }"#.utf8)
    try planted.write(to: outside.appending(path: "user.json"))
    try FileManager.default.createSymbolicLink(at: library.userConfigURL, withDestinationURL: outside.appending(path: "user.json"))
    guard case .rejected = try library.loadCatalog(defaults: Data(tieredConfig.utf8)).userLayer else {
        Issue.record("A symlinked providers.user.json was read")
        return
    }
    #expect(throws: (any Error).self) { try library.saveRoute([ref("apple/system")], for: .suggestions) }
    #expect(try Data(contentsOf: outside.appending(path: "user.json")) == planted)
}

// MARK: Finding 4: discovery follows the merged provider settings

@Test func discoveryFollowsTheOwnersProviderSettings() throws {
    // An endpoint the owner added, with discovery on, gets its live list.
    let added = """
        { "schema": 1, "providers": [{ "id": "desk", "kind": "openai-chat-completions", "name": "Desk",
          "baseURL": "http://desk.local:8080/v1", "auth": "none", "discoverModels": true }] }
        """
    var merged = try catalog(user: added, discovered: ["desk": [ModelEntry(id: "synthetic", context: 512)]])
    #expect(merged.userLayer == .applied)
    #expect(merged.provider("desk")?.models.map(\.id) == ["synthetic"])

    // The owner turns discovery on for a shipped provider, and their own model entry still wins.
    let turnedOn = """
        { "schema": 1, "providers": [{ "id": "mac", "discoverModels": true,
          "models": [{ "id": "mistral", "context": 12000 }] }] }
        """
    let live: DiscoveredModels = ["mac": [ModelEntry(id: "mistral", context: 64000), ModelEntry(id: "qwen", context: 32000)]]
    merged = try catalog(user: turnedOn, discovered: live)
    let mac = try #require(merged.provider("mac"))
    #expect(Set(mac.models.map(\.id)) == ["llama", "mistral", "qwen"])
    #expect(mac.model("mistral")?.capabilities.contextTokens == 12_000)

    // The owner turns discovery off for a provider that ships with it on.
    let defaults = discoveringConfig
    #expect(try catalog(defaults, discovered: live).provider("mac")?.models.map(\.id) == ["llama", "mistral", "qwen"])
    let turnedOff = #"{ "schema": 1, "providers": [{ "id": "mac", "discoverModels": false }] }"#
    merged = try catalog(defaults, user: turnedOff, discovered: live)
    #expect(merged.provider("mac")?.models.map(\.id) == ["llama"])
}

// MARK: Finding 5: Apple advertises only what it enforces

@Test func appleAdvertisesOnlyTheJSONItChecks() throws {
    let shipped = try ModelCatalog.resolveShippedDefaults(user: nil)
    #expect(shipped.model(ref("apple/system"))?.1.capabilities.json == .object)
    for notAnObject in ["42", "\"text\"", "[1, 2]", "null", "true"] {
        #expect(throws: ModelError.invalidResponse) { try AppleOnDeviceProvider.validatedJSON(notAnObject) }
    }
    #expect(try AppleOnDeviceProvider.validatedJSON(#"{"a": 1}"#) == #"{"a": 1}"#)

    // A config cannot claim schema output for a provider kind that does not enforce it.
    let claim = #"{ "schema": 1, "providers": [{ "id": "apple", "models": [{ "id": "system", "json": "schema" }] }] }"#
    let merged = try ModelCatalog.resolveShippedDefaults(user: Data(claim.utf8))
    #expect(merged.userLayer == .applied)
    #expect(merged.model(ref("apple/system"))?.1.capabilities.json == .object)
}

// MARK: Finding 6: tiered prices are estimated at the right tier

@Test func haikuAbove100kInputTokensUsesTheHigherTier() throws {
    let shipped = try ModelCatalog.resolveShippedDefaults(user: nil)
    let price = try #require(shipped.model(ref("anthropic/claude-haiku-5-5"))?.1.price)
    let small = price.estimatedCost(TokenUsage(inputTokens: 50_000, outputTokens: 1_000))
    #expect(abs(small - (50_000 * 0.10 + 1_000 * 0.50) / 1_000_000) < 1e-12)
    let large = price.estimatedCost(TokenUsage(inputTokens: 150_000, outputTokens: 1_000))
    #expect(abs(large - (150_000 * 0.50 + 1_000 * 2.50) / 1_000_000) < 1e-12)
}

// MARK: Design-doc budget rule: an unpriced paid model cannot bypass the cap

@Test func anUnpricedOffPhoneModelIsBlockedUntilPriced() async throws {
    let user = """
        { "schema": 1, "providers": [{ "id": "cloud", "models": [{ "id": "unpriced", "context": 100000 },
                                                                { "id": "gratis", "context": 100000, "price": { "in": 0, "out": 0 } }] }],
          "routes": { "ask": ["cloud/unpriced", "cloud/gratis", "apple/system"] } }
        """
    let state = RoutingState(policies: [.ask: FeaturePolicy(allowHomeNetwork: true, allowCloud: true)],
                             savedCredentials: ["cloud"], monthlySpendUSD: ["cloud": 10])
    let decision = await router(try catalog(user: user), state: state).decide(RoutingContext(feature: .ask))
    // The unpriced model is refused. A model priced at zero costs nothing, so the cap does not stop it.
    #expect(decision.candidates.map(\.ref) == [ref("cloud/gratis"), ref("apple/system")])
    #expect(decision.skipped.map(\.ref) == [ref("cloud/unpriced")])

    // Under the cap the unpriced model is still refused: its spending could never be counted.
    var under = state
    under.monthlySpendUSD = [:]
    let fresh = await router(try catalog(user: user), state: under).decide(RoutingContext(feature: .ask))
    #expect(fresh.skipped.map(\.ref) == [ref("cloud/unpriced")])
}

// MARK: Behaviour added by the fixes

@Test func skipReasonsNameTheNewRules() async throws {
    let user = #"{ "schema": 1, "routes": { "ask": ["mac/pending", "anthropic/claude-sonnet-5-5", "apple/system"] } }"#
    let decision = await router(try ModelCatalog.resolveShippedDefaults(user: Data(user.utf8)), state: shippedOpen)
        .decide(RoutingContext(feature: .ask))
    #expect(decision.skipped.map(\.reason) == [.unknownModel, .awayFromPhone])

    // Shipped config: the Mac is priced at zero, so its live models need no price. OpenAI's do.
    let live: DiscoveredModels = ["mac": [ModelEntry(id: "llama", context: 32000)], "openai": [ModelEntry(id: "gpt-synthetic")]]
    let catalog = try ModelCatalog.resolveShippedDefaults(
        user: Data(#"{ "schema": 1, "routes": { "ask": ["openai/gpt-synthetic", "mac/llama", "apple/system"] } }"#.utf8),
        discovered: live)
    #expect(catalog.model(ref("mac/llama"))?.1.price?.isFree == true)
    #expect(catalog.model(ref("openai/gpt-synthetic"))?.1.price == nil)
    let priced = await router(catalog, state: shippedOpen).decide(RoutingContext(feature: .ask))
    #expect(priced.skipped == [.init(ref: ref("openai/gpt-synthetic"), reason: .priceUnknown)])
    #expect(priced.selected?.ref == ref("mac/llama"))
    #expect(SkipReason.priceUnknown.explanation.contains("No price"))
}

@Test func rejectedSettingsAreReportedForTheSettingsScreen() throws {
    let support = try temporarySupport()
    defer { try? FileManager.default.removeItem(at: support) }
    let library = AssistantLibrary(support: support)
    #expect(library.loadFeatureSettings().state == .absent)
    try library.savePolicies([.ask: FeaturePolicy(allowCloud: true)])
    #expect(library.loadFeatureSettings() == .init(policies: [.ask: FeaturePolicy(allowCloud: true)], state: .applied))

    try Data(#"{"schema":2,"features":{}}"#.utf8).write(to: library.featureSettingsURL)
    guard case .rejected(let issues) = library.loadFeatureSettings().state else {
        Issue.record("A schema-2 settings file was used")
        return
    }
    #expect(issues.first?.message == "Schema 2 is not supported. This build reads schema 1.")
    do {
        try library.savePolicies([.ask: .onDeviceOnly])
        Issue.record("A schema-2 settings file was rewritten")
    } catch let error as ConfigError {
        #expect(error.issues.last?.message == "Fix or remove the file before changing these switches.")
    }

    // A route saved by the app is readable by hand: slashes are not escaped.
    try library.saveRoute([ref("apple/system")], for: .suggestions)
    #expect(String(decoding: try Data(contentsOf: library.userConfigURL), as: UTF8.self).contains(#""apple/system""#))
}

@Test func aLinkedFolderIsReportedWithItsReason() throws {
    let support = try temporarySupport()
    let outside = try temporarySupport()
    defer {
        try? FileManager.default.removeItem(at: support)
        try? FileManager.default.removeItem(at: outside)
    }
    let library = AssistantLibrary(support: support)
    try FileManager.default.createSymbolicLink(at: library.directory, withDestinationURL: outside)
    #expect(try library.loadCatalog(defaults: Data(tieredConfig.utf8)).userLayer ==
            .rejected([ConfigIssue(severity: .error, layer: "providers.user.json",
                                   message: "Could not be read: Assistant Library is not a folder inside Keeper's support folder.")]))
    guard case .rejected = library.loadFeatureSettings().state else {
        Issue.record("A linked folder was used")
        return
    }
    // Nothing was created behind the link.
    #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
}

@Test func priceTiersAreValidatedAndClampsAreNoted() throws {
    let descending = """
        { "schema": 1, "providers": [{ "id": "cloud", "models": [{ "id": "big",
          "price": { "in": 1, "out": 2, "tiers": [{ "aboveInputTokens": 200000, "in": 2, "out": 4 },
                                                  { "aboveInputTokens": 100000, "in": 3, "out": 6 }] } }] }] }
        """
    guard case .rejected(let issues) = try catalog(user: descending).userLayer else {
        Issue.record("Descending tiers were accepted")
        return
    }
    #expect(issues.map(\.message) == [#"Model "cloud/big" has price tiers that are not in ascending order of aboveInputTokens."#])

    let price = ModelPrice(input: 1, output: 2, tiers: [.init(aboveInputTokens: 100, input: 2, output: 4),
                                                        .init(aboveInputTokens: 1000, input: 3, output: 6)])
    #expect(price.rates(inputTokens: 100) == (1, 2))
    #expect(price.rates(inputTokens: 101) == (2, 4))
    #expect(price.rates(inputTokens: 5000) == (3, 6))
    #expect(!price.isFree)
    #expect(ModelPrice(input: 0, output: 0).isFree)

    let claim = #"{ "schema": 1, "providers": [{ "id": "apple", "models": [{ "id": "system", "json": "schema" }] }] }"#
    let merged = try ModelCatalog.resolveShippedDefaults(user: Data(claim.utf8))
    #expect(merged.warnings.map(\.message) == [#"Model "apple/system" lists schema output, but this version checks object output only."#])
    // On-device models cost nothing, whatever a config says.
    let priced = #"{ "schema": 1, "providers": [{ "id": "apple", "models": [{ "id": "system", "price": { "in": 9, "out": 9 } }] }] }"#
    #expect(try ModelCatalog.resolveShippedDefaults(user: Data(priced.utf8)).model(ref("apple/system"))?.1.price == nil)
}

@Test func aRouteSaveKeepsNestedKeysThisBuildDoesNotKnow() throws {
    let support = try temporarySupport()
    defer { try? FileManager.default.removeItem(at: support) }
    let library = AssistantLibrary(support: support)
    try FileManager.default.createDirectory(at: library.directory, withIntermediateDirectories: true)
    let written = """
        { "schema": 1, "monthlyBudgetUSD": 12.5,
          "providers": [{ "id": "lan", "kind": "openai-chat-completions", "name": "Desk", "baseURL": "http://10.0.0.5:8080/v1",
                          "futureField": { "nested": [1, 2.25, "three"] }, "models": [{ "id": "q", "context": 4096, "futureFlag": true }] }],
          "routes": { "suggestions": ["lan/q", "apple/system"] } }
        """
    try Data(written.utf8).write(to: library.userConfigURL)
    try library.saveRoute([ref("lan/q"), ref("apple/system")], for: .ask, defaults: Data(tieredConfig.utf8))
    let after = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: library.userConfigURL))
    var expected = try JSONDecoder().decode(JSONValue.self, from: Data(written.utf8))
    if case .object(var top) = expected, case .object(var routes)? = top["routes"] {
        routes["ask"] = .array([.string("lan/q"), .string("apple/system")])
        top["routes"] = .object(routes)
        expected = .object(top)
    }
    #expect(after == expected)
}
