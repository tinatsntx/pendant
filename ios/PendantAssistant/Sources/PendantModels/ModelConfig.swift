import Foundation

// Declarative provider config (§3.2). Providers, models, endpoints, prices and routes are data.
// Three layers merge by id: the shipped defaults, then live model lists from providers that allow
// discovery, then the owner's providers.user.json. A bad user file never blocks the app: the loader
// reports it and uses the shipped defaults.
//
// Checked 2026-12-03 against the providers' pages (phase 1b): Anthropic's pricing page
// (platform.claude.com/docs/en/about-claude/pricing) lists Opus 5.5 at $4/$20, Sonnet 5.5 at $2/$10 and
// Haiku 5.5 at $0.10/$0.50, rising to $0.50/$2.50 for prompts over 100,000 tokens; all three have a 1M
// context and 128K maximum output. OpenAI's pricing page (developers.openai.com/api/docs/pricing) lists
// gpt-6.2-sol at $2/$10, gpt-6.1-terra at $1/$5 and gpt-6-luna at $0.10/$0.50, each higher above 272K
// input tokens, and its models page gives a 1.05M context and 128K output. gpt-6.2-sol's model page
// lists Chat Completions as supported; terra and luna were not checked one by one.
// TODO: Apple's on-device context size (4096) is still the design doc's starting point.

/// One config file, as written. Every field except `id` is optional so a later layer can patch
/// a single field of an earlier one.
public struct ModelConfigFile: Codable, Sendable, Equatable {
    public var schema: Int
    public var monthlyBudgetUSD: Double?
    public var providers: [ProviderEntry]?
    public var routes: [String: [String]]?

    public init(schema: Int = ModelConfigFile.currentSchema, monthlyBudgetUSD: Double? = nil,
                providers: [ProviderEntry]? = nil, routes: [String: [String]]? = nil) {
        self.schema = schema
        self.monthlyBudgetUSD = monthlyBudgetUSD
        self.providers = providers
        self.routes = routes
    }

    public static let currentSchema = 1
}

public struct ProviderEntry: Codable, Sendable, Equatable {
    public var id: String
    public var kind: String?
    public var name: String?
    public var baseURL: String?
    public var auth: String?
    public var headers: [String: String]?
    public var maxTokensField: String?
    public var discoverModels: Bool?
    public var parameters: [String: JSONValue]?
    public var monthlyBudgetUSD: Double?
    /// The price of every model of this provider that has none of its own, including discovered
    /// ones. A server the owner runs sets zero. Without any price an off-phone model is not used (§4.6).
    public var price: ModelPrice?
    /// false removes a provider defined by an earlier layer.
    public var enabled: Bool?
    public var models: [ModelEntry]?

    public init(id: String, kind: String? = nil, name: String? = nil, baseURL: String? = nil, auth: String? = nil,
                headers: [String: String]? = nil, maxTokensField: String? = nil, discoverModels: Bool? = nil,
                parameters: [String: JSONValue]? = nil, monthlyBudgetUSD: Double? = nil, price: ModelPrice? = nil,
                enabled: Bool? = nil, models: [ModelEntry]? = nil) {
        self.id = id
        self.kind = kind
        self.name = name
        self.baseURL = baseURL
        self.auth = auth
        self.headers = headers
        self.maxTokensField = maxTokensField
        self.discoverModels = discoverModels
        self.parameters = parameters
        self.monthlyBudgetUSD = monthlyBudgetUSD
        self.price = price
        self.enabled = enabled
        self.models = models
    }
}

public struct ModelEntry: Codable, Sendable, Equatable {
    public var id: String
    public var name: String?
    public var context: Int?
    public var maxOutput: Int?
    public var json: JSONSupport?
    public var streaming: Bool?
    public var tools: Bool?
    public var embeddings: Bool?
    public var price: ModelPrice?
    public var parameters: [String: JSONValue]?
    /// false removes a model defined by an earlier layer.
    public var enabled: Bool?

