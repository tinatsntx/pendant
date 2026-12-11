import Foundation

/// The owner's per-feature switches (§4.3). Every feature starts on device.
public struct FeaturePolicy: Codable, Sendable, Equatable {
    public var allowHomeNetwork: Bool
    public var allowCloud: Bool
    /// "Allow cloud in background". It also covers the Mac, since both leave the phone.
    public var allowOffDeviceInBackground: Bool

    public init(allowHomeNetwork: Bool = false, allowCloud: Bool = false, allowOffDeviceInBackground: Bool = false) {
        self.allowHomeNetwork = allowHomeNetwork
        self.allowCloud = allowCloud
        self.allowOffDeviceInBackground = allowOffDeviceInBackground
    }

    public static let onDeviceOnly = FeaturePolicy()

    public func allows(_ locality: Locality) -> Bool {
        switch locality {
        case .onDevice: true
        case .homeNetwork: allowHomeNetwork
        case .cloud: allowCloud
        }
    }
}

/// Everything the router needs besides config. Keys and spending come from phase 1b's Keychain
/// store and usage ledger; 1a callers pass what they have.
public struct RoutingState: Sendable, Equatable {
    public var policies: [Feature: FeaturePolicy]
    /// Providers with a saved key. Providers with `auth: none` need none.
    public var savedCredentials: Set<String>
    /// Estimated spending this month, including requests still running. Phase 1b's ledger reserves
    /// each request's worst-case cost before it starts and settles it when the response reports usage.
    public var monthlySpendUSD: [String: Double]
    /// Providers the owner explicitly allowed past their budget this month.
    public var budgetOverrides: Set<String>

    public init(policies: [Feature: FeaturePolicy] = [:], savedCredentials: Set<String> = [],
                monthlySpendUSD: [String: Double] = [:], budgetOverrides: Set<String> = []) {
        self.policies = policies
        self.savedCredentials = savedCredentials
        self.monthlySpendUSD = monthlySpendUSD
        self.budgetOverrides = budgetOverrides
    }

    public func policy(for feature: Feature) -> FeaturePolicy { policies[feature] ?? .onDeviceOnly }
}

public struct ModelRequirements: Sendable, Equatable {
    public var json: JSONSupport
    public var tools: Bool
    public var minContextTokens: Int

    public init(json: JSONSupport = .none, tools: Bool = false, minContextTokens: Int = 0) {
        self.json = json
        self.tools = tools
        self.minContextTokens = minContextTokens
    }
}

public struct RoutingContext: Sendable, Equatable {
    public var feature: Feature
    public var background: Bool
    /// True when the request carries text from a day or recording marked Private. The shared source
    /// check (2b) enforces Private marks, and the network adapters' outbound gate checks the request's
    /// `sources` again at send time; the router refuses off-phone models as one more check.
    public var includesPrivateMaterial: Bool
    public var requirements: ModelRequirements
    /// A one-chat choice, such as Ask's model picker. The feature's route still follows it as fallback.
    public var override: ModelRef?

    public init(feature: Feature, background: Bool = false, includesPrivateMaterial: Bool = false,
                requirements: ModelRequirements = .init(), override: ModelRef? = nil) {
        self.feature = feature
        self.background = background
        self.includesPrivateMaterial = includesPrivateMaterial
        self.requirements = requirements
        self.override = override
    }
}

public enum SkipReason: Sendable, Equatable {
    case unknownModel
    /// Fallback only moves toward the phone. This entry is farther than one listed before it.
    case awayFromPhone
    case noAdapter
    case notConfigured
    case privateMaterial
    case localityNotAllowed(Locality)
    case backgroundNotAllowed
    case notCapable(String)
    case overBudget
    /// An off-phone model with no price in config. Unknown prices count as paid (§4.6).
    case priceUnknown
    case unreachable(String)
    /// The owner's AI settings could not be read or were rejected, so the shipped defaults are shown for
    /// display only and no off-phone model may answer until the settings read again.
    case settingsUnreadable

