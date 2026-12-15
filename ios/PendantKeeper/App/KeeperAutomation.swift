@preconcurrency import BackgroundTasks
import Foundation
import Observation
import PendantConversations
import PendantModels
import PendantTranscripts
import PendantTranscriptsUI
import UIKit
@preconcurrency import UserNotifications

@MainActor
@Observable
final class KeeperAutomation {
    private(set) var media: KeeperMedia?
    private(set) var problem: String?
    private var archive: KeeperArchive?
    private var auto: KeeperAutoTranscription?
    private var scheduling: Task<Void, Never>?
    private let requestCharging: @MainActor (_ earliest: Date?) throws -> Void
    var requestRecent: (@MainActor (Date?) throws -> Void)?
    private var recentJob: Task<Void, Never>?
    private var recentGeneration: UInt64 = 0
    private var processingRecent = false
    private var recentRequested = false

    func queueRecentWake() { submitRecent(earliest: nil) }

    private func submitRecent(earliest: Date?) {
        guard let requestRecent else { return }
        do { try requestRecent(earliest); backgroundUnavailable = false }
        catch { backgroundUnavailable = true }
    }

    init(requestCharging: @escaping @MainActor (_ earliest: Date?) throws -> Void) {
        self.requestCharging = requestCharging
    }

    private func coordinator(for library: KeeperArchive) throws -> KeeperAutoTranscription {
        if archive !== library {
            scheduling?.cancel()
            stopRecentWork()
            archive = library
            media = nil
            auto = nil
            problem = nil
        }
        if let auto { return auto }
        let shared: KeeperMedia
        if let media { shared = media }
        else {
            shared = try KeeperMedia(library: library)
            media = shared
        }
        let coordinator = try KeeperAutoTranscription(media: shared, requestCharging: requestCharging)
        auto = coordinator
        return coordinator
    }

    func schedule(in library: KeeperArchive) {
        scheduling?.cancel()
        do {
            let auto = try coordinator(for: library)
            scheduling = Task {
                do {
                    let ready = try await auto.scheduleIfNeeded()
                    try Task.checkCancellation()
                    problem = nil
                    if ready, !processingRecent { queueRecentWake() }
                } catch {
                    if !Task.isCancelled { problem = error.localizedDescription }
                }
            }
        } catch { problem = error.localizedDescription }
    }

    func manualTranscriptSaved() {
        if let archive { schedule(in: archive) }
        if recentJob == nil { retryRecent() }
    }

    private(set) var recentStatus: String?
    private(set) var recentRetry = 0
    private(set) var recentRunning = false
    private(set) var backgroundUnavailable = false
    private(set) var notesRevision = 0

    func retryRecent() { recentRetry &+= 1 }

    func stopRecentWork() {
        recentGeneration &+= 1
        recentRequested = false
        recentJob?.cancel()
        recentJob = nil
        recentRunning = false
        recentStatus = nil
    }

    /// Start immediately once sync is idle. UIKit gives the in-flight pass a short window to
    /// finish after switching apps. Expiration leaves unsaved work in the durable speech queue.
    func updateRecentWork(engine: SyncEngine, allowed: Bool) {
        guard allowed, KeeperMedia.isUnlocked else { stopRecentWork(); return }
        guard let auto else { return }
        // An archive notification or a manual retry must not restart a clip
        // already being recognized. Coalesce changes into one fresh scan.
        if recentJob != nil || processingRecent {
            recentRequested = true
            return
        }
        recentRequested = false
        recentGeneration &+= 1
        let generation = recentGeneration
        let background = IPhoneBackgroundTask(name: "Finish recent conversations")
        background.begin(expiration: { [weak self] in
            guard let self, self.recentGeneration == generation else { return }
            self.retryBlockedWake(engine)
            self.stopRecentWork()
        })
        recentJob = Task {
            defer { background.end() }
            defer {
                if generation == recentGeneration {
                    recentJob = nil
                    recentRunning = false
                    recentRequested = false
                }
            }
            guard !Task.isCancelled else { return }
            do {
                var retried = false
                while canReadRecent(engine) {
                    try Task.checkCancellation()
                    let pass = try await processRecent(auto, engine: engine, deadline: .now + 4 * 60, expiration: nil)
                    try Task.checkCancellation()
                    let active = UIApplication.shared.applicationState == .active
                    guard (active && recentRequested) || pass.continueNow(active: active, retried: retried) else {
                        if recentRequested { queueRecentWake() }
                        break
                    }
                    recentRequested = false
                    retried = !pass.progressed
                    await Task.yield()
                }
            } catch {
                if !Task.isCancelled {
                    recentStatus = "Transcription paused. Keeper will try again on the next check."
                }
            }
        }
    }