    public init(id: String, name: String? = nil, context: Int? = nil, maxOutput: Int? = nil, json: JSONSupport? = nil,
                streaming: Bool? = nil, tools: Bool? = nil, embeddings: Bool? = nil, price: ModelPrice? = nil,
                parameters: [String: JSONValue]? = nil, enabled: Bool? = nil) {
        self.id = id
        self.name = name
        self.context = context
        self.maxOutput = maxOutput
        self.json = json
        self.streaming = streaming
        self.tools = tools
        self.embeddings = embeddings
        self.price = price
        self.parameters = parameters
        self.enabled = enabled
    }
}

public enum AuthScheme: String, Sendable, Equatable, CaseIterable {
    case none
    case xAPIKey = "x-api-key"
    case bearer
}

/// The kinds this design defines. A config may name another kind; it is listed with no adapter.
public enum ProviderKind {
    public static let appleFoundationModels = "apple-foundation-models"
    public static let anthropicMessages = "anthropic-messages"
    public static let openAIChatCompletions = "openai-chat-completions"
    public static let known: Set<String> = [appleFoundationModels, anthropicMessages, openAIChatCompletions]
    /// Kinds that run on the phone and never have an endpoint.
    public static let onDevice: Set<String> = [appleFoundationModels]
    /// The most JSON support an adapter enforces, for kinds that enforce less than `.schema`.
    /// A config cannot advertise more than this. Apple's adapter checks for a JSON object only;
    /// guided generation from a schema arrives with suggestions (phase 4a).
    public static let jsonLimit: [String: JSONSupport] = [appleFoundationModels: .object]
}

/// The request field that caps a reply's output, per wire format. Every request sends exactly one,
/// and the usage ledger reserves for exactly that cap (§4.6). A config may only choose among the
/// fields a format's servers honor; anything else is refused at load time, since a misspelled field
/// would leave the reply uncapped.
public enum OutputCapField {
    public static let allowed: [String: Set<String>] = [
        ProviderKind.anthropicMessages: ["max_tokens"],
        ProviderKind.openAIChatCompletions: ["max_tokens", "max_completion_tokens"],
        ProviderKind.appleFoundationModels: [],
    ]

    /// The field a request of this kind sends: the configured one when it is allowed, otherwise the
    /// format's default.
    public static func field(kind: String, configured: String?) -> String {
        if let configured, allowed[kind]?.contains(configured) == true { return configured }
        return "max_tokens"
    }
}

// MARK: - Resolved catalog

public struct ProviderSpec: Sendable, Equatable, Identifiable {
    // The model list can give a context size. Ollama's /api/show would require another
    // outbound path, so use this fallback when the catalog has no size for a local model.
    package static let defaultLocalContext = 4_096

    public var id: String
    public var kind: String
    public var name: String
    public var baseURL: URL?
    public var auth: AuthScheme
    public var headers: [String: String]
    public var maxTokensField: String?
    public var discoverModels: Bool
    public var parameters: [String: JSONValue]
    public var monthlyBudgetUSD: Double?
    public var models: [ModelSpec]
    /// Computed from the endpoint's host, never trusted from the config (§4.2).
    public var locality: Locality
    /// The settings revision (`AssistantLibrary.settingsRevision`) this spec and its model list were
    /// read under, set by `AssistantLibrary.loadCatalog`. A provider and model chosen from this spec are
    /// bound to it: the outbound gate refuses, with `policyChanged`, every request through a spec whose
    /// revision is no longer current, retries included, so a model removed from the list since it was
    /// chosen is never sent to. Nil for a spec not read from Assistant Library (`ModelCatalog.resolve`
    /// on its own, as in tests and previews), which the gate checks only against its own snapshot.
    public var catalogRevision: UInt64? = nil

    public var host: String? { baseURL.flatMap(HostLocality.host(of:)) }
    /// The scheme, host and port a key for this provider is bound to (§4.4).
    public var keyOrigin: KeyOrigin? { baseURL.flatMap(KeyOrigin.init(url:)) }
    public var requiresCredential: Bool { auth != .none }

