import Foundation
import PendantAssistant
import PendantModels
#if KEEPER_AI_NETWORK
import PendantModelsTransport
#if canImport(UIKit)
import UIKit
#endif
#endif

/// The Private-marks plumbing, one per app run (docs/keeper-ai-design.md §11). Making it reads no file,
/// so launch can wire the privacy epoch before any archive commit or transcript save without reading
/// an AI file (round 20): the marks are read at each check, never here.
final class KeeperPrivacy: Sendable {
    /// Nil when the support folder cannot be found.
    static let shared: KeeperPrivacy? = (try? SyncJournalStore.defaultDirectory()).map {
        KeeperPrivacy(library: AssistantLibrary(support: $0, privacyEpoch: .shared))
    }

    let library: AssistantLibrary
    /// The owner's Private marks, read from Assistant Library on every check (§4.3).
    let marks: StoredPrivacyMarks
    /// Same marks, holds, clock and epoch. Only the evidence required for a transcript differs.
    let exportMarks: StoredPrivacyMarks
    /// Private marks tapped but not yet written. Every privacy check counts them (§4.3).
    let pendingMarks: PendingPrivateMarks
    /// Each archive page's wall-clock span from the newest accepted scan, current only until the archive
    /// changes. Day marks are judged by it; while it is not current, exports are refused (§4.3). It only
    /// judges privacy: no list, Transcribe or scheduling ever uses a scan other than its own.
    let archiveIndex: ArchivePageIndex

    init(library: AssistantLibrary) {
        self.library = library
        // A transcript is Private when its own source audio (archive positions) overlaps a marked
        // recording's audio, or when its pages' wall-clock span, from the current archive index, overlaps
        // a marked day's stored interval. No time zone is read.
        // One privacy epoch for every writer and every last check (`PrivacyEpoch.shared`): the marks
        // file (Assistant Library), the holds, the accepted scan, the archive's commits and lock changes
        // (`KeeperArchive.observePrivacyChanges`) and transcript saves (`KeeperTranscripts.store`).
        KeeperArchive.observePrivacyChanges { PrivacyEpoch.shared.advance() }
        let pending = PendingPrivateMarks(epoch: .shared)
        pendingMarks = pending
        // Stale the moment the archive commits a page, before any screen hears of it.
        let archive = ArchivePageIndex(archiveGeneration: { KeeperArchive.privacyGeneration }, epoch: .shared,
                                       requiresTrustedDates: true)
        archiveIndex = archive
        marks = StoredPrivacyMarks(library: library, transcripts: KeeperTranscriptSources(use: .onDevice),
                                   archive: archive, pending: pending, epoch: .shared)
        exportMarks = StoredPrivacyMarks(library: library, transcripts: KeeperTranscriptSources(use: .export),
                                         archive: archive, pending: pending, epoch: .shared)
    }

    /// Takes a reading of the iPhone's clocks for a running pause (`PendingPrivateMarks.note`): at launch, on each return to
    /// the foreground, when the clock is changed and right before Keeper sets the Pendant's clock. It returns at once and
    /// can't fail. What it changed counts from here on, and is saved behind it. A write that fails, as on a locked iPhone,
    /// is made again at the next reading.
    func readClock() {
        let changed = pendingMarks.note(.now())
        Task.detached(priority: .utility) { [library, pendingMarks] in
            let saved = (try? library.savePauseClock(pendingMarks.readings)) ?? false
            if changed || saved { await KeeperAIState.shared.pauseClockChanged() }
        }
    }

    /// Builds hand-off and Shortcuts text through the shared source check, bound to the settings
    /// revision so text composed before a mark change is composed again before it is sent.
    var composer: HandoffComposer {
        // The revision also moves when a Private mark is tapped, before its write lands, so text
        // composed before the tap is stale at once.
        HandoffComposer(keeperMarks: exportMarks, versions: KeeperTranscriptVersions())
    }
}

/// Keeper's AI plumbing, one per app run (docs/keeper-ai-design.md §4): keys in the iPhone Keychain,
/// the usage ledger and activity log under Assistant Library, and the outbound gate. With
/// `KEEPER_AI_NETWORK` it also holds the network adapters; without it Keeper has Apple's on-device
/// model only and links no networking at all.
///
/// Made the first time an AI feature needs it (AI settings, Ask), never at launch: making it reads the
/// usage ledger and the activity log, and AI files must never delay sync or Bluetooth restoration
/// (round 20). The Private marks are `KeeperPrivacy`, which launch makes instead.
final class AIServices: Sendable {
    /// Nil when the support folder cannot be found.
    static let shared: AIServices? = KeeperPrivacy.shared.map { AIServices(privacy: $0) }

    #if KEEPER_AI_NETWORK
    static let networkEnabled = true
    #else
    static let networkEnabled = false
    #endif

    let privacy: KeeperPrivacy
    var library: AssistantLibrary { privacy.library }
    var marks: StoredPrivacyMarks { privacy.marks }
    let credentials: any CredentialStore
    let ledger: UsageLedger
    let activity: ActivityLog
    let gate: OutboundGate
    #if KEEPER_AI_NETWORK
    let environment: TransportEnvironment
    #endif

    init(privacy: KeeperPrivacy, credentials: (any CredentialStore)? = nil) {
        self.privacy = privacy
        let library = privacy.library
        #if canImport(Security)
        self.credentials = credentials ?? KeychainCredentialStore.app()
        #else
        self.credentials = credentials ?? InMemoryCredentialStore()
        #endif
        ledger = UsageLedger(storage: library)
        activity = ActivityLog(storage: library)
        // The gate is bound to the persisted settings revision, the same one model lists are stamped
        // with (`StoredPrivacyMarks.settingsRevision`). With transcript export off, every recording
        // counts as Private for requests leaving the iPhone, as before phase 2b
        // (`KeeperFeatures.outboundGate`).
        gate = KeeperFeatures.outboundGate(marks: privacy.exportMarks, policies: { library.loadFeatureSettings().policies })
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

    /// Hand-off and Shortcuts text (`KeeperPrivacy.composer`).
    var composer: HandoffComposer { privacy.composer }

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