    private func canReadRecent(_ engine: SyncEngine) -> Bool {
        KeeperMedia.isUnlocked && engine.linkReadsAllowed && !engine.archiveOpening &&
            !engine.exporting && !engine.diskFull && !engine.recoveryNeeded
    }

    private func recentWake(_ engine: SyncEngine, occupied: Bool) -> RecentWake {
        RecentWake.decision(fault: engine.diskFull || engine.journalProblem != nil ||
                                (engine.recoveryNeeded && !engine.isBusy),
                            unlocked: KeeperMedia.isUnlocked,
                            busy: occupied || !engine.linkReadsAllowed || engine.exporting)
    }

    func retryBlockedWake(_ engine: SyncEngine) {
        guard recentWake(engine, occupied: false) != .pause else { return }
        submitRecent(earliest: Date().addingTimeInterval(RecentWake.delay))
    }

    func onRecentProcessing(engine: SyncEngine, deadline: Date, expiration: ChargingExpiration) async throws {
        defer { expiration.finishedReadingArchive() }
        // A delivery consumes the pending request. Space out replacements for a
        // transient blocker and leave permanent faults to the recovery pathway.
        switch recentWake(engine, occupied: recentJob != nil || processingRecent) {
        case .pause: return
        case .retryLater: retryBlockedWake(engine); return
        case .process: break
        }
        var completed = false
        processingRecent = true
        defer {
            processingRecent = false
            recentRunning = false
            if !completed { recentStatus = nil }
            if recentRequested {
                recentRequested = false
                if completed && UIApplication.shared.applicationState == .active { retryRecent() }
                else if completed { queueRecentWake() }
            }
        }
        let library = try await withTranscriptionDeadline(deadline) { try await engine.archiveForProcessing() }
        try Task.checkCancellation()
        guard canReadRecent(engine) else { retryBlockedWake(engine); return }
        let pass = try await processRecent(coordinator(for: library), engine: engine, deadline: deadline, expiration: expiration)
        try Task.checkCancellation()
        completed = true
        if pass.requestWake && UIApplication.shared.applicationState == .active { recentRequested = true }
    }

    private func processRecent(_ auto: KeeperAutoTranscription, engine: SyncEngine, deadline: Date,
                               expiration: ChargingExpiration?) async throws -> RecentSpeechPass {
        recentRunning = true
        recentStatus = "Transcribing on this iPhone…"
        let speechDeadline = deadline.addingTimeInterval(-45)
        let pass = try await auto.runRecent(deadline: speechDeadline, expiration: expiration)
        try Task.checkCancellation()
        // Schedule before notes: iOS can expire this wake during either step.
        if pass.requestWake {
            if pass.progressed { queueRecentWake() }
            else { retryBlockedWake(engine) }
        }
        recentStatus = pass.message
        guard let store = media?.transcripts, let privacy = KeeperPrivacy.shared,
              canReadRecent(engine), Date() < deadline else { return pass }
        let days = Set(Meetings.days(await store.timeZone))
        let support = try SyncJournalStore.defaultDirectory()
        let cards = ConversationGenerator(store: store, cache: ConversationCache(support: support),
            marks: privacy.marks, writer: await Meetings.writer(),
            isSyncBatchRunning: { await MainActor.run { engine.isBusy } })
        let todos = KeeperTodos.recentGenerator(privacy: privacy, store: store, engine: engine)
        recentStatus = "Preparing notes and follow-ups…"
        // Reserve time for suggestions even when a long conversation takes the full notes budget.
        let cardsDeadline = deadline.addingTimeInterval(-20)
        _ = try? await withTranscriptionDeadline(cardsDeadline) {
            try await cards.run(until: cardsDeadline, onlyDays: days)
        }
        try Task.checkCancellation()
        notesRevision &+= 1
        if KeeperMedia.isUnlocked, engine.linkReadsAllowed {
            _ = try? await withTranscriptionDeadline(deadline) {
                try await todos.run(until: deadline, onlyDays: days)
            }
            try Task.checkCancellation()
            KeeperRemindersService.shared.changed()
        }
        recentStatus = pass.message
        return pass
    }

