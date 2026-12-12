import Foundation
import Observation
import PendantAssistant
import PendantAssistantStore
import PendantConversations
import PendantModels
import PendantTranscripts

/// The morning recap and scheduled prompts on this iPhone (phase 4b-1, docs/keeper-ai-design.md §18): the engine
/// the Recaps screens draw (`RecapBook`; phase 4b-2's `RecapsViews.swift` and `RecapsSheets.swift`, §19), the charging
/// run's recap step, the catch-up when Keeper opens, and the removal of entry text as a Private mark is saved. The
/// opt-in alert and its tap routing are `KeeperRecapAlerts.swift`; this file holds no notification code. No copy or
/// share (#32 is off).
///
/// Schedules and history live in `Assistant Library/assistant.sqlite3` with Ask's history and the to-dos
/// (`AssistantStore`, schema version 3): backed up, never rebuilt. Entries are written with Apple's on-device model
/// through a router that holds the built-in, on-device adapter only (`ModelRegistry.builtInFactories`) and routes
/// feature `.suggestions` on device only, as Private material, so no recap request can leave the phone; else the
/// recap is extractive and a prompt says why no model answered.
struct KeeperRecaps: Sendable {
    let book: RecapBook

    /// Recaps over `transcripts` with Keeper's Private marks, at the phone's local time.
    static func make(privacy: KeeperPrivacy, transcripts: TranscriptStore) -> KeeperRecaps {
        KeeperRecaps(book: RecapBook(store: AssistantStore(support: privacy.library.support), index: KeeperPassageIndex(store: transcripts),
                                     marks: privacy.marks, calendar: .current))
    }

    /// Recaps with this run's Private marks and transcript store, or nil before Keeper has a support folder or any
    /// transcript library.
    static func open() throws -> KeeperRecaps? {
        guard let privacy = KeeperPrivacy.shared, let transcripts = try KeeperTranscripts.existingStore() else { return nil }
        return make(privacy: privacy, transcripts: transcripts)
    }

    /// Brings the privacy index up to date while a day is marked and the index is stale, through the refresh Today's
    /// day pages, the Reminders tab and its badge share (`KeeperAutomation.todayPrivacyRefresh`): Recaps' reads call it
    /// first (`RecapBook.history(refreshingIndex:)`, `lookUp(_:refreshingIndex:)`).
    static let refreshPrivacyIndex: @Sendable () async -> Void = { await KeeperAutomation.todayPrivacyRefresh.run() }

    /// Whether the store's file exists yet. A wake or an open with no file has no schedule: nothing creates it then.
    static func storeExists() -> Bool {
        guard let privacy = KeeperPrivacy.shared else { return false }
        return FileManager.default.fileExists(atPath: AssistantStore(support: privacy.library.support).url.path)
    }

    /// The on-device model entries are written with, or nil when the model list can't be read.
    static func model(library: AssistantLibrary, background: Bool) -> OnDeviceRecapModel? {
        guard let catalog = try? library.loadCatalog() else { return nil }
        let registry = ModelRegistry(catalog: catalog, factories: ModelRegistry.builtInFactories)
        return OnDeviceRecapModel(router: ModelRouter(registry: registry, state: RoutingState(policies: [.suggestions: .onDeviceOnly])),
                                  background: background)
    }

    // MARK: When the next run is due

    /// Each schedule's timing, without its title or prompt (`RecapTiming`), kept outside the store so a wake on a
    /// locked iPhone, which can't open the store, still queues the next run.
    private static let timingsKey = "keeper.recaps.timings.v1"

    static func mirroredTimings() -> [RecapTiming] {
        guard let data = UserDefaults.standard.data(forKey: timingsKey),
              let timings = try? JSONDecoder().decode([RecapTiming].self, from: data) else { return [] }
        return timings
    }

    static func mirror(_ timings: [RecapTiming]) {
        if let data = try? JSONEncoder().encode(timings) { UserDefaults.standard.set(data, forKey: timingsKey) }
    }

    /// Every schedule's timing: read from the store when it can be opened (and mirrored), else the mirror. No file:
    /// no schedule, and an empty mirror.
    static func currentTimings() async -> [RecapTiming] {
        guard let privacy = KeeperPrivacy.shared else { return mirroredTimings() }
        guard storeExists() else {
            mirror([])
            return []
        }
        do {
            let timings = try await AssistantStore(support: privacy.library.support).recapSchedules().map(\.timing)
            mirror(timings)
            return timings
        } catch {
            return mirroredTimings()
        }
    }

