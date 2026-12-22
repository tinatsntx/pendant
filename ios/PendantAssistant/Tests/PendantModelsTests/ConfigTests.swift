import Foundation
import Testing
@testable import PendantModels

@Test func shippedDefaultsParseWithTheOwnerDecisions() throws {
    let catalog = try ModelCatalog.resolveShippedDefaults(user: nil)
    #expect(catalog.userLayer == .absent)
    #expect(catalog.warnings.isEmpty)
    #expect(catalog.providers.map(\.id) == ["apple", "anthropic", "openai", "mac"])
    #expect(catalog.provider("apple")?.locality == .onDevice)
    #expect(catalog.provider("anthropic")?.locality == .cloud)
    #expect(catalog.provider("openai")?.locality == .cloud)
    #expect(catalog.provider("mac")?.locality == .homeNetwork)
    #expect(catalog.provider("anthropic")?.auth == .xAPIKey)
    #expect(catalog.provider("anthropic")?.headers["anthropic-version"] == "2023-06-01")
    #expect(catalog.provider("openai")?.maxTokensField == "max_completion_tokens")
    // Owner decision 2026-12-04: Ask starts on Apple's on-device model; a cloud model is the owner's
    // choice in AI settings. Suggestions stay on device.
    #expect(catalog.route(for: .ask) == [ref("apple/system")])
    #expect(catalog.route(for: .suggestions) == [ref("apple/system")])
    // Phase 4a-1: to-dos are routed to Apple's on-device model only.
    #expect(catalog.route(for: .reminders) == [ref("apple/system")])
    // $10 a month per provider.
    #expect(catalog.monthlyBudgetUSD == 10)
    #expect(catalog.budget(for: try #require(catalog.provider("anthropic"))) == 10)
    let sonnet = try #require(catalog.model(ref("anthropic/claude-sonnet-5-5"))?.1)
    #expect(sonnet.price == ModelPrice(input: 2, output: 10))
    #expect(sonnet.capabilities.json == .schema)
    // Current Claude models reject sampling parameters, so none are sent.
    #expect(catalog.provider("anthropic")?.models.allSatisfy { $0.parameters.isEmpty } == true)
    #expect(catalog.model(ref("apple/system"))?.1.capabilities.contextTokens == 4096)
}

@Test func aUserFileAddsAModelWithNoCodeChange() throws {
    let user = """
        { "schema": 1,
          "providers": [{ "id": "cloud", "models": [{ "id": "newer", "name": "Newer", "context": 500000, "json": "object",
                                                      "price": { "in": 3, "out": 9 } }] }],
          "routes": { "ask": ["cloud/newer", "apple/system"] } }
        """
    let merged = try catalog(user: user)
    #expect(merged.userLayer == .applied)
    let (provider, model) = try #require(merged.model(ref("cloud/newer")))
    #expect(provider.models.map(\.id) == ["big", "plain", "newer"])
    #expect(model.capabilities == ModelCapabilities(json: .object, contextTokens: 500_000, maxOutputTokens: 4_096))
    #expect(model.parameters == ["top_k": .number(5)])
    #expect(merged.route(for: .ask) == [ref("cloud/newer"), ref("apple/system")])
    #expect(merged.defaultRoutes[.ask] == [ref("cloud/big"), ref("mac/llama"), ref("apple/system")])
    #expect(merged.route(for: .suggestions) == [ref("apple/system")])
    #expect(ModelRegistry(catalog: merged).models.map(\.ref).contains(ref("cloud/newer")))
}

@Test func layersPatchFieldsByIDAndCanRemoveEntries() throws {
    let user = """
        { "schema": 1, "monthlyBudgetUSD": 4,
          "providers": [
            { "id": "cloud", "headers": { "x-extra": "1" }, "monthlyBudgetUSD": 2,
              "models": [{ "id": "big", "price": { "in": 1.5, "out": 7 } }, { "id": "plain", "enabled": false }] },
            { "id": "mac", "enabled": false },
            { "id": "lan", "kind": "openai-chat-completions", "name": "Desk PC", "baseURL": "http://192.168.1.20:1234/v1",
              "models": [{ "id": "qwen", "context": 16000 }] } ],
          "routes": { "suggestions": ["lan/qwen", "apple/system"] } }
        """
    let merged = try catalog(user: user)
    #expect(merged.providers.map(\.id) == ["apple", "cloud", "lan"])
    #expect(merged.route(for: .suggestions) == [ref("lan/qwen"), ref("apple/system")])
    let cloud = try #require(merged.provider("cloud"))
    #expect(cloud.models.map(\.id) == ["big"])
    #expect(cloud.model("big")?.price == ModelPrice(input: 1.5, output: 7))
    #expect(cloud.model("big")?.capabilities.contextTokens == 200_000)
    #expect(cloud.headers == ["x-extra": "1"])
    #expect(cloud.baseURL?.host == "api.example.invalid")
    #expect(merged.budget(for: cloud) == 2)
    #expect(merged.monthlyBudgetUSD == 4)
    let lan = try #require(merged.provider("lan"))
    #expect(lan.locality == .homeNetwork)
    #expect(lan.auth == AuthScheme.none)
    // The default route loses the Mac it named, with a note, and keeps the rest.
    #expect(merged.route(for: .ask) == [ref("cloud/big"), ref("apple/system")])
    #expect(merged.warnings.map(\.message) == ["Route ask skips mac/llama, which is turned off."])
}