    /// The media for the shared archive, waiting for the archive open that launch started, as a
    /// charging wake does. For a Shortcut run before Keeper's screens have opened anything.
    func openMedia(engine: SyncEngine) async throws -> KeeperMedia {
        let library = try await engine.archiveForProcessing()
        try Task.checkCancellation()
        _ = try coordinator(for: library)
        guard let media else { throw KeeperArchiveError.notIndexed }
        return media
    }

    func onChargingProcessing(engine: SyncEngine, deadline: Date, expiration: ChargingExpiration) async throws {
        // Phase 4b-1: every wake first queues the charging request of the next recap or scheduled prompt due, before
        // and whatever the transcription work, so the next one is never lost (`KeeperRecapsService.queueNextRun`).
        await KeeperRecapsService.shared.queueNextRun()
        let coordinator: KeeperAutoTranscription
        do {
            let library = try await withTranscriptionDeadline(deadline) { try await engine.archiveForProcessing() }
            try Task.checkCancellation()
            coordinator = try self.coordinator(for: library)
        } catch {
            expiration.finishedReadingArchive()
            do { try requestCharging(nil) }
            catch { NSLog("Keeper could not reschedule transcription: %@", error.localizedDescription) }
            throw error
        }
        var transcription: (any Error)?
        do { try await coordinator.runCharging(deadline: deadline, expiration: expiration) } catch { transcription = error }
        await writeConversationCards(engine: engine, deadline: deadline, afterTranscription: transcription)
        await pullTodos(engine: engine, deadline: deadline, afterTranscription: transcription)
        await writeRecaps(engine: engine, deadline: deadline, afterTranscription: transcription)
        if let transcription { throw transcription }
    }

    /// Phase 4b-1: the morning recap and scheduled prompts, written after the to-dos within the same deadline, never
    /// during a sync batch, with their own retry count and lock (`KeeperRecaps.chargeStep`, `RecapChargeRun`). They ask
    /// for another run through the same charging request, with no earliest start of their own; the next run due was
    /// queued at the start of this wake. Recaps' screens read again (`KeeperRecapsService.changed`), and then, only
    /// here in a charging wake and only when the owner turned them on, one alert says what is ready, counts only
    /// (phase 4b-2, `KeeperRecapAlerts.announceAfterWake`).
    private func writeRecaps(engine: SyncEngine, deadline: Date, afterTranscription transcription: (any Error)?) async {
        guard let media else { return }
        let store: TranscriptStore
        do { store = try media.openTranscriptStore() }
        catch {
            NSLog("Keeper could not open transcripts for recaps: %@", error.localizedDescription)
            return
        }
        let made = await KeeperRecaps.chargeStep(engine: engine, store: store, deadline: deadline, afterTranscription: transcription,
                                                 queueNext: { await KeeperRecapsService.shared.queueNextRun() },
                                                 requestCharging: { try self.requestCharging(nil) })
        KeeperRecapsService.shared.changed(made)
        await KeeperRecapAlerts.announceAfterWake()
    }