    // MARK: The charging run

    private static let retriesKey = "keeper.recaps.retries.v1"

    /// The charging run's recap step, after the to-dos, within the same deadline, never during a sync batch. It first
    /// queues the next run due (`queueNext`), whatever happens after. When to write and when to ask for another
    /// charging run is `RecapChargeRun`'s decision; it asks through Keeper's one charging request. Returns what it
    /// made, for the screens to read again; the alert reads what waits to be announced from the store.
    @MainActor
    static func chargeStep(engine: SyncEngine, store: TranscriptStore, deadline: Date, afterTranscription transcription: (any Error)?,
                           queueNext: @escaping @MainActor () async -> Void,
                           requestCharging: @escaping @MainActor () throws -> Void) async -> [RecapReady] {
        guard let privacy = KeeperPrivacy.shared, storeExists() else {
            await queueNext()
            return []
        }
        let marks = privacy.marks
        let recaps = AssistantStore(support: privacy.library.support)
        let onDevice = Self.model(library: privacy.library, background: true)
        let retries = ConversationRetries(count: { UserDefaults.standard.integer(forKey: Self.retriesKey) },
                                          setCount: { UserDefaults.standard.set($0, forKey: Self.retriesKey) })
        func generator(_ progress: ConversationProgress = ConversationProgress()) -> RecapGenerator {
            RecapGenerator(store: store, recaps: recaps, marks: marks, model: onDevice, calendar: .current, background: true,
                           progress: progress, isSyncBatchRunning: { await MainActor.run { engine.isBusy } })
        }
        var made: [RecapReady] = []
        await RecapChargeRun.perform(afterTranscription: transcription, deadline: deadline, store: store, retries: retries,
                                     queueNext: queueNext,
                                     recapsOutOfDate: { try await generator().needsWork() },
                                     run: { progress in
            let running = generator(progress)
            return try await withTranscriptionDeadline(deadline) { try await running.run(until: deadline, trigger: .wake) }
        }, ready: { made += $0 }, request: requestCharging)
        return made
    }

    /// Keeper came to the foreground: every run due in the catch-up window that is missing or out of date is written
    /// now, with the model asked as in the foreground, and never announced. Nil when nothing ran.
    @MainActor
    static func catchUp(engine: SyncEngine) async -> RecapRunResult? {
        guard let privacy = KeeperPrivacy.shared, storeExists(), let store = try? KeeperTranscripts.existingStore() else { return nil }
        let marks = privacy.marks
        if await marks.unavailable() != nil { await KeeperMedia.ensurePrivacyIndex() }
        let generator = RecapGenerator(store: store, recaps: AssistantStore(support: privacy.library.support), marks: marks,
                                       model: Self.model(library: privacy.library, background: false), calendar: .current,
                                       background: false, isSyncBatchRunning: { await MainActor.run { engine.isBusy } })
        return await RecapChargeRun.catchUp { try await generator.run(until: .distantFuture, trigger: .open) }
    }

    /// Right after the owner marks a day or a recording Private, removes from every history entry what it draws from
    /// a recording the marks now judge Private (`RecapPrivacy.removeTextNowPrivate`). Meanwhile `RecapBook` already
    /// hides it. Best effort, off the main actor: a failure is logged without text, and history keeps hiding it. The
    /// privacy index is refreshed first; marks that still cannot judge (a locked iPhone) remove every entry's text
    /// drawn from a recording. Nothing is created: without the store's file there is nothing to remove.
    nonisolated static func removeTextNowPrivate() {
        guard let privacy = KeeperPrivacy.shared else { return }
        let marks = privacy.marks
        let store = AssistantStore(support: privacy.library.support)
        Task.detached(priority: .utility) {
            guard FileManager.default.fileExists(atPath: store.url.path) else { return }
            if await marks.unavailable() != nil { await KeeperMedia.ensurePrivacyIndex() }
            do {
                try await RecapPrivacy.removeTextNowPrivate(from: store, marks: marks)
            } catch {
                AILog.notice(.recaps, "recaps could not drop Private text", .error(AILog.ErrorKind(error)))
            }
            await KeeperRecapsService.shared.changed([])
        }
    }
}

/// Recaps and scheduled prompts for this app run: the schedules the Recaps screens edit, the history they read,
/// what the latest wake or catch-up made, and the queueing of the next run's charging request.
@MainActor
@Observable
final class KeeperRecapsService {
    static let shared = KeeperRecapsService()