    public var descriptor: ProviderDescriptor {
        ProviderDescriptor(id: id, name: name, kind: kind, locality: locality, host: host)
    }

    public func model(_ id: String) -> ModelSpec? { models.first { $0.id == id } }

    package var usesLocalContextBudget: Bool {
        kind == ProviderKind.openAIChatCompletions && (id == "mac" || locality == .homeNetwork)
    }
}

public struct ModelSpec: Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var capabilities: ModelCapabilities
    public var price: ModelPrice?
    public var parameters: [String: JSONValue]

    public func descriptor(provider: String) -> ModelDescriptor {
        ModelDescriptor(ref: ModelRef(provider: provider, model: id), name: name, capabilities: capabilities,
                        price: price, parameters: parameters)
    }
}

public struct ConfigIssue: Sendable, Equatable, CustomStringConvertible {
    public enum Severity: Sendable, Equatable { case error, warning }
    public var severity: Severity
    public var layer: String
    public var message: String

    public var description: String { "\(layer): \(message)" }
}

public struct ConfigError: Error, Sendable, Equatable, CustomStringConvertible {
    public var issues: [ConfigIssue]
    public var description: String { issues.filter { $0.severity == .error }.map(\.description).joined(separator: "\n") }
}

/// Live model lists keyed by provider id. Phase 1b's adapters fill this; 1a only merges it.
public typealias DiscoveredModels = [String: [ModelEntry]]

public struct ModelCatalog: Sendable, Equatable {
    public enum UserLayer: Sendable, Equatable {
        case absent
        case applied
        /// The user file was rejected, so only the shipped defaults (and discovery) apply.
        case rejected([ConfigIssue])
    }

    public var providers: [ProviderSpec]
    public var routes: [Feature: [ModelRef]]
    public var defaultRoutes: [Feature: [ModelRef]]
    public var monthlyBudgetUSD: Double?
    public var userLayer: UserLayer
    /// Non-fatal notes, such as a kind this build has no adapter for.
    public var warnings: [ConfigIssue]
    /// The settings revision this catalog was read under, also stamped on every provider
    /// (`ProviderSpec.catalogRevision`). Nil when it was not read from Assistant Library.
    public private(set) var revision: UInt64? = nil
    /// True when the owner's layer could not be read or was rejected, so the shipped defaults stand in.
    /// Such a catalog is for display only: nothing may send, spend, or widen a key from it.
    public private(set) var isDisplayOnly = false

    /// This catalog with every provider bound to `revision`.
    public func bound(to revision: UInt64) -> ModelCatalog {
        var catalog = self
        catalog.revision = revision
        for index in catalog.providers.indices { catalog.providers[index].catalogRevision = revision }
        return catalog
    }

    /// A revision no settings counter reaches, so the outbound gate never treats it as current.
    public static let unusableRevision = UInt64.max

    /// This catalog for display only: read under `revision`, but every provider is bound to a revision
    /// that is never current, so the outbound gate refuses any request through it. Used when the owner's
    /// layer could not be read or was rejected, because the shipped defaults alone may include a provider
    /// or model the owner turned off. On-device providers never pass through the gate and stay usable.
    public func boundForDisplayOnly(readUnder revision: UInt64) -> ModelCatalog {
        var catalog = self
        catalog.revision = revision
        catalog.isDisplayOnly = true
        for index in catalog.providers.indices { catalog.providers[index].catalogRevision = Self.unusableRevision }
        return catalog
    }

    public func provider(_ id: String) -> ProviderSpec? { providers.first { $0.id == id } }

    public func model(_ ref: ModelRef) -> (ProviderSpec, ModelSpec)? {
        guard let provider = provider(ref.provider), let model = provider.model(ref.model) else { return nil }
        return (provider, model)
    }

    public func route(for feature: Feature) -> [ModelRef] { routes[feature] ?? [] }