    /// Phase 4a-1: the to-dos, pulled after the conversation cards within the same deadline, never during a sync
    /// batch, with their own retry count and lock (`KeeperTodos.chargeStep`, `TodoChargeRun`). They ask for another
    /// run through the same charging request as the cards, with no earliest start of their own. When the archive
    /// can't be opened, the path above has already asked for one.
    private func pullTodos(engine: SyncEngine, deadline: Date, afterTranscription transcription: (any Error)?) async {
        guard let media else { return }
        let store: TranscriptStore
        do { store = try media.openTranscriptStore() }
        catch {
            NSLog("Keeper could not open transcripts for to-dos: %@", error.localizedDescription)
            return
        }
        await KeeperTodos.chargeStep(engine: engine, store: store, deadline: deadline, afterTranscription: transcription,
                                     requestCharging: { try self.requestCharging(nil) })
        // Phase 4a-2: the Reminders tab and its badge read again once the step has committed what it pulled.
        KeeperRemindersService.shared.changed()
    }

    private static let cardRetriesKey = "keeper.conversation-cards.retries.v1"

    /// Phase 2a: Today's conversation cards, written to `Assistant Cache` after transcription and daily notes,
    /// by Apple's on-device model or the extractive fallback, never during a sync batch, within the same
    /// deadline (docs/keeper-ai-design.md §5.1, §5.4). When to start and when to ask for another charging run
    /// is `ConversationChargeRun`'s decision.
    private func writeConversationCards(engine: SyncEngine, deadline: Date, afterTranscription transcription: (any Error)?) async {
        guard let media, let privacy = KeeperPrivacy.shared, let support = try? SyncJournalStore.defaultDirectory() else { return }
        let store: TranscriptStore
        do { store = try media.openTranscriptStore() }
        catch {
            NSLog("Keeper could not open transcripts for conversation cards: %@", error.localizedDescription)
            return
        }
        // On device only: ConversationWriter never uses a provider that is not on the phone.
        let apple = (try? privacy.library.loadCatalog())?.provider("apple").map { AppleOnDeviceProvider(spec: $0) }
        let cache = ConversationCache(support: support)
        let marks = privacy.marks
        let retries = ConversationRetries(count: { UserDefaults.standard.integer(forKey: Self.cardRetriesKey) },
                                          setCount: { UserDefaults.standard.set($0, forKey: Self.cardRetriesKey) })
        func generator(_ progress: ConversationProgress = ConversationProgress()) -> ConversationGenerator {
            ConversationGenerator(store: store, cache: cache, marks: marks, writer: ConversationWriter(provider: apple),
                                  progress: progress, isSyncBatchRunning: { await MainActor.run { engine.isBusy } })
        }
        await ConversationChargeRun.perform(afterTranscription: transcription, deadline: deadline, store: store, retries: retries,
                                            cardsOutOfDate: { try await generator().needsWork() },
                                            run: { progress in
            let running = generator(progress)
            return try await withTranscriptionDeadline(deadline) { try await running.run(until: deadline) }
        }, request: {
            // Card work does not wait on the speech recognizer, so it has no earliest start of its own (#41):
            // nil lets the system start it whenever it allows, replacing a retry spaced only for transcription.
            try self.requestCharging(nil)
        })
    }

    /// Phase 2b: how Today reads a day's conversation cards, through the cards' read API with Keeper's own
    /// Private marks (held marks included, so a card turns Private as soon as its mark is asked for). Reading
    /// only: cards are written by the charging run. Without Keeper's Private marks, no card is read and Today
    /// shows its content from before cards.
    nonisolated static func todayCards(store: TranscriptStore) -> TodayCardsLoader {
        guard let privacy = KeeperPrivacy.shared, let support = try? SyncJournalStore.defaultDirectory() else { return .unavailable }
        let marks = privacy.marks
        // A cache of its own for each read, so a cache the charging run rebuilt is never read through an old
        // connection.
        // As the removal below: with a day marked and the privacy index stale (just after unlocking), the marks
        // judge every recording Private, so bring the index up to date first, through one refresh shared by the
        // pager's pages. If the marks still cannot judge, the read says so (`cardsAndCacheState`) and Today says
        // the marks can't be read (time and duration only) and reads again, rather than labelling cards Private.
        return TodayCardsLoader(reader: {
            if await marks.unavailable() != nil { await todayPrivacyRefresh.run() }
            return ConversationCardReader(store: store, cache: ConversationCache(support: support), marks: marks)
        })
    }