    public var explanation: String {
        switch self {
        case .unknownModel: "Not in the model list"
        case .awayFromPhone: "Fallback never moves away from the phone"
        case .noAdapter: "Not supported in this version of Keeper"
        case .notConfigured: "No key saved"
        case .privateMaterial: "Private recordings stay on this iPhone"
        case .localityNotAllowed(.homeNetwork): "Mac use is off for this feature"
        case .localityNotAllowed: "Cloud use is off for this feature"
        case .backgroundNotAllowed: "Off-phone use in the background is off"
        case .notCapable(let detail): detail
        case .overBudget: "Monthly budget reached"
        case .priceUnknown: "No price set, so its spending cannot be counted against a budget"
        case .unreachable(let detail): detail
        case .settingsUnreadable: "Your AI settings couldn't be read, so off-phone models are paused"
        }
    }
}

public struct RouteCandidate: Sendable {
    public var provider: ProviderSpec
    public var model: ModelSpec
    public var adapter: any ModelProvider

    public var ref: ModelRef { ModelRef(provider: provider.id, model: model.id) }
    public var locality: Locality { provider.locality }
}

public struct RouteDecision: Sendable {
    public struct Skip: Sendable, Equatable {
        public var ref: ModelRef
        public var reason: SkipReason
    }

    /// The route as listed, before any check.
    public var route: [ModelRef]
    /// Usable models in fallback order. The first one answers unless it fails before its first token.
    public var candidates: [RouteCandidate]
    public var skipped: [Skip]

    public var selected: RouteCandidate? { candidates.first }
}

public enum RoutingError: Error, Sendable, Equatable {
    /// No model on the route is usable. Callers fall back to their extractive path, if any.
    case noModel([RouteDecision.Skip])
}

/// What a routed stream reports besides the model's own events.
public enum RoutedEvent: Sendable, Equatable {
    /// The model that answers. Sent once, before its first event.
    case answeredBy(ModelRef, Locality)
    /// A model failed before its first token, and the next one closer to the phone is tried.
    case fellBack(from: ModelRef, error: ModelError)
    case event(ModelEvent)
}

/// Picks the first usable model on a feature's route (§3.3) and falls back, toward the phone only,
/// when a model fails before its first token.
public struct ModelRouter: Sendable {
    public let registry: ModelRegistry
    public let state: RoutingState

    public init(registry: ModelRegistry, state: RoutingState) {
        self.registry = registry
        self.state = state
    }

    public func route(for context: RoutingContext) -> [ModelRef] {
        var route = registry.catalog.route(for: context.feature)
        if let override = context.override {
            route.removeAll { $0 == override }
            route.insert(override, at: 0)
        }
        return route
    }

    /// Checks each model in order: configured, allowed, capable, under budget, reachable.
    public func decide(_ context: RoutingContext) async -> RouteDecision {
        let route = route(for: context)
        let policy = state.policy(for: context.feature)
        var decision = RouteDecision(route: route, candidates: [], skipped: [])
        var ceiling = Locality.cloud
        let catalog = registry.catalog
        for ref in route {
            func skip(_ reason: SkipReason) { decision.skipped.append(.init(ref: ref, reason: reason)) }
            let entry = registry.entry(ref.provider)
            switch Self.eligibility(of: ref, provider: entry?.spec, hasAdapter: entry?.hasAdapter ?? false, policy: policy,
                                    background: context.background, budget: { catalog.budget(for: $0) },
                                    now: Changeable(state: state, context: context), ceiling: &ceiling) {
            case .skipped(let reason):
                skip(reason)
            case .usable(let provider, let model):
                guard let adapter = entry?.provider else { skip(.noAdapter); continue }
                if case .unavailable(let reason) = await adapter.availability() { skip(.unreachable(reason)); continue }
                decision.candidates.append(RouteCandidate(provider: provider, model: model, adapter: adapter))
            }
        }
        return decision
    }

    /// What `eligibility` says about one route entry.
    enum Eligibility {
        case usable(ProviderSpec, ModelSpec)
        case skipped(SkipReason)
    }

    /// The inputs of a decision that can change at any moment: keys, spending, and the request itself
    /// (Private text, required capabilities).
    struct Changeable {
        var state: RoutingState
        var context: RoutingContext
    }