    public func budget(for provider: ProviderSpec) -> Double? { provider.monthlyBudgetUSD ?? monthlyBudgetUSD }

    /// Merge the layers. Errors in the shipped defaults throw; errors in the user file are reported
    /// in `userLayer` and that file is ignored.
    public static func resolve(defaults: Data, user: Data?, discovered: DiscoveredModels = [:]) throws -> ModelCatalog {
        let base = try ConfigRules.decode(defaults, layer: "providers.default.json")
        let baseCatalog = try merge(base, user: nil, discovered: discovered)
        guard let user else { return baseCatalog }
        do {
            let patch = try ConfigRules.decode(user, layer: "providers.user.json")
            var merged = try merge(base, user: patch, discovered: discovered)
            merged.defaultRoutes = baseCatalog.routes
            merged.userLayer = .applied
            return merged
        } catch let error as ConfigError {
            var fallback = baseCatalog
            fallback.userLayer = .rejected(error.issues.filter { $0.severity == .error })
            return fallback
        }
    }

    public static func resolveShippedDefaults(user: Data?, discovered: DiscoveredModels = [:]) throws -> ModelCatalog {
        try resolve(defaults: try ShippedConfig.defaultData(), user: user, discovered: discovered)
    }

    static func merge(_ base: ModelConfigFile, user: ModelConfigFile?, discovered: DiscoveredModels) throws -> ModelCatalog {
        var issues: [ConfigIssue] = []
        try ConfigRules.checkLayer(base, layer: "providers.default.json", issues: &issues)
        if let user {
            try ConfigRules.checkLayer(user, layer: "providers.user.json", issues: &issues)
        }

        var order: [String] = []
        var entries: [String: ProviderEntry] = [:]
        func apply(_ providers: [ProviderEntry]) {
            for patch in providers {
                if let existing = entries[patch.id] {
                    entries[patch.id] = ConfigRules.patch(existing, with: patch)
                } else {
                    order.append(patch.id)
                    entries[patch.id] = patch
                }
            }
        }
        // Discovery adds models only to providers that allow it once every layer is merged, so an
        // endpoint the owner added, or switched discovery on or off for, is treated as written.
        // The live list goes under the owner's file, so the owner's model entries still win.
        apply(base.providers ?? [])
        apply(user?.providers ?? [])
        let effective = entries, effectiveOrder = order
        order = []
        entries = [:]
        apply(base.providers ?? [])
        let discoveredPatches: [ProviderEntry] = effectiveOrder.compactMap { id in
            guard effective[id]?.discoverModels == true, effective[id]?.enabled != false,
                  let models = discovered[id], !models.isEmpty else { return nil }
            return ProviderEntry(id: id, models: models)
        }
        apply(discoveredPatches)
        apply(user?.providers ?? [])

        var providers: [ProviderSpec] = []
        for id in order {
            guard let entry = entries[id], entry.enabled != false else { continue }
            let layer = user?.providers?.contains { $0.id == id } == true ? "providers.user.json" : "providers.default.json"
            if let spec = ConfigRules.spec(from: entry, layer: layer, issues: &issues) { providers.append(spec) }
        }

        var routes: [Feature: [ModelRef]] = [:]
        for (layerName, file) in [("providers.default.json", Optional(base)), ("providers.user.json", user)] {
            guard let file else { continue }
            for (feature, refs) in file.routes ?? [:] {
                var parsed: [ModelRef] = []
                for text in refs {
                    guard let ref = ModelRef(text) else {
                        issues.append(.init(severity: .error, layer: layerName,
                                            message: "Route \(feature) has \"\(text)\", which is not provider/model."))
                        continue
                    }
                    // An entry a layer turned off leaves the routes that name it, with a note.
                    let turnedOff = entries[ref.provider]?.enabled == false
                        || entries[ref.provider]?.models?.first(where: { $0.id == ref.model })?.enabled == false
                    if turnedOff {
                        issues.append(.init(severity: .warning, layer: layerName,
                                            message: "Route \(feature) skips \(ref), which is turned off."))
                        continue
                    }
                    guard let provider = providers.first(where: { $0.id == ref.provider }) else {
                        issues.append(.init(severity: .error, layer: layerName,
                                            message: "Route \(feature) names unknown provider \"\(ref.provider)\"."))
                        continue
                    }
                    // A discovered model may not be listed until the live list arrives.
                    guard provider.model(ref.model) != nil || provider.discoverModels else {
                        issues.append(.init(severity: .error, layer: layerName,
                                            message: "Route \(feature) names unknown model \"\(ref)\"."))
                        continue
                    }
                    if !parsed.contains(ref) { parsed.append(ref) }
                }
                routes[Feature(feature)] = parsed
            }
        }

        if let budget = user?.monthlyBudgetUSD ?? base.monthlyBudgetUSD, !(budget >= 0) || !budget.isFinite {
            issues.append(.init(severity: .error, layer: "config", message: "monthlyBudgetUSD must be zero or more."))
        }
        let errors = issues.filter { $0.severity == .error }
        if !errors.isEmpty { throw ConfigError(issues: errors) }
        return ModelCatalog(providers: providers, routes: routes, defaultRoutes: routes,
                            monthlyBudgetUSD: user?.monthlyBudgetUSD ?? base.monthlyBudgetUSD,
                            userLayer: .absent, warnings: issues.filter { $0.severity == .warning })
    }
}