    /// The privacy-index refresh Today's day pages share, so neighbouring pages never scan side by side.
    nonisolated static let todayPrivacyRefresh = TodayCardsRefresh { await KeeperMedia.ensurePrivacyIndex() }

    /// Phase 2a: right after the owner marks a day or a recording Private, removes every conversation card
    /// drawn from a recording the marks now judge Private, so its text does not wait in `Assistant Cache` for
    /// the next charging run (`ConversationCache.removeCards(nowPrivateUnder:)`). Best effort, off the main
    /// actor: a failure is logged without text, and that next run removes the text instead. While a day is
    /// marked the marks need a current privacy index, so it is refreshed first, as before a hand-off or a
    /// Shortcut; marks that still cannot judge (a locked iPhone) remove every card with text.
    nonisolated static func removeConversationCardsNowPrivate() {
        guard let privacy = KeeperPrivacy.shared, let support = try? SyncJournalStore.defaultDirectory() else { return }
        let marks = privacy.marks
        Task.detached(priority: .utility) {
            if await marks.unavailable() != nil { await KeeperMedia.ensurePrivacyIndex() }
            do {
                try await ConversationCache(support: support).removeCards(nowPrivateUnder: marks)
            } catch {
                AILog.notice(.cards, "conversation cards could not drop Private text", .error(AILog.ErrorKind(error)))
            }
        }
    }
}

@MainActor
private final class TaskCompletion {
    private var task: BGTask?
    var isPending: Bool { task != nil }
    init(_ task: BGTask) { self.task = task }
    func finish(_ success: Bool) {
        guard let task else { return }
        self.task = nil
        task.expirationHandler = nil
        task.setTaskCompleted(success: success)
    }
}

@MainActor
final class IPhoneAutomation: KeeperAutomationServices {
    private let refreshID = "com.tinatsntx.pendantkeeper.sync"
    private let processingID = "com.tinatsntx.pendantkeeper.transcribe"
    private let recentID = "com.tinatsntx.pendantkeeper.recent"
    private var recentQueued = false
    private var recentEarliest: Date?
    private let storageID = "com.tinatsntx.pendantkeeper.storage"
    private let summaryID = "keeper.daily-summary"
    private let reopenID = "keeper.reopen-reminder"
    private let defaultsKey = "keeper.automatic-sync.v1"
    private let notifications = UNUserNotificationCenter.current()
    private var refreshQueued = false
    private var processingQueued = false
    private var processingWake: UInt64 = 0
    /// The earliest start of the queued charging request; nil when the system may start it at any time.
    private var queuedEarliest: Date?
    private var permission: Task<Bool, Never>?
    private var reopenReminderTask: Task<Void, Never>?

    func load() -> AutoSyncScheduler.State {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let state = try? JSONDecoder().decode(AutoSyncScheduler.State.self, from: data) else { return .init() }
        return state
    }

    func save(_ state: AutoSyncScheduler.State) {
        if let data = try? JSONEncoder().encode(state) { UserDefaults.standard.set(data, forKey: defaultsKey) }
    }

