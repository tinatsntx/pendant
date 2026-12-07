import Foundation
import PendantAssistant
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
    static let shared: AIServices? = (try? SyncJournalStore.defaultDirectory()).map {
        AIServices(library: AssistantLibrary(support: $0, privacyEpoch: .shared))
    }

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
    /// The owner's Private marks, read from Assistant Library on every check (§4.3).
    let marks: StoredPrivacyMarks
    /// Private marks tapped but not yet written. Every privacy check counts them (§4.3).
    let pendingMarks: PendingPrivateMarks
    /// Each archive page's wall-clock span from the newest finished scan, current only until the archive
    /// changes. Day marks are judged by it; while it is not current, exports are refused (§4.3).
    let archiveIndex: ArchivePageIndex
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
        // The owner's Private marks (phase 2b), read as they stand at each check, with marks still being
        // written (`PendingPrivateMarks`). A transcript is Private when its own source audio (archive
        // positions) overlaps a marked recording's audio, or when its pages' wall-clock span, from the
        // current archive index, overlaps a marked day's stored interval. No time zone is read. The gate is bound to the persisted settings revision, the same one model lists are
        // stamped with (`StoredPrivacyMarks.settingsRevision`); only hand-off text also moves with
        // marks still being written (`handoffRevision`).
        // One privacy epoch for every writer and every last check (`PrivacyEpoch.shared`): the marks
        // file (Assistant Library), the holds, the accepted scan, the archive's commits and lock changes
        // (`KeeperArchive.observePrivacyChanges`) and transcript saves (`KeeperTranscripts.store`).
        KeeperArchive.observePrivacyChanges { PrivacyEpoch.shared.advance() }
        let pending = PendingPrivateMarks(epoch: .shared)
        pendingMarks = pending
        // Stale the moment the archive commits a page, before any screen hears of it.
        let archive = ArchivePageIndex(archiveGeneration: { KeeperArchive.privacyGeneration }, epoch: .shared)
        archiveIndex = archive
        marks = StoredPrivacyMarks(library: library, transcripts: KeeperTranscriptSources(), archive: archive, pending: pending,
                                   epoch: .shared)
        // With transcript export off, every recording counts as Private for requests leaving the
        // iPhone, as before phase 2b (`KeeperFeatures.outboundGate`).
        gate = KeeperFeatures.outboundGate(marks: marks, policies: { library.loadFeatureSettings().policies })
        #if KEEPER_AI_NETWORK
        environment = TransportEnvironment(
            credentials: self.credentials, ledger: ledger, activity: activity, gate: gate,
            budget: { provider in
                // A model list that cannot be read, or a display-only catalog standing in for an owner's
                // layer that could not be read, allows no paid spending at all.
                guard let catalog = try? library.loadCatalog(), !catalog.isDisplayOnly,
                      let spec = catalog.provider(provider) else { return (0, false) }
                return (catalog.budget(for: spec), false)
            },
            inForeground: Self.appInForeground)
        #endif
    }

    /// Builds hand-off and Shortcuts text through the shared source check, bound to the settings
    /// revision so text composed before a mark change is composed again before it is sent.
    var composer: HandoffComposer {
        // The revision also moves when a Private mark is tapped, before its write lands, so text
        // composed before the tap is stale at once.
        HandoffComposer(keeperMarks: marks, versions: KeeperTranscriptVersions())
    }

    /// The registry with every adapter this build has. Its providers are bound to the settings revision
    /// their model list was read under, so a request through one after the list or the switches have
    /// changed is refused with `policyChanged` instead of using a model that may be gone (issue 22).
    func registry() throws -> ModelRegistry {
        let catalog = try library.loadCatalog()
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

    /// A provider's key is readable after the first unlock only while the router could use that
    /// provider for a background request: a feature allows background use and the provider's locality,
    /// and no earlier entry on its route is closer to the phone. Otherwise only while the iPhone is
    /// unlocked (§4.4). A provider this build has no adapter for is never widened, nor are other
    /// providers' keys.
    func keyAccessibility(for spec: ProviderSpec, registry: ModelRegistry, policies: [Feature: FeaturePolicy]) -> KeyAccessibility {
        registry.keyAccessibility(for: spec.id, policies: policies)
    }

    /// Gives every stored key the class it needs now, widening and narrowing both
    /// (`CredentialStore.reconcileAccessibility`). Every key in the Keychain is narrowed unless a
    /// background-enabled feature can reach its provider at the origin it was saved for, so keys of
    /// removed providers and keys left behind by an origin change are narrowed too. Each key is
    /// changed in place, so a Keychain failure keeps it as it was; the first failure is rethrown after
    /// the other keys are done.
    func updateKeyAccessibility(registry: ModelRegistry, policies: [Feature: FeaturePolicy]) throws {
        try credentials.reconcileAccessibility(registry: registry, policies: policies)
    }

    #if KEEPER_AI_NETWORK
    /// The live scene state, read on the main actor as the last step before every attempt and retry
    /// starts (§4.3): anything but the background counts as the foreground.
    @MainActor static func appInForeground() -> Bool {
        #if canImport(UIKit)
        UIApplication.shared.applicationState != .background
        #else
        true
        #endif
    }

    var setup: ProviderSetup { ProviderSetup(environment: environment) }
    static var testPromptText: String { ProviderSetup.testPromptText }
    #endif
}
