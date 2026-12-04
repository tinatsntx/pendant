import Foundation

/// Makes a provider for one config entry. Each wire format is one adapter, chosen by `kind`.
public typealias ProviderFactory = @Sendable (ProviderSpec) -> any ModelProvider

/// The providers in a catalog, each paired with an adapter when this build has one for its kind.
public struct ModelRegistry: Sendable {
    public struct Entry: Sendable, Identifiable {
        public var spec: ProviderSpec
        public var provider: (any ModelProvider)?

        public var id: String { spec.id }
        public var hasAdapter: Bool { provider != nil }
    }

    public let catalog: ModelCatalog
    public let entries: [Entry]

    public init(catalog: ModelCatalog, factories: [String: ProviderFactory] = ModelRegistry.builtInFactories) {
        self.catalog = catalog
        entries = catalog.providers.map { Entry(spec: $0, provider: factories[$0.kind]?($0)) }
    }

    /// The on-device adapters. The network adapters live in `PendantModelsTransport`, which the app
    /// merges in with `NetworkAdapters.factories` when it is built with `KEEPER_AI_NETWORK`.
    public static var builtInFactories: [String: ProviderFactory] {
        [ProviderKind.appleFoundationModels: { AppleOnDeviceProvider(spec: $0) }]
    }

    public func entry(_ providerID: String) -> Entry? { entries.first { $0.spec.id == providerID } }

    public func provider(_ providerID: String) -> (any ModelProvider)? { entry(providerID)?.provider }

    /// Every model in config, in config order, for pickers.
    public var models: [ModelDescriptor] {
        entries.flatMap { entry in entry.spec.models.map { $0.descriptor(provider: entry.spec.id) } }
    }
}