/// The shipped `providers.default.json`.
public enum ShippedConfig {
    public static func defaultData() throws -> Data {
        // A file path and FileManager, not a URL loader: this read can only ever touch a file.
        guard let path = Bundle.module.path(forResource: "providers.default", ofType: "json"),
              let data = FileManager.default.contents(atPath: path) else {
            throw CocoaError(.fileNoSuchFile)
        }
        return data
    }
}

enum ConfigRules {
    static let defaultMaxOutput = 4_096
    static let discoveredContext = 8_192

    static func isValidIdentifier(_ text: String) -> Bool {
        !text.isEmpty && text.count <= 128 && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }
    }

    static func decode(_ data: Data, layer: String) throws -> ModelConfigFile {
        do {
            return try JSONDecoder().decode(ModelConfigFile.self, from: data)
        } catch {
            throw ConfigError(issues: [.init(severity: .error, layer: layer, message: "Not a valid config file: \(describe(error))")])
        }
    }

    private static func describe(_ error: Error) -> String {
        switch error as? DecodingError {
        case .dataCorrupted(let context): return context.debugDescription + path(context)
        case .keyNotFound(let key, let context): return "missing \"\(key.stringValue)\"" + path(context)
        case .typeMismatch(_, let context), .valueNotFound(_, let context): return "wrong type" + path(context)
        default: return "unreadable JSON"
        }
    }

    private static func path(_ context: DecodingError.Context) -> String {
        let keys = context.codingPath.map { $0.intValue.map(String.init) ?? $0.stringValue }
        return keys.isEmpty ? "" : " at \(keys.joined(separator: "."))"
    }

    static func checkLayer(_ file: ModelConfigFile, layer: String, issues: inout [ConfigIssue]) throws {
        func error(_ message: String) { issues.append(.init(severity: .error, layer: layer, message: message)) }
        guard file.schema == ModelConfigFile.currentSchema else {
            throw ConfigError(issues: [.init(severity: .error, layer: layer,
                                             message: "Schema \(file.schema) is not supported. This build reads schema \(ModelConfigFile.currentSchema).")])
        }
        var seen: Set<String> = []
        for provider in file.providers ?? [] {
            if !isValidIdentifier(provider.id) { error("Provider id \"\(provider.id)\" may use only letters, digits, - _ and .") }
            if !seen.insert(provider.id).inserted { error("Provider \"\(provider.id)\" appears twice.") }
            if let auth = provider.auth, AuthScheme(rawValue: auth) == nil {
                error("Provider \"\(provider.id)\" has unknown auth \"\(auth)\". Use none, x-api-key or bearer.")
            }
            if let budget = provider.monthlyBudgetUSD, !(budget >= 0) || !budget.isFinite {
                error("Provider \"\(provider.id)\" has a negative budget.")
            }
            if let price = provider.price, let problem = priceProblem(price) {
                error("Provider \"\(provider.id)\" \(problem)")
            }
            var models: Set<String> = []
            for model in provider.models ?? [] {
                if model.id.isEmpty || model.id.contains(where: \.isWhitespace) {
                    error("Provider \"\(provider.id)\" has a model with an empty or spaced id.")
                }
                if !models.insert(model.id).inserted { error("Model \"\(provider.id)/\(model.id)\" appears twice.") }
                if let context = model.context, context <= 0 { error("Model \"\(provider.id)/\(model.id)\" needs a positive context.") }
                if let output = model.maxOutput, output <= 0 { error("Model \"\(provider.id)/\(model.id)\" needs a positive maxOutput.") }
                if let price = model.price, let problem = priceProblem(price) {
                    error("Model \"\(provider.id)/\(model.id)\" \(problem)")
                }
            }
        }
    }

    /// Tiers must rise: each threshold above the last, and no rate below the one before it. A tier
    /// that got cheaper would let a request reserved at the ceiling's low rate settle at a higher one.
    static func priceProblem(_ price: ModelPrice) -> String? {
        func valid(_ rate: Double) -> Bool { rate >= 0 && rate.isFinite }
        guard valid(price.input), valid(price.output) else { return "has a negative price." }
        var threshold = 0
        var input = price.input, output = price.output
        for tier in price.tiers ?? [] {
            guard valid(tier.input), valid(tier.output) else { return "has a negative price." }
            guard tier.aboveInputTokens > threshold else {
                return "has price tiers that are not in ascending order of aboveInputTokens."
            }
            guard tier.input >= input, tier.output >= output else {
                return "has a price tier cheaper than the one before it. Tiers may only raise prices."
            }
            threshold = tier.aboveInputTokens
            input = tier.input
            output = tier.output
        }
        return nil
    }

    static func patch(_ base: ProviderEntry, with patch: ProviderEntry) -> ProviderEntry {
        var result = base
        result.kind = patch.kind ?? base.kind
        result.name = patch.name ?? base.name
        result.baseURL = patch.baseURL ?? base.baseURL
        result.auth = patch.auth ?? base.auth
        result.headers = patch.headers.map { (base.headers ?? [:]).merging($0) { $1 } } ?? base.headers
        result.maxTokensField = patch.maxTokensField ?? base.maxTokensField
        result.discoverModels = patch.discoverModels ?? base.discoverModels
        result.parameters = patch.parameters.map { (base.parameters ?? [:]).merging($0) { $1 } } ?? base.parameters
        result.monthlyBudgetUSD = patch.monthlyBudgetUSD ?? base.monthlyBudgetUSD
        result.price = patch.price ?? base.price
        result.enabled = patch.enabled ?? base.enabled
        var models = base.models ?? []
        for model in patch.models ?? [] {
            if let index = models.firstIndex(where: { $0.id == model.id }) {
                models[index] = Self.patch(models[index], with: model)
            } else {
                models.append(model)
            }
        }
        result.models = models
        return result
    }

    static func patch(_ base: ModelEntry, with patch: ModelEntry) -> ModelEntry {
        var result = base
        result.name = patch.name ?? base.name
        result.context = patch.context ?? base.context
        result.maxOutput = patch.maxOutput ?? base.maxOutput
        result.json = patch.json ?? base.json
        result.streaming = patch.streaming ?? base.streaming
        result.tools = patch.tools ?? base.tools
        result.embeddings = patch.embeddings ?? base.embeddings
        result.price = patch.price ?? base.price
        result.parameters = patch.parameters.map { (base.parameters ?? [:]).merging($0) { $1 } } ?? base.parameters
        result.enabled = patch.enabled ?? base.enabled
        return result
    }

    static func spec(from entry: ProviderEntry, layer: String, issues: inout [ConfigIssue]) -> ProviderSpec? {
        func error(_ message: String) { issues.append(.init(severity: .error, layer: layer, message: message)) }
        guard let kind = entry.kind, !kind.isEmpty else { error("Provider \"\(entry.id)\" needs a kind."); return nil }
        guard let name = entry.name, !name.isEmpty else { error("Provider \"\(entry.id)\" needs a name."); return nil }
        let onDevice = ProviderKind.onDevice.contains(kind)
        var url: URL?
        if let text = entry.baseURL {
            guard !onDevice else { error("Provider \"\(entry.id)\" runs on device and cannot have a baseURL."); return nil }
            guard let parsed = URL(string: text), let scheme = parsed.scheme?.lowercased(), ["http", "https"].contains(scheme),
                  HostLocality.host(of: parsed) != nil, parsed.user == nil, parsed.password == nil, parsed.query == nil else {
                error("Provider \"\(entry.id)\" has an invalid baseURL. Use an http or https address with a host and no credentials.")
                return nil
            }
            url = parsed
        } else if !onDevice {
            error("Provider \"\(entry.id)\" needs a baseURL.")
            return nil
        }
        if !ProviderKind.known.contains(kind) {
            issues.append(.init(severity: .warning, layer: layer,
                                message: "Provider \"\(entry.id)\" has kind \"\(kind)\", which this build has no adapter for."))
        }
        if let field = entry.maxTokensField, let allowed = OutputCapField.allowed[kind], !allowed.contains(field) {
            let names = allowed.sorted().joined(separator: " or ")
            error("Provider \"\(entry.id)\" has maxTokensField \"\(field)\", which \(kind) does not honor as an output cap. Use \(names).")
            return nil
        }
        let discover = entry.discoverModels ?? false
        let jsonLimit = ProviderKind.jsonLimit[kind]
        let auth = entry.auth.flatMap(AuthScheme.init(rawValue:)) ?? .none
        var spec = ProviderSpec(id: entry.id, kind: kind, name: name, baseURL: url, auth: onDevice ? .none : auth,
                                headers: entry.headers ?? [:], maxTokensField: entry.maxTokensField, discoverModels: discover,
                                parameters: entry.parameters ?? [:], monthlyBudgetUSD: entry.monthlyBudgetUSD, models: [],
                                locality: onDevice ? .onDevice : HostLocality.classify(url))
        let fallbackContext = spec.usesLocalContextBudget ? ProviderSpec.defaultLocalContext : (discover ? discoveredContext : nil)
        for model in entry.models ?? [] where model.enabled != false {
            guard let context = model.context ?? fallbackContext else {
                error("Model \"\(entry.id)/\(model.id)\" needs a context size.")
                continue
            }
            var json = model.json ?? .none
            if let jsonLimit, json > jsonLimit {
                issues.append(.init(severity: .warning, layer: layer,
                                    message: "Model \"\(entry.id)/\(model.id)\" lists \(json.rawValue) output, but this version checks \(jsonLimit.rawValue) output only."))
                json = jsonLimit
            }
            let outputDefault = spec.usesLocalContextBudget ? min(defaultMaxOutput, max(1, context / 4)) : defaultMaxOutput
            let capabilities = ModelCapabilities(
                streaming: model.streaming ?? true, tools: model.tools ?? false, embeddings: model.embeddings ?? false,
                json: json, contextTokens: context,
                maxOutputTokens: min(model.maxOutput ?? outputDefault, context))
            // On-device models cost nothing, whatever the config says.
            let price = onDevice ? nil : model.price ?? entry.price
            spec.models.append(ModelSpec(id: model.id, name: model.name ?? model.id, capabilities: capabilities,
                                         price: price, parameters: (entry.parameters ?? [:]).merging(model.parameters ?? [:]) { $1 }))
        }
        return spec
    }
}
