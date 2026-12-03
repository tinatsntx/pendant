import Foundation
import PendantModels
#if KEEPER_AI_NETWORK
import PendantModelsTransport
#if canImport(UIKit)
import UIKit
#endif
#endif

/// Keeper's AI plumbing, one per app run (docs/keeper-ai-design.md §4): keys in the iPhone Keychain,
/// the usage ledger and activity log under Assistant Library, and the outbound gate. With
/// `KEEPER_AI_NETWORK` it also holds the network adapters; without it Keeper has Apple's on-device
/// model only and links no networking at all.
final class AIServices: Sendable {
    /// Nil when the support folder cannot be found.
    static let shared: AIServices? = (try? SyncJournalStore.defaultDirectory()).map { AIServices(library: AssistantLibrary(support: $0)) }

    #if KEEPER_AI_NETWORK
    static let networkEnabled = true
    #else
    static let networkEnabled = false
    #endif

    let library: AssistantLibrary
    let credentials: any CredentialStore
    let ledger: UsageLedger
    let activity: ActivityLog
    let gate: OutboundGate
    #if KEEPER_AI_NETWORK
    let environment: TransportEnvironment
    #endif

    init(library: AssistantLibrary, credentials: (any CredentialStore)? = nil) {
        self.library = library
        #if canImport(Security)
        self.credentials = credentials ?? KeychainCredentialStore.app()
        #else
        self.credentials = credentials ?? InMemoryCredentialStore()
        #endif
        ledger = UsageLedger(storage: library)
        activity = ActivityLog(storage: library)
        // Private marks arrive in phase 2b. Until then every recording counts as Private, so no
        // recording text can leave the phone; no 1b feature sends any (§4.3).
        gate = OutboundGate(policies: { library.loadFeatureSettings().policies }, marks: EveryRecordingPrivate())
        #if KEEPER_AI_NETWORK
        environment = TransportEnvironment(
            credentials: self.credentials, ledger: ledger, activity: activity, gate: gate,
            budget: { provider in
                // A model list that cannot be read allows no paid spending at all.
                guard let catalog = try? library.loadCatalog(), let spec = catalog.provider(provider) else { return (0, false) }
                return (catalog.budget(for: spec), false)
            },
            inForeground: Self.appInForeground)
        #endif
    }

    /// The registry with every adapter this build has.
    func registry() throws -> ModelRegistry {
        let catalog = try library.loadCatalog(discovered: library.loadDiscoveredModels())
        var factories = ModelRegistry.builtInFactories
        #if KEEPER_AI_NETWORK
        factories.merge(NetworkAdapters.factories(environment)) { _, network in network }
        #endif
        return ModelRegistry(catalog: catalog, factories: factories)
    }

    /// What the router needs besides the switches: saved keys and this month's spending, open
    /// reservations included.
    func routingState(catalog: ModelCatalog, policies: [Feature: FeaturePolicy]) async -> RoutingState {
        RoutingState(policies: policies, savedCredentials: credentials.providersWithKeys(catalog.providers),
                     monthlySpendUSD: await ledger.monthlySpend())
    }

    /// A provider's key is readable after the first unlock only while a feature that allows background
    /// use routes to that provider at a locality it allows; otherwise only while the iPhone is
    /// unlocked (§4.4). Other providers' keys are never widened.
    func keyAccessibility(for spec: ProviderSpec, catalog: ModelCatalog, policies: [Feature: FeaturePolicy]) -> KeyAccessibility {
        catalog.keyAccessibility(for: spec.id, policies: policies)
    }

    /// Gives every saved key the class its provider needs now, widening and narrowing both. Each key
    /// is changed in place, so a Keychain failure keeps it as it was; the first failure is rethrown
    /// after the other providers are done.
    func updateKeyAccessibility(catalog: ModelCatalog, policies: [Feature: FeaturePolicy]) throws {
        var firstError: Error?
        for spec in catalog.providers where spec.requiresCredential {
            guard let origin = spec.keyOrigin else { continue }
            do {
                try credentials.changeAccessibility(provider: spec.id, origin: origin,
                                                    to: keyAccessibility(for: spec, catalog: catalog, policies: policies))
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if let firstError { throw firstError }
    }

    #if KEEPER_AI_NETWORK
    /// The live scene state, read before every attempt and retry (§4.3): anything but the
    /// background counts as the foreground.
    @Sendable static func appInForeground() async -> Bool {
        #if canImport(UIKit)
        await MainActor.run { UIApplication.shared.applicationState != .background }
        #else
        true
        #endif
    }

    var setup: ProviderSetup { ProviderSetup(environment: environment) }
    static var testPromptText: String { ProviderSetup.testPromptText }
    #endif
}