    /// The router's checks for one route entry, in the order `decide` makes them, except whether the
    /// adapter is reachable now. `decide` and `ModelCatalog.providersUsedInBackground` both call it,
    /// so the key-widening rule cannot drift from the router.
    ///
    /// A later entry farther from the phone than an earlier one is never used, even if the earlier one
    /// is unusable, so a feature set to on device never reaches the network. The ceiling comes from
    /// the provider before the model is looked up, so a model the live list has not delivered yet
    /// still holds the route at its provider's locality. A provider that is not in the catalog could
    /// have sent text anywhere, so it holds the route on the phone. `ceiling` is updated for the next
    /// entry whatever the result.
    ///
    /// With `now` nil only what config, this build and the feature's switches decide is checked:
    /// keys, spending, Private text and capabilities are taken to allow. A model with no price is
    /// refused either way.
    static func eligibility(of ref: ModelRef, provider: ProviderSpec?, hasAdapter: Bool, policy: FeaturePolicy,
                            background: Bool, budget: (ProviderSpec) -> Double?, now: Changeable?,
                            ceiling: inout Locality) -> Eligibility {
        guard let provider else {
            ceiling = .onDevice
            return .skipped(.unknownModel)
        }
        defer { ceiling = min(ceiling, provider.locality) }
        guard provider.locality <= ceiling else { return .skipped(.awayFromPhone) }
        guard let model = provider.model(ref.model) else { return .skipped(.unknownModel) }
        // A display-only catalog shows the route but never lets an off-phone model answer.
        if provider.locality.leavesPhone, provider.catalogRevision == ModelCatalog.unusableRevision {
            return .skipped(.settingsUnreadable)
        }
        guard hasAdapter else { return .skipped(.noAdapter) }
        if let now, provider.requiresCredential, !now.state.savedCredentials.contains(provider.id) {
            return .skipped(.notConfigured)
        }
        if provider.locality.leavesPhone {
            if let now, now.context.includesPrivateMaterial { return .skipped(.privateMaterial) }
            guard policy.allows(provider.locality) else { return .skipped(.localityNotAllowed(provider.locality)) }
            guard !background || policy.allowOffDeviceInBackground else { return .skipped(.backgroundNotAllowed) }
        }
        if let now, let gap = capabilityGap(model.capabilities, now.context.requirements) { return .skipped(.notCapable(gap)) }
        if let gap = budgetGap(provider: provider, model: model, budget: budget(provider), state: now?.state) { return .skipped(gap) }
        return .usable(provider, model)
    }

    /// Only models known to be free skip the budget: on-device ones, and ones priced at zero.
    /// A model with no price counts as paid, and since its spending could never be counted it is
    /// refused until a price is set, whether or not a budget is configured. A priced model stops at
    /// the cap unless the owner overrode it. With no budget configured there is no cap. Without
    /// `state`, spending is not checked.
    static func budgetGap(provider: ProviderSpec, model: ModelSpec, budget: Double?, state: RoutingState?) -> SkipReason? {
        guard provider.locality.leavesPhone else { return nil }
        guard let price = model.price else { return .priceUnknown }
        if price.isFree { return nil }
        guard let budget, let state else { return nil }
        if state.monthlySpendUSD[provider.id, default: 0] >= budget, !state.budgetOverrides.contains(provider.id) {
            return .overBudget
        }
        return nil
    }

    static func capabilityGap(_ capabilities: ModelCapabilities, _ needs: ModelRequirements) -> String? {
        if !capabilities.chat { return "Not a chat model" }
        if capabilities.json < needs.json { return "No structured output" }
        if needs.tools, !capabilities.tools { return "No tool use" }
        if capabilities.contextTokens < needs.minContextTokens { return "Context too small" }
        return nil
    }

    /// Sends `request` to the routed model. The router sets `model`, caps `maxOutputTokens` to the
    /// model's limit and merges the config's parameters under the request's own.
    ///
    /// The router reads from the model only as fast as its own reader takes events: at most
    /// `StreamLimits.maximumQueuedEventBytes` of events wait for the reader (`EventPipe`), so a slow
    /// screen holds the model's stream back instead of collecting its events in memory.
    public func stream(_ request: ModelRequest, context: RoutingContext) -> AsyncThrowingStream<RoutedEvent, Error> {
        EventPipe<RoutedEvent>.stream(limit: StreamLimits.maximumQueuedEventBytes, size: { $0.retainedBytes }) { pipe in
            let decision = await decide(context)
            try Task.checkCancellation()
            try await Self.run(request, context: context, decision: decision, into: pipe)
        }
    }