    func register(engine: SyncEngine, automation: KeeperAutomation) {
        let scheduler = BGTaskScheduler.shared
        automation.requestRecent = { [weak self] earliest in
            guard let self, KeeperChargingStart.submits(queued: self.recentQueued,
                queuedEarliest: self.recentEarliest, earliest: earliest) else { return }
            let request = BGProcessingTaskRequest(identifier: self.recentID)
            request.earliestBeginDate = earliest
            request.requiresExternalPower = false
            request.requiresNetworkConnectivity = false
            try BGTaskScheduler.shared.submit(request)
            self.recentQueued = true
            self.recentEarliest = earliest
        }
        scheduler.register(forTaskWithIdentifier: recentID, using: .main) { task in
            MainActor.assumeIsolated {
                guard let task = task as? BGProcessingTask else { task.setTaskCompleted(success: false); return }
                self.recentQueued = false
                self.recentEarliest = nil
                let completion = TaskCompletion(task)
                let expiration = ChargingExpiration { completion.finish(false) }
                let job = Task { @MainActor in
                    do {
                        try await automation.onRecentProcessing(engine: engine, deadline: .now + 3 * 60, expiration: expiration)
                        completion.finish(!Task.isCancelled)
                    } catch { completion.finish(false) }
                }
                task.expirationHandler = {
                    job.cancel()
                    // Recognition may take longer to unwind than the expiration
                    // grace period. Request the next wake before releasing iOS.
                    Task { @MainActor in automation.retryBlockedWake(engine) }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { expiration.endedGracePeriod() }
                }
            }
        }
        scheduler.register(forTaskWithIdentifier: refreshID, using: .main) { task in
            MainActor.assumeIsolated {
                guard let task = task as? BGAppRefreshTask else { task.setTaskCompleted(success: false); return }
                let completion = TaskCompletion(task)
                self.refreshQueued = false
                self.setRefreshEnabled(engine.automation?.state.enabled == true)
                task.expirationHandler = {
                    // The scheduler uses the main queue for this task and its expiration.
                    MainActor.assumeIsolated {
                        guard completion.isPending else { return }
                        engine.expireRefresh()
                    }
                }
                engine.backgroundRefresh { success in completion.finish(success) }
            }
        }
        scheduler.register(forTaskWithIdentifier: processingID, using: .main) { task in
            MainActor.assumeIsolated {
                guard let task = task as? BGProcessingTask else { task.setTaskCompleted(success: false); return }
                self.processingWake &+= 1
                self.processingQueued = false
                self.queuedEarliest = nil
                let completion = TaskCompletion(task)
                let expiration = ChargingExpiration { completion.finish(false) }
                let deadline = Date(timeIntervalSinceNow: 5 * 60)
                let job = Task { @MainActor in
                    do {
                        try await automation.onChargingProcessing(engine: engine, deadline: deadline, expiration: expiration)
                        completion.finish(!Task.isCancelled)
                    } catch { completion.finish(false) }
                }
                task.expirationHandler = {
                    job.cancel()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { expiration.endedGracePeriod() }
                }
            }
        }
        scheduler.register(forTaskWithIdentifier: storageID, using: .main) { task in
            MainActor.assumeIsolated {
                guard let task = task as? BGProcessingTask else { task.setTaskCompleted(success: false); return }
                self.scheduleStorageProcessing()
                let completion = TaskCompletion(task)
                let deadline = Date(timeIntervalSinceNow: 5 * 60)
                let job = Task { @MainActor in
                    do {
                        let success = try await engine.backgroundStorageMaintenance(until: deadline)
                        completion.finish(success && !Task.isCancelled)
                    } catch { completion.finish(false) }
                }
                task.expirationHandler = { job.cancel() }
            }
        }
        scheduleStorageProcessing()
    }

    private func scheduleStorageProcessing() {
        let request = BGProcessingTaskRequest(identifier: storageID)
        request.requiresExternalPower = true
        request.requiresNetworkConnectivity = true
        do { try BGTaskScheduler.shared.submit(request) }
        catch { NSLog("Keeper recording storage processing unavailable: %@", error.localizedDescription) }
    }