@Test func discoveredModelsJoinOnlyProvidersThatAllowDiscovery() throws {
    let defaults = discoveringConfig
    #expect(try catalog(defaults).provider("mac")?.discoverModels == true)
    let discovered: DiscoveredModels = ["mac": [ModelEntry(id: "mistral"), ModelEntry(id: "llama", context: 64000)],
                                        "cloud": [ModelEntry(id: "sneaky", context: 1000)]]
    let user = #"{ "schema": 1, "providers": [{ "id": "mac", "models": [{ "id": "mistral", "context": 12000 }] }] }"#
    let merged = try catalog(defaults, user: user, discovered: discovered)
    let mac = try #require(merged.provider("mac"))
    #expect(mac.models.map(\.id) == ["llama", "mistral"])
    #expect(mac.model("llama")?.capabilities.contextTokens == 64_000)
    // The owner's file wins over a live list, and a discovered model without a size gets a safe default.
    #expect(mac.model("mistral")?.capabilities.contextTokens == 12_000)
    #expect(try catalog(defaults, discovered: discovered).provider("mac")?.model("mistral")?.capabilities.contextTokens == 4_096)
    #expect(merged.provider("cloud")?.model("sneaky") == nil)
    // A route may name a model the live list has not delivered yet.
    let pending = try catalog(defaults, user: #"{ "schema": 1, "routes": { "ask": ["mac/not-yet-listed"] } }"#)
    #expect(pending.userLayer == .applied)
}

@Test func contextFallbackAppliesToLocalCompatibleModelsAndTheMacOverTailscale() throws {
    let user = #"""
        {"schema":1,"providers":[
          {"id":"mac","baseURL":"http://[fd7a:115c:a1e0::1]:11434/v1"},
          {"id":"lan","name":"LAN","kind":"openai-chat-completions","baseURL":"http://192.168.0.50/v1",
           "models":[{"id":"default"},{"id":"configured","context":8192,"maxOutput":3000}]}
        ]}
        """#
    let catalog = try ModelCatalog.resolveShippedDefaults(user: Data(user.utf8), discovered: [
        "mac": [ModelEntry(id: "discovered")],
        "openai": [ModelEntry(id: "discovered")]
    ])
    #expect(catalog.userLayer == .applied)
    #expect(catalog.provider("mac")?.locality == .cloud)
    #expect(catalog.provider("mac")?.model("discovered")?.capabilities.contextTokens == 4_096)
    #expect(catalog.provider("mac")?.model("discovered")?.capabilities.maxOutputTokens == 1_024)
    #expect(catalog.provider("lan")?.model("default")?.capabilities.contextTokens == 4_096)
    #expect(catalog.provider("lan")?.model("default")?.capabilities.maxOutputTokens == 1_024)
    #expect(catalog.provider("lan")?.model("configured")?.capabilities.contextTokens == 8_192)
    #expect(catalog.provider("lan")?.model("configured")?.capabilities.maxOutputTokens == 3_000)
    #expect(catalog.provider("openai")?.model("discovered")?.capabilities.contextTokens == 8_192)
    #expect(catalog.provider("openai")?.model("discovered")?.capabilities.maxOutputTokens == 4_096)
}

@Test(arguments: [
    ("{ not json", "Not a valid config file"),
    (#"{ "schema": 2 }"#, "Schema 2"),
    (#"{ "providers": [] }"#, "missing \"schema\""),
    (#"{ "schema": 1, "providers": [{ "id": "x", "kind": "openai-chat-completions", "name": "X", "baseURL": "https://a.example.invalid" }, { "id": "x" }] }"#, "appears twice"),
    (#"{ "schema": 1, "providers": [{ "id": "new", "name": "No kind", "baseURL": "https://a.example.invalid" }] }"#, "needs a kind"),
    (#"{ "schema": 1, "providers": [{ "id": "new", "kind": "openai-chat-completions", "name": "No URL" }] }"#, "needs a baseURL"),
    (#"{ "schema": 1, "providers": [{ "id": "cloud", "auth": "basic" }] }"#, "unknown auth"),
    (#"{ "schema": 1, "providers": [{ "id": "cloud", "baseURL": "ftp://files.example.invalid" }] }"#, "invalid baseURL"),
    (#"{ "schema": 1, "providers": [{ "id": "cloud", "baseURL": "https://user:secret@api.example.invalid" }] }"#, "invalid baseURL"),
    (#"{ "schema": 1, "providers": [{ "id": "apple", "baseURL": "https://api.example.invalid" }] }"#, "cannot have a baseURL"),
    (#"{ "schema": 1, "providers": [{ "id": "cloud", "models": [{ "id": "big", "price": { "in": -1, "out": 1 } }] }] }"#, "negative price"),
    (#"{ "schema": 1, "providers": [{ "id": "cloud", "models": [{ "id": "fresh" }] }] }"#, "needs a context size"),
    (#"{ "schema": 1, "providers": [{ "id": "bad/id", "kind": "x", "name": "x" }] }"#, "may use only"),
    (#"{ "schema": 1, "routes": { "ask": ["nowhere/model"] } }"#, "unknown provider"),
    (#"{ "schema": 1, "routes": { "ask": ["cloud/missing"] } }"#, "unknown model"),
    (#"{ "schema": 1, "routes": { "ask": ["no-slash"] } }"#, "not provider/model"),
    (#"{ "schema": 1, "monthlyBudgetUSD": -3 }"#, "monthlyBudgetUSD"),
])
func anInvalidUserFileIsReportedAndTheDefaultsStay(user: String, expected: String) throws {
    let merged = try catalog(user: user)
    guard case .rejected(let issues) = merged.userLayer else {
        Issue.record("Accepted an invalid user file: \(user)")
        return
    }
    #expect(issues.contains { $0.description.contains(expected) }, "\(issues)")
    #expect(merged.providers.map(\.id) == ["apple", "cloud", "mac"])
    #expect(merged.route(for: .ask) == [ref("cloud/big"), ref("mac/llama"), ref("apple/system")])
}

@Test func anUnknownKindIsAWarningNotAnError() throws {
    let user = #"{ "schema": 1, "providers": [{ "id": "future", "kind": "future-wire", "name": "Future", "baseURL": "https://f.example.invalid", "models": [{ "id": "m", "context": 1000 }] }] }"#
    let merged = try catalog(user: user)
    #expect(merged.userLayer == .applied)
    #expect(merged.warnings.map(\.message) == [#"Provider "future" has kind "future-wire", which this build has no adapter for."#])
    #expect(ModelRegistry(catalog: merged).entry("future")?.hasAdapter == false)
}

@Test func invalidShippedDefaultsThrow() {
    #expect(throws: ConfigError.self) { try catalog(#"{ "schema": 1, "providers": [{ "id": "x" }] }"#) }
    #expect(throws: ConfigError.self) { try catalog("[]") }
}

@Test func localityComesFromTheHostNotTheName() throws {
    let user = #"{ "schema": 1, "providers": [{ "id": "mac", "name": "My Mac (local)", "baseURL": "http://203.0.113.9:11434/v1" }] }"#
    #expect(try catalog(user: user).provider("mac")?.locality == .cloud)
    let cases: [(String, Locality)] = [
        ("localhost", .homeNetwork), ("studio.local", .homeNetwork), ("Studio.Local.", .homeNetwork),
        ("nas.home.arpa", .homeNetwork), ("10.0.0.2", .homeNetwork), ("172.16.5.4", .homeNetwork),
        ("172.32.0.1", .cloud), ("192.168.0.10", .homeNetwork), ("169.254.1.1", .homeNetwork), ("127.0.0.1", .homeNetwork),
        ("100.64.0.1", .cloud), ("8.8.8.8", .cloud), ("010.0.0.1", .cloud), ("10.0.0.256", .cloud),
        ("::1", .homeNetwork), ("fe80::1", .homeNetwork), ("fd12:3456::1", .homeNetwork), ("fc00::1", .homeNetwork),
        ("FD7A:115C:A1E0::1", .cloud), ("fd7a:115c:a1e0::", .cloud),
        ("fd7a:115c:a1e0::1%utun0", .cloud), ("fd7a:115c:a1e0:0:0:0:0:1", .cloud),
        ("::ffff:100.64.0.1", .cloud), ("[fd7a:115c:a1e0::1]", .cloud),
        ("fd7a:115c:a1e0:ffff:ffff:ffff:ffff:ffff", .cloud),
        ("fd7a:115c:a1df:ffff:ffff:ffff:ffff:ffff", .homeNetwork), ("fd7a:115c:a1e1::", .homeNetwork),
        ("fd::1", .cloud), ("2001:db8::1", .cloud), ("::ffff:192.168.1.1", .homeNetwork), ("::ffff:8.8.8.8", .cloud),
        ("mac", .cloud), ("api.example.invalid", .cloud), ("local.example.invalid", .cloud),
    ]
    for (host, expected) in cases {
        #expect(HostLocality.classify(host: host) == expected, "\(host)")
    }
    #expect(HostLocality.classify(URL(string: "http://[fe80::1]:8080/v1")) == .homeNetwork)
    #expect(HostLocality.classify(nil as URL?) == .cloud)
}

@Test func modelRefsSplitAtTheFirstSlash() {
    #expect(ModelRef("mac/library/llama3") == ModelRef(provider: "mac", model: "library/llama3"))
    for bad in ["", "/m", "p/", "p q/m", "p/m n", "nomodel"] { #expect(ModelRef(bad) == nil, "\(bad)") }
}

@Test func priceEstimatesUseDollarsPerMillionTokens() {
    let price = ModelPrice(input: 2, output: 10)
    #expect(abs(price.estimatedCost(TokenUsage(inputTokens: 12_000, outputTokens: 500)) - 0.029) < 1e-9)
}
