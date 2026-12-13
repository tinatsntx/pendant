import Foundation
import PendantAssistant
import PendantAssistantStore
import PendantConversations
import PendantModels
import PendantTranscripts

/// To-dos on this iPhone (phase 4a-1, docs/keeper-ai-design.md §16): the engine phase 4a-2's Reminders tab
/// draws (`TodoBook`), the charging run's to-do step, and the removal of undecided suggestions as a Private
/// mark is saved. No screen and no notification yet. No copy or share (#32 is off).
///
/// The to-dos live in `Assistant Library/assistant.sqlite3` with Ask's history (`AssistantStore`, schema
/// version 2): the owner's decisions are backed up and never rebuilt. They are pulled with Apple's on-device
/// model through a router that holds the built-in, on-device adapter only (`ModelRegistry.builtInFactories`)
/// and routes feature `.reminders` on device only, as Private material, so no to-do request can leave the
/// phone; else with the extractive engine.
struct KeeperTodos: Sendable {
    let book: TodoBook

    /// The to-dos over `transcripts` with Keeper's Private marks.
    static func make(privacy: KeeperPrivacy, transcripts: TranscriptStore) async -> KeeperTodos {
        let book = TodoBook(store: AssistantStore(support: privacy.library.support), index: KeeperPassageIndex(store: transcripts),
                            marks: privacy.marks, timeZone: await transcripts.timeZone)
        return KeeperTodos(book: book)
    }

    /// The to-dos with this run's Private marks and transcript store, or nil before Keeper has a support folder or
    /// any transcript library.
    static func open() async throws -> KeeperTodos? {
        guard let privacy = KeeperPrivacy.shared, let transcripts = try KeeperTranscripts.existingStore() else { return nil }
        return await make(privacy: privacy, transcripts: transcripts)
    }

    /// Whether the store's file exists yet. Phase 4a-2's tab badge reads the to-dos only when it does, so drawing the
    /// tab bar never creates the file.
    static func storeExists() -> Bool {
        guard let privacy = KeeperPrivacy.shared else { return false }
        return FileManager.default.fileExists(atPath: AssistantStore(support: privacy.library.support).url.path)
    }

    /// Brings the privacy index up to date before the Reminders tab, its badge or a detail sheet reads while a day is
    /// marked (phase 4a-2, Gemini's review of PR #63, GM2), through the one refresh Today's day pages share, so they
    /// never scan side by side. `TodoBook.remindersSnapshot(refreshingIndex:)` calls it only while the marks can't
    /// judge.
    static let refreshPrivacyIndex: @Sendable () async -> Void = { await KeeperAutomation.todayPrivacyRefresh.run() }

    /// The on-device model to-dos are pulled with, or nil when the model list can't be read (the extractive
    /// engine pulls them then).
    static func model(library: AssistantLibrary) -> OnDeviceTodoModel? {
        guard let catalog = try? library.loadCatalog() else { return nil }
        let registry = ModelRegistry(catalog: catalog, factories: ModelRegistry.builtInFactories)
        return OnDeviceTodoModel(router: ModelRouter(registry: registry, state: RoutingState(policies: [.reminders: .onDeviceOnly])))
    }

    private static let retriesKey = "keeper.todos.retries.v1"

    @MainActor
    static func recentGenerator(privacy: KeeperPrivacy, store: TranscriptStore, engine: SyncEngine) -> TodoGenerator {
        TodoGenerator(store: store, todos: AssistantStore(support: privacy.library.support), marks: privacy.marks,
                      model: model(library: privacy.library),
                      isSyncBatchRunning: { await MainActor.run { engine.isBusy } })
    }

    /// The charging run's to-do step, after the conversation cards, within the same deadline, never during a sync
    /// batch. When to start and when to ask for another charging run is `TodoChargeRun`'s decision; it asks through
    /// Keeper's one charging request.
    @MainActor
    static func chargeStep(engine: SyncEngine, store: TranscriptStore, deadline: Date, afterTranscription transcription: (any Error)?,
                           requestCharging: @escaping @MainActor () throws -> Void) async {
        guard let privacy = KeeperPrivacy.shared else { return }
        let marks = privacy.marks
        let todos = AssistantStore(support: privacy.library.support)
        let onDevice = Self.model(library: privacy.library)
        let retries = ConversationRetries(count: { UserDefaults.standard.integer(forKey: Self.retriesKey) },
                                          setCount: { UserDefaults.standard.set($0, forKey: Self.retriesKey) })
        func generator(_ progress: ConversationProgress = ConversationProgress()) -> TodoGenerator {
            TodoGenerator(store: store, todos: todos, marks: marks, model: onDevice, progress: progress,
                          isSyncBatchRunning: { await MainActor.run { engine.isBusy } })
        }
        await TodoChargeRun.perform(afterTranscription: transcription, deadline: deadline, store: store, retries: retries,
                                    todosOutOfDate: { try await generator().needsWork() },
                                    run: { progress in
            let running = generator(progress)
            return try await withTranscriptionDeadline(deadline) { try await running.run(until: deadline) }
        }, request: requestCharging)
    }

    /// Right after the owner marks a day or a recording Private, removes every undecided to-do suggestion drawn
    /// from a recording the marks now judge Private (`TodoPrivacy.removeSuggestionsNowPrivate`), as the cards'
    /// removal does. The owner's accepted, edited and done to-dos stay; their sources show their time only.
    /// Best effort, off the main actor: a failure is logged without text, and the next charging run, which pulls
    /// only allowed passages, removes them instead. The privacy index is refreshed first; marks that still cannot
    /// judge (a locked iPhone) remove every undecided suggestion. Nothing is created: without the store's file
    /// there is nothing to remove.
    nonisolated static func removeSuggestionsNowPrivate() {
        guard let privacy = KeeperPrivacy.shared else { return }
        let marks = privacy.marks
        let store = AssistantStore(support: privacy.library.support)
        Task.detached(priority: .utility) {
            guard FileManager.default.fileExists(atPath: store.url.path) else { return }
            if await marks.unavailable() != nil { await KeeperMedia.ensurePrivacyIndex() }
            do {
                try await TodoPrivacy.removeSuggestionsNowPrivate(from: store, marks: marks)
            } catch {
                AILog.notice(.todos, "to-dos could not drop Private suggestions", .error(AILog.ErrorKind(error)))
            }
        }
    }
}