    func setRefreshEnabled(_ enabled: Bool) {
        if !enabled {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: refreshID)
            refreshQueued = false
        } else if !refreshQueued {
            let request = BGAppRefreshTaskRequest(identifier: refreshID)
            request.earliestBeginDate = Date(timeIntervalSinceNow: 5 * 60)
            do {
                try BGTaskScheduler.shared.submit(request)
                refreshQueued = true
            } catch { NSLog("Keeper background refresh unavailable: %@", error.localizedDescription) }
        }
    }

    func scheduleProcessing() {
        do { try submitChargingRequest(earliest: nil) }
        catch { NSLog("Keeper charging processing unavailable: %@", error.localizedDescription) }
    }

    /// Phase 4b-1: the charging request for the next recap or scheduled prompt due, through the same gate as every
    /// other (`submitChargingRequest`), so it never replaces a request that may start sooner, such as transcription
    /// work queued with no earliest start. After a relaunch this run has not queued anything itself, so it first
    /// adopts the request iOS still holds, if any. Best effort: iOS chooses when a charging task runs.
    func submitRecapChargingRequest(earliest: Date) async {
        if !processingQueued {
            let wake = processingWake
            let pending = await BGTaskScheduler.shared.pendingTaskRequests()
            // A wake can consume the snapshot's request while iOS answers. Keep any newer submission too.
            if wake == processingWake, !processingQueued, let queued = pending.first(where: { $0.identifier == processingID }) {
                processingQueued = true
                queuedEarliest = queued.earliestBeginDate
            }
        }
        do { try submitChargingRequest(earliest: earliest) }
        catch { NSLog("Keeper could not queue the next recap run: %@", error.localizedDescription) }
    }

    /// `earliest` spaces a retry while the only transcription work waits on a temporarily unavailable
    /// recognizer; nil lets the system choose.
    func submitChargingRequest(earliest: Date?) throws {
        guard KeeperChargingStart.submits(queued: processingQueued, queuedEarliest: queuedEarliest, earliest: earliest) else { return }
        let request = BGProcessingTaskRequest(identifier: processingID)
        request.requiresExternalPower = true
        request.requiresNetworkConnectivity = false
        request.earliestBeginDate = earliest
        do {
            try BGTaskScheduler.shared.submit(request)
            processingQueued = true
            queuedEarliest = earliest
        } catch let error as BGTaskScheduler.Error where error.code == .unavailable {
            NSLog("Keeper charging transcription scheduling unavailable: %@", error.localizedDescription)
        }
    }

    func requestNotifications() {
        permission = Task { (try? await notifications.requestAuthorization(options: [.alert, .sound])) == true }
    }

    func notify(_ alert: AutoSyncScheduler.Alert) {
        let body: String
        switch alert {
        case .storage75: body = "Your Pendant is at least 75% full. Keeper will check it more often."
        case .storage90: body = "Your Pendant is at least 90% full. Open Sync to check archive coverage."
        case .recovery: body = "Open Keeper with the original Pendant nearby to resolve the interrupted sync."
        case .diskFull: body = "Your iPhone archive is full. Free space, then open Sync and tap Retry after freeing space."
        case .failures: body = "Four or more automatic syncs failed. Open Sync to see what needs attention."
        }
        addNotification(id: "keeper." + alert.rawValue, body: body, trigger: nil)
    }

    func dailySummary(minutes: Int?, day: Date) {
        guard let minutes else {
            notifications.removePendingNotificationRequests(withIdentifiers: [summaryID])
            return
        }
        let calendar = Calendar.current
        guard let evening = calendar.date(bySettingHour: 21, minute: 0, second: 0, of: day),
              evening > Date() else { return }
        let date = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: evening)
        addNotification(id: summaryID, body: "Synced \(minutes) minutes of audio today.",
                        trigger: UNCalendarNotificationTrigger(dateMatching: date, repeats: false))
    }

    func setReopenReminder(after delay: TimeInterval?) {
        let previous = reopenReminderTask
        previous?.cancel()
        reopenReminderTask = Task {
            // Finish any pending add before removing or replacing that request.
            await previous?.value
            guard !Task.isCancelled else { return }
            notifications.removePendingNotificationRequests(withIdentifiers: [reopenID])
            notifications.removeDeliveredNotifications(withIdentifiers: [reopenID])
            guard let delay else { return }
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false)
            await submitNotification(id: reopenID, body: "Keeper hasn’t confirmed a sync recently. Tap to reopen it.",
                                     trigger: trigger)
        }
    }

    private func addNotification(id: String, body: String, trigger: UNNotificationTrigger?) {
        Task { await submitNotification(id: id, body: body, trigger: trigger) }
    }

    private func submitNotification(id: String, body: String, trigger: UNNotificationTrigger?) async {
        if let permission, !(await permission.value) { return }
        guard !Task.isCancelled else { return }
        let content = UNMutableNotificationContent()
        content.title = KeeperAppName.display
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: id, content: content, trigger: trigger)
        do { try await notifications.add(request) }
        catch { NSLog("Keeper local notification unavailable: %@", error.localizedDescription) }
    }
}