    private static func run(_ template: ModelRequest, context: RoutingContext, decision: RouteDecision,
                            into pipe: EventPipe<RoutedEvent>) async throws {
        guard !decision.candidates.isEmpty else { throw RoutingError.noModel(decision.skipped) }
        var lastError: Error = RoutingError.noModel(decision.skipped)
        for candidate in decision.candidates {
            try Task.checkCancellation()
            var request = template
            request.model = candidate.model.id
            request.feature = context.feature
            // The adapter's gate checks the background switch again (§4.3).
            request.background = template.background || context.background
            request.maxOutputTokens = max(1, min(template.maxOutputTokens, candidate.model.capabilities.maxOutputTokens))
            request.parameters = candidate.model.parameters.merging(template.parameters) { $1 }
            var pending: [ModelEvent] = []
            var committed = false
            func commit() async throws {
                guard !committed else { return }
                committed = true
                try await pipe.send(.answeredBy(candidate.ref, candidate.locality))
                for event in pending { try await pipe.send(.event(event)) }
                pending.removeAll()
            }
            do {
                for try await event in candidate.adapter.send(request) {
                    if committed {
                        try await pipe.send(.event(event))
                    } else {
                        pending.append(event)
                        // Usage may arrive first. Output or a finish commits to this model.
                        if case .usage = event { continue }
                        try await commit()
                    }
                }
                try Task.checkCancellation()
                try await commit()
                return
            } catch let error as ModelError where !committed {
                // Fallback happens before the first token only, only to the next, closer model, and
                // only after an error that concerns this model alone (`fallback(after:)`). A refusal
                // that undoes the whole decision goes back to the caller, and nothing else is sent.
                guard Self.fallback(after: error) == .nextCandidate else { throw error }
                try await pipe.send(.fellBack(from: candidate.ref, error: error))
                lastError = error
            }
        }
        throw lastError
    }

    /// What the router does when a candidate fails before its first token.
    public enum Fallback: Sendable, Equatable {
        /// Try the next candidate, which is no farther from the phone.
        case nextCandidate
        /// End the request with this error. No other candidate is tried.
        case stop
    }

    /// The fallback rule, for an error raised before the model's first token. Errors after output
    /// never fall back, whatever they are, so no text is answered twice.
    ///
    /// A candidate may give way to the next one only when the failure belongs to that model or its
    /// provider alone, so the next, closer model could succeed with the same decision: the network or
    /// the server failed, the provider is rate limited, over its budget or has no usable key, the
    /// model cannot take the request, or an on-device model is not ready. The gate refusals in this
    /// group are about one provider's address, key, price or paid spending (`hostNotInConfig`,
    /// `insecureScheme`, `keyNotForHost`, `priceUnknown`, `ledgerNotSaved`), which a closer model does
    /// not share.
    ///
    /// The route stops when the refusal means the decision itself no longer holds. `policyChanged`
    /// says the switches, the model list or the Private marks changed after the route was chosen, so
    /// every later candidate was chosen on the old settings too. `featureNotAllowed`,
    /// `backgroundNotAllowed` and `setupNotForeground` say the live switches or scene state forbid what
    /// the router's snapshot allowed, and `privateMaterial` says the text is Private when the router
    /// was told it was not. The caller must route again with the current settings and the request's
    /// real sources.
    ///
    /// The switch lists every case, so a new error or refusal cannot fall back until it is classified.
    public static func fallback(after error: ModelError) -> Fallback {
        switch error {
        case .offline, .server, .rateLimited, .invalidResponse, .responseTooLarge, .unavailable, .unsupportedLanguage,
             .notConfigured, .unauthorized, .overBudget, .contextTooLong:
            return .nextCandidate
        case .blocked(let refusal):
            switch refusal {
            case .hostNotInConfig, .insecureScheme, .keyNotForHost, .priceUnknown, .ledgerNotSaved:
                return .nextCandidate
            case .policyChanged, .featureNotAllowed, .backgroundNotAllowed, .setupNotForeground, .privateMaterial:
                return .stop
            }
        }
    }
}