    private(set) var recaps: KeeperRecaps?
    /// Why recaps aren't open; nil while they are, or before anything asked for them.
    private(set) var problem: String?
    /// Moves after a schedule or entry changes here, in a charging run or a catch-up, so screens read again.
    private(set) var revision = 0
    /// The entries the latest charging wake or catch-up added or updated: IDs and counts only, never text. The alert
    /// does not read these: it reads what waits to be announced from the store (`RecapBook.alertCandidates`), so an
    /// entry is announced once whichever wake wrote it.
    private(set) var lastReady: [RecapReady] = []
    /// Submits the charging request for `earliest` without pushing back a request already queued
    /// (`IPhoneAutomation.submitRecapChargingRequest`). Set once at launch.
    @ObservationIgnored var queueCharging: (@MainActor (Date) async -> Void)?
    @ObservationIgnored private var opening: Task<KeeperRecaps?, Never>?
    @ObservationIgnored private var catchingUp = false

    private init() {}

    /// Recaps, opened off the main actor the first time. Nil before Keeper has a transcript library.
    func open() async -> KeeperRecaps? {
        if let recaps { return recaps }
        if let opening { return await opening.value }
        let started = Task<KeeperRecaps?, Never> {
            let result = await Task.detached(priority: .userInitiated) { () -> Result<KeeperRecaps?, any Error> in
                do { return .success(try KeeperRecaps.open()) } catch { return .failure(error) }
            }.value
            opening = nil
            switch result {
            case .success(let opened?):
                recaps = opened
                problem = nil
                return opened
            case .success(nil):
                problem = RecapWording.noLibrary
                return nil
            case .failure:
                problem = RecapWording.couldNotOpen
                return nil
            }
        }
        opening = started
        return await started.value
    }

    /// A run or a removal finished: screens read again, and `ready` (when any) becomes `lastReady`.
    func changed(_ ready: [RecapReady]) {
        if !ready.isEmpty { lastReady = ready }
        revision += 1
    }

    /// Queues the charging request for the next run due, if any. Called whenever schedules change, at the start of
    /// every charging wake, and after a catch-up. iOS decides when it runs; the request only says not before.
    func queueNextRun() async {
        let timings = await KeeperRecaps.currentTimings()
        guard let next = RecapTimes.nextDue(timings, after: Date(), calendar: .current) else { return }
        await queueCharging?(next)
    }

    /// Catches up every missed or out-of-date run, once at a time, never announced; then queues the next run.
    func catchUp(engine: SyncEngine) async {
        guard !catchingUp else { return }
        catchingUp = true
        defer { catchingUp = false }
        if let result = await KeeperRecaps.catchUp(engine: engine), !result.ready.isEmpty { changed(result.ready) }
        await queueNextRun()
    }

    // MARK: Schedules (each queues the next run)

    private func book() async throws -> RecapBook {
        guard let recaps = await open() else { throw RecapNotFound(id: "library") }
        return recaps.book
    }

    private func saved<T>(_ change: (RecapBook) async throws -> T) async throws -> T {
        let value = try await change(try await book())
        KeeperRecaps.mirror((try? await book().timings()) ?? KeeperRecaps.mirroredTimings())
        revision += 1
        await queueNextRun()
        return value
    }

    @discardableResult
    func addRecap(hour: Int = 7, minute: Int = 0, weekdays: Set<Int> = RecapScheduleRules.everyDay) async throws -> RecapSchedule {
        try await saved { try await $0.addRecap(hour: hour, minute: minute, weekdays: weekdays) }
    }

    @discardableResult
    func addPrompt(title: String, prompt: String, hour: Int, minute: Int, weekdays: Set<Int> = RecapScheduleRules.everyDay,
                   coverage: RecapCoverage = .sameDay) async throws -> RecapSchedule {
        try await saved { try await $0.addPrompt(title: title, prompt: prompt, hour: hour, minute: minute, weekdays: weekdays, coverage: coverage) }
    }

    @discardableResult
    func update(_ schedule: RecapSchedule) async throws -> RecapSchedule {
        try await saved { try await $0.update(schedule) }
    }

    func setEnabled(_ id: String, _ enabled: Bool) async throws {
        try await saved { try await $0.setEnabled(id, enabled) }
    }

    func deleteSchedule(_ id: String) async throws {
        try await saved { try await $0.deleteSchedule(id) }
    }
}
