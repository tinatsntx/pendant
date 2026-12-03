import Foundation
@testable import PendantModels
import PendantModelsTesting

/// A synthetic three-tier config: a cloud API, a Mac on the home network (priced at zero) and the phone.
let tieredConfig = """
    { "schema": 1, "monthlyBudgetUSD": 10,
      "providers": [
        { "id": "apple", "kind": "apple-foundation-models", "name": "Apple on device",
          "models": [{ "id": "system", "context": 4096, "maxOutput": 512, "json": "object" }] },
        { "id": "cloud", "kind": "anthropic-messages", "name": "Cloud", "baseURL": "https://api.example.invalid",
          "auth": "x-api-key", "parameters": { "top_k": 5 },
          "models": [{ "id": "big", "context": 200000, "maxOutput": 8192, "json": "schema", "price": { "in": 2, "out": 10 } },
                     { "id": "plain", "context": 200000, "price": { "in": 1, "out": 1 } }] },
        { "id": "mac", "kind": "openai-chat-completions", "name": "My Mac", "baseURL": "http://studio.local:11434/v1",
          "auth": "none", "price": { "in": 0, "out": 0 }, "models": [{ "id": "llama", "context": 32000 }] } ],
      "routes": { "ask": ["cloud/big", "mac/llama", "apple/system"], "suggestions": ["apple/system"] } }
    """

/// The same config with discovery on for the Mac.
let discoveringConfig = tieredConfig.replacingOccurrences(of: #""auth": "none", "price""#,
                                                          with: #""auth": "none", "discoverModels": true, "price""#)

func catalog(_ defaults: String = tieredConfig, user: String? = nil, discovered: DiscoveredModels = [:]) throws -> ModelCatalog {
    try ModelCatalog.resolve(defaults: Data(defaults.utf8), user: user.map { Data($0.utf8) }, discovered: discovered)
}

/// Every kind gets a scripted adapter, so the router's checks can be exercised without a network.
func scriptedFactories(scripts: [String: [ScriptStep]] = [:], unavailable: [String: String] = [:],
                       probe: ScriptProbe = ScriptProbe()) -> [String: ProviderFactory] {
    let factory: ProviderFactory = { spec in
        ScriptedModelProvider(spec: spec, script: scripts[spec.id] ?? [.text("from \(spec.id)"), .finish],
                              available: unavailable[spec.id].map(ProviderAvailability.unavailable) ?? .available,
                              probe: probe)
    }
    return Dictionary(uniqueKeysWithValues: ProviderKind.known.map { ($0, factory) })
}

func router(_ catalog: ModelCatalog, state: RoutingState = RoutingState(), scripts: [String: [ScriptStep]] = [:],
            unavailable: [String: String] = [:], probe: ScriptProbe = ScriptProbe()) -> ModelRouter {
    ModelRouter(registry: ModelRegistry(catalog: catalog, factories: scriptedFactories(scripts: scripts, unavailable: unavailable,
                                                                                       probe: probe)),
                state: state)
}

func ref(_ text: String) -> ModelRef { ModelRef(text)! }

func collect(_ stream: AsyncThrowingStream<RoutedEvent, Error>) async -> (events: [RoutedEvent], error: Error?) {
    var events: [RoutedEvent] = []
    do {
        for try await event in stream { events.append(event) }
        return (events, nil)
    } catch {
        return (events, error)
    }
}

let syntheticRequest = ModelRequest(model: "", system: "Answer from the synthetic notes.",
                                    messages: [.user("What colour is the synthetic kite?")],
                                    maxOutputTokens: 100_000, feature: .ask)
