import Foundation
import PendantAssistant
import PendantAssistantStore
import PendantModels
import PendantTranscripts

/// Ask on this iPhone (phase 3b-1, docs/keeper-ai-design.md §2.3, §14): the engine over the transcript
/// library's passage index (`KeeperPassageIndex`), Keeper's Private marks (`KeeperPrivacy`), Apple's
/// on-device model and the Ask history (`Assistant Library/assistant.sqlite3`). No screen yet: phase 3b-2
/// adds them.
///
/// The model registry holds the built-in, on-device adapter only (`ModelRegistry.builtInFactories`), never
/// `AIServices.registry()` and its network adapters, and the engine routes every Ask request as Private,
/// so no Ask request can leave the phone. Gate 3c (`KeeperFeatures.cloudAsk`) is off. Ask has no copy or
/// share (#32 is off).
///
/// Phase 6a-4 (§23): Ask also reads the imported Limitless history, through `KeeperHistoryAskSource` only (the history's
/// one lazy store, text only, on device). With no transcript library yet but a history on this iPhone, Ask opens over an
/// empty passage index and answers from the history alone.
struct KeeperAsk: Sendable {
    let engine: AskEngine
    let stars: AskStars
    let history: AssistantStore

    /// Ask over `transcripts` with Keeper's Private marks, or over the imported history alone when `transcripts` is nil.
    static func make(privacy: KeeperPrivacy, transcripts: TranscriptStore?) throws -> KeeperAsk {
        let library = privacy.library
        // On device only: the built-in adapters, whatever the build's network flag.
        let registry = ModelRegistry(catalog: try library.loadCatalog(), factories: ModelRegistry.builtInFactories)
        let router = ModelRouter(registry: registry, state: RoutingState(policies: [.ask: .onDeviceOnly]))
        let index: any PassageIndexReading
        var phrases: (any PhraseSearching)?
        if let transcripts {
            index = KeeperPassageIndex(store: transcripts)
            phrases = KeeperPhraseSearch(store: transcripts)
        } else {
            // The transcript store names days in the iPhone's zone when it opens; so does this.
            index = EmptyPassageIndex(zone: .current)
        }
        let history = AssistantStore(support: library.support)
        let engine = AskEngine(retriever: PassageRetriever(index: index, marks: privacy.marks),
                               model: OnDeviceAskModel(router: router), history: history,
                               phrases: phrases, importedHistory: KeeperHistoryAskSource())
        return KeeperAsk(engine: engine, stars: AskStars(history: history, index: index, marks: privacy.marks), history: history)
    }

    /// Ask with this run's Private marks and transcript store, or nil before Keeper has a support folder, or before it
    /// has either a transcript library or an imported history.
    static func open() throws -> KeeperAsk? {
        guard let privacy = KeeperPrivacy.shared else { return nil }
        if let transcripts = try KeeperTranscripts.existingStore() {
            return try make(privacy: privacy, transcripts: transcripts)
        }
        guard KeeperHistoryAskSource.isPresent() else { return nil }
        return try make(privacy: privacy, transcripts: nil)
    }

    /// The most passages one recording's star list reads (phase 3b-2).
    static let starrablePassages = 10_000

    /// A recording's passages as the passage index holds them, so the recording view can star one (phase 3b-2).
    /// A star keeps the passage's position and hash, never its text (`AskStars`).
    func passages(ofRecording id: String) async throws -> [IndexedPassage] {
        try await stars.index.passages(ofRecording: id, ordinals: 0...(Self.starrablePassages - 1)).passages
    }
}

/// Phrase search over the transcript library (`TranscriptStore.search`), for words only an older index
/// holds. The engine runs each hit through the shared source check; nothing here decides what is shown.
struct KeeperPhraseSearch: PhraseSearching {
    let store: TranscriptStore

    func phrase(_ text: String, limit: Int) async throws -> [PhraseHit] {
        try await store.search(text, limit: limit).map {
            PhraseHit(recordingID: $0.recordingID, offset: $0.offsetSeconds, snippet: $0.snippet)
        }
    }

    func hasIndexOnlyRecordings() async throws -> Bool {
        try await store.hasCarriedOverRecordings()
    }
}
