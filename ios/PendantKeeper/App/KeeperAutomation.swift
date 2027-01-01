@preconcurrency import BackgroundTasks
import Foundation
import Observation
import PendantConversations
import PendantCore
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
    var lastDownload: @MainActor () -> SyncOutcome? = { nil }
    private var scheduling: Task<Void, Never>?
    private let requestCharging: @MainActor (_ earliest: Date?) throws -> Void
    var requestRecent: (@MainActor (Date?) throws -> Void)?
    private var recentJob: Task<Void, Never>?
    private var recentBudget: RecentSpeechBudget?
    private var recentBackground: IPhoneBackgroundTask?
    private var recentGeneration: UInt64 = 0
    private var processingRecent = false
    private var recentRequested = false
    let catchUp = SpeechCatchUp()
    private(set) var lastBackgroundSave: Date?
    private var speechRefresh: TaskCompletion?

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
        // Settings can request a rescan directly, outside the engine's scheduler.
        guard try RecordingTime.backfillComplete(in: library.root) else { throw KeeperArchiveError.notIndexed }
        if archive !== library {
            scheduling?.cancel()
            stopRecentWork(.paused(.archive))
            archive = library
            media = nil
            auto = nil
            problem = nil
        }
        if let auto { return auto }
        let shared = try KeeperMedia(library: library)
        let coordinator = try KeeperAutoTranscription(media: shared, requestCharging: requestCharging,
                                                      lastDownload: lastDownload)
        media = shared
        auto = coordinator
        return coordinator
    }

    func schedule(in library: KeeperArchive) {
        scheduling?.cancel()
        do {
            let auto = try coordinator(for: library)
            let lockRevision = KeeperMedia.protectedDataChanges
            scheduling = Task {
                do {
                    let ready = try await auto.scheduleIfNeeded()
                    try Task.checkCancellation()
                    problem = nil
                    if ready, !processingRecent { queueRecentWake() }
                } catch {
                    if !Task.isCancelled {
                        let waiting = KeeperTranscriptionScan.explainedByLock(error, locked: !KeeperMedia.isUnlocked,
                            lockChanged: lockRevision != KeeperMedia.protectedDataChanges)
                        problem = waiting ? nil : error.localizedDescription
                    }
                }
            }
        } catch { problem = error.localizedDescription }
    }

    func manualTranscriptSaved() {
        if let archive { schedule(in: archive) }
        if recentJob == nil { retryRecent() }
    }

    static let checkingRecordings = "Checking saved recordings…"
    private(set) var recentStatus: String?
    private(set) var recentRetry = 0
    private(set) var recentRunning = false
    private(set) var backgroundUnavailable = false
    private(set) var notesRevision = 0

    func retryRecent() { recentRetry &+= 1 }

    /// Read the queue's small status record, without opening another store,
    /// starting speech, loading words, or re-indexing the archive.
    func speechProgress() async -> SpeechProgress? {
        guard KeeperMedia.isUnlocked, let store = media?.transcripts else { return nil }
        let revision = KeeperMedia.protectedDataChanges
        guard let status = try? await store.autoTranscriptionStatus(),
              !Task.isCancelled, KeeperMedia.isUnlocked, revision == KeeperMedia.protectedDataChanges,
              store === media?.transcripts else { return nil }
        return SpeechProgress(status: status)
    }

    fileprivate func startCatchUpIfIdle(_ engine: SyncEngine) {
        // An existing pass adopts the grant on its next save or pass
        // boundary. Leave it alone so it doesn't rescan a drained queue.
        let access = speechAccess(engine)
        if recentJob == nil { updateRecentWork(engine: engine, access: access) }
        else if access == .betweenClips { waitForSync(engine) }
    }

    /// No clip can start while the archive is changing. Pausing the longer run doesn't cancel
    /// the writer. A clip it is still recognizing gets UIKit's short grace period, as on any app switch.
    private func waitForSync(_ engine: SyncEngine) {
        catchUp.waitForSync { [weak self] in
            guard let self, self.speechAccess(engine) == .betweenClips else { return false }
            if let background = self.recentBackground, let budget = self.recentBudget {
                self.armShort(background, budget: budget, engine: engine)
            }
            return true
        }
    }

    func stopRecentWork(_ end: SpeechRunEnd) {
        catchUp.finish(end)
        finishSpeechRefresh()
        recentGeneration &+= 1
        recentRequested = false
        recentJob?.cancel()
        recentJob = nil
        recentBudget = nil
        recentBackground = nil
        recentRunning = false
        recentStatus = nil
    }

    /// A quick, successful Bluetooth check sometimes leaves part of a
    /// background refresh available. Give that time to the single writer
    /// until the first save, the end of its pass or the refresh deadline.
    fileprivate func useRefreshTime(engine: SyncEngine, completion: TaskCompletion, until: ContinuousClock.Instant) async {
        guard completion.isPending, .now < until, canReadRecent(engine), !processingRecent, !catchUp.running,
              UIApplication.shared.applicationState == .background, let store = media?.transcripts else {
            completion.finish(true)
            return
        }
        let waiting = (try? await store.autoTranscriptionStatus().queuedCount) ?? 0
        guard completion.isPending, .now < until, canReadRecent(engine), !processingRecent, !catchUp.running,
              UIApplication.shared.applicationState == .background, recentJob != nil || waiting > 0 else {
            completion.finish(true)
            return
        }
        if recentJob == nil { updateRecentWork(engine: engine, access: .ready) }
        guard recentJob != nil else { completion.finish(true); return }
        finishSpeechRefresh()
        speechRefresh = completion
        try? await Task.sleep(until: until, clock: .continuous)
        if speechRefresh === completion { finishSpeechRefresh() }
    }

    private func finishSpeechRefresh() {
        speechRefresh?.finish(true)
        speechRefresh = nil
    }

    func speechAccess(_ engine: SyncEngine) -> RecentSpeechObserver.Work.Access {
        RecentSpeechObserver.access(engine: engine, available: media?.transcripts != nil && KeeperMedia.isUnlocked)
    }

    /// Automatic work can use UIKit's short grace period. On a user request
    /// adopt the same writer under the longer grant (including mid-clip).
    func updateRecentWork(engine: SyncEngine, access: RecentSpeechObserver.Work.Access) {
        switch access {
        case .blocked:
            let fault = engine.diskFull || engine.ioFaulted || engine.journalProblem != nil || engine.libraryProblem != nil
            stopRecentWork(.blocked(unlocked: KeeperMedia.isUnlocked, fault: fault))
            return
        case .betweenClips:
            if recentJob != nil || catchUp.running { retryBlockedWake(engine) }
            waitForSync(engine)
            return
        case .ready: catchUp.syncEnded()
        }
        guard let auto else { catchUp.finish(.paused(.archive)); return }
        // An archive notification or a manual retry must not restart a clip
        // already being recognized. Coalesce changes into one fresh scan.
        if recentJob != nil || processingRecent {
            recentRequested = true
            return
        }
        recentRequested = false
        recentGeneration &+= 1
        let generation = recentGeneration
        let budget = RecentSpeechBudget()
        recentBudget = budget
        let background = IPhoneBackgroundTask(name: "Finish recent conversations")
        recentBackground = background
        if !catchUp.running {
            armShort(background, budget: budget, engine: engine)
        }
        recentJob = Task {
            defer { background.end() }
            var succeeded = false
            defer {
                budget.finish(succeeded && !Task.isCancelled)
                if generation == recentGeneration {
                    finishSpeechRefresh()
                    recentJob = nil
                    recentBudget = nil
                    recentBackground = nil
                    recentRunning = false
                    recentRequested = false
                }
            }
            guard !Task.isCancelled else { return }
            do {
                var retried = false
                let input = KeeperAutoTranscription.Input()
                while canReadRecent(engine) {
                    try Task.checkCancellation()
                    let pass = try await processRecent(auto, engine: engine, deadline: .now + 4 * 60, expiration: nil, input: input)
                    try Task.checkCancellation()
                    succeeded = true
                    let active = UIApplication.shared.applicationState == .active
                    guard canReadRecent(engine) else { break }
                    guard ((active || catchUp.running) && recentRequested) ||
                            pass.continueNow(active: active, continued: catchUp.running, retried: retried) else {
                        if recentRequested { queueRecentWake() }
                        catchUp.finish(.afterPass(drained: pass.drained && !recentRequested, failed: pass.failed,
                                                  outOfSpace: pass.outOfSpace, saved: catchUp.savedCount))
                        break
                    }
                    if recentRequested || pass.failed || pass.outOfSpace { input.invalidate() }
                    recentRequested = false
                    retried = !pass.progressed
                    await Task.yield()
                }
                // A sync that interrupted the pass will wake us directly on
                // returning to idle, even when no view is being drawn.
                if generation == recentGeneration, !canReadRecent(engine) {
                    updateRecentWork(engine: engine, access: speechAccess(engine))
                }
            } catch {
                succeeded = false
                if !Task.isCancelled {
                    catchUp.finish(Self.runEnd(for: error))
                    retryBlockedWake(engine)
                    recentStatus = "Transcription paused. Keeper will try again on the next check."
                }
            }
        }
    }

    private static func runEnd(for error: any Error) -> SpeechRunEnd {
        var deadline = false
        if case TranscriptionWorkError.deadlineReached = error { deadline = true }
        return .interrupted(by: error, deadline: deadline, unlocked: KeeperMedia.isUnlocked)
    }

    private func canReadRecent(_ engine: SyncEngine) -> Bool {
        speechAccess(engine) == .ready
    }

    private func armShort(_ background: IPhoneBackgroundTask, budget: RecentSpeechBudget, engine: SyncEngine) {
        background.begin(expiration: { [weak self] in
            guard let self, self.recentBudget === budget, budget.expireShort(), !self.catchUp.running else { return }
            self.retryBlockedWake(engine)
            self.stopRecentWork(.expired)
        })
    }

    /// The recent task can arrive after the idle observer has already started
    /// the same work. Let the writer keep its place, including mid-recognition.
    fileprivate func extendRecentJob(engine: SyncEngine, task: BGProcessingTask, completion: TaskCompletion) -> Bool {
        guard UIApplication.shared.applicationState == .background,
              !processingRecent, !catchUp.running, canReadRecent(engine),
              let budget = recentBudget, budget.adopt({ success in
                  if success { completion.finishSpeech(engine: engine) }
                  else { completion.finish(false) }
              }) else { return false }
        task.expirationHandler = { @Sendable [weak self, weak budget] in
            Task { @MainActor in
                if completion.expireSpeechSync(engine: engine) { return }
                guard let budget, budget.expireProcessing(), let self, self.recentBudget === budget,
                      !self.catchUp.running else { return }
                if UIApplication.shared.applicationState != .background,
                   let background = self.recentBackground, budget.rearmShort() {
                    self.armShort(background, budget: budget, engine: engine)
                    return
                }
                self.retryBlockedWake(engine)
                self.stopRecentWork(.expired)
            }
        }
        engine.automation?.noteBackground("Extending automatic transcription", at: Date())
        return true
    }

    private func recentWake(_ engine: SyncEngine, occupied: Bool) -> RecentWake {
        RecentWake.decision(fault: engine.diskFull || engine.journalProblem != nil ||
                                (engine.recoveryNeeded && !engine.isBusy),
                            unlocked: KeeperMedia.isUnlocked,
                            busy: occupied || (!engine.linkReadsAllowed && !engine.localSpeechDuringReplay) || engine.exporting)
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
            if !completed {
                recentStatus = nil
                retryBlockedWake(engine)
            }
            if catchUp.running {
                recentRequested = false
                retryRecent()
            } else if recentRequested {
                recentRequested = false
                if UIApplication.shared.applicationState == .active { retryRecent() }
                else if completed { queueRecentWake() }
            }
        }
        let library = try await withTranscriptionDeadline(deadline) { try await engine.archiveForProcessing() }
        try Task.checkCancellation()
        let coordinator = try coordinator(for: library)
        guard canReadRecent(engine) else { return }
        let pass = try await processRecent(coordinator, engine: engine, deadline: deadline, expiration: expiration)
        try Task.checkCancellation()
        completed = true
        if pass.requestWake && UIApplication.shared.applicationState == .active { recentRequested = true }
    }

    private func processRecent(_ auto: KeeperAutoTranscription, engine: SyncEngine, deadline: Date,
                               expiration: ChargingExpiration?, input: KeeperAutoTranscription.Input? = nil) async throws -> RecentSpeechPass {
        recentRunning = true
        recentStatus = Self.checkingRecordings
        let generation = recentGeneration
        let speechDeadline = deadline.addingTimeInterval(-45)
        let pass = try await auto.runRecent(deadline: speechDeadline, expiration: expiration,
            extended: catchUp.running, input: input, mayStartClip: { self.canReadRecent(engine) },
            statusChanged: { status in
                guard !Task.isCancelled, generation == self.recentGeneration else { return }
                self.recentStatus = status
            },
            didSaveClip: { remaining in
                guard !Task.isCancelled, generation == self.recentGeneration else { return }
                self.recentStatus = "Transcript saved · \(remaining.formatted()) waiting"
                if UIApplication.shared.applicationState == .background { self.lastBackgroundSave = Date() }
                self.catchUp.saved(remaining: remaining)
                self.finishSpeechRefresh()
            })
        try Task.checkCancellation()
        // Schedule before notes: iOS can expire this wake during either step.
        if pass.requestWake {
            if pass.progressed { queueRecentWake() }
            else { retryBlockedWake(engine) }
        }
        recentStatus = pass.message
        guard let store = media?.transcripts, let privacy = KeeperPrivacy.shared,
              canReadRecent(engine), engine.linkReadsAllowed, Date() < deadline else { return pass }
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

/// One explicit, visible backlog run. The system owns its lifetime. The
/// existing automatic requests stay independent and remain the fallback.
@MainActor
@Observable
final class SpeechCatchUp {
    private var identifier: String?
    private var request: UUID?
    private var task: BGTask?
    private var syncWait: Task<Void, Never>?
    private var initialCount = 0
    private(set) var savedCount = 0
    private(set) var notice: String?
    var starting: Bool { request != nil && task == nil }
    var running: Bool { task != nil }

    @available(iOS 26.0, *)
    func register(_ scheduler: BGTaskScheduler, started: @escaping @MainActor () -> Void,
                  expired: @escaping @MainActor () -> Void) {
        guard let bundle = Bundle.main.bundleIdentifier else { return }
        let id = bundle + ".speech.catchup"
        let registered = scheduler.register(forTaskWithIdentifier: id, using: .main) { [weak self] delivery in
            MainActor.assumeIsolated {
                guard let self, let token = self.request, self.task == nil,
                      let job = delivery as? BGContinuedProcessingTask else {
                    delivery.setTaskCompleted(success: false)
                    return
                }
                self.task = job
                job.progress.totalUnitCount = Int64(self.initialCount) + 1
                job.progress.completedUnitCount = 0
                job.expirationHandler = { @Sendable [weak self] in
                    Task { @MainActor in
                        guard self?.request == token else { return }
                        expired()
                    }
                }
                started()
            }
        }
        if registered { identifier = id }
    }

    /// Called only by Today's button, never by a timer, wake or unlock.
    @available(iOS 26.0, *)
    func start(queued: Int) {
        guard request == nil, queued > 0 else { return }
        let unavailable = "iOS couldn’t start a longer run. Keeper can keep transcribing while open."
        guard let identifier, UIApplication.shared.applicationState == .active, KeeperMedia.isUnlocked else {
            notice = unavailable
            return
        }
        let token = UUID()
        request = token
        initialCount = queued
        savedCount = 0
        notice = nil
        let job = BGContinuedProcessingTaskRequest(identifier: identifier, title: "Transcribing recordings",
                                                   subtitle: "Newest first · \(queued) waiting")
        job.strategy = .fail
        do { try BGTaskScheduler.shared.submit(job) }
        catch {
            request = nil
            notice = unavailable
            return
        }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(15))
            guard let self, self.request == token, self.starting else { return }
            self.finish(.failed)
            self.notice = unavailable
        }
    }

    func saved(remaining: Int) {
        guard #available(iOS 26.0, *), let job = task as? BGContinuedProcessingTask else { return }
        savedCount += 1
        // A sync can add clips. Reserve one final step for preparing notes.
        job.progress.totalUnitCount = Int64(savedCount + remaining) + 1
        job.progress.completedUnitCount = Int64(savedCount)
        job.updateTitle("Transcribing recordings", subtitle: "\(savedCount) saved · \(remaining) waiting")
    }

    /// A short check keeps the run. A download pauses it before iOS ends it for standing still and shows it
    /// as failed. `stillWaiting` is asked once, at the end of the wait.
    func waitForSync(stillWaiting: @escaping @MainActor () -> Bool) {
        guard running, syncWait == nil, let token = request else { return }
        syncWait = Task { [weak self] in
            try? await Task.sleep(for: .seconds(SpeechRunEnd.grace))
            guard !Task.isCancelled, let self, self.request == token else { return }
            self.syncWait = nil
            if stillWaiting() { self.finish(.paused(.sync)) }
        }
    }

    func syncEnded() {
        syncWait?.cancel()
        syncWait = nil
    }

    func finish(_ end: SpeechRunEnd) {
        guard request != nil else { return }
        syncEnded()
        request = nil
        let delivered = task
        task = nil
        if let delivered {
            delivered.expirationHandler = nil
            if #available(iOS 26.0, *), let job = delivered as? BGContinuedProcessingTask {
                if end == .finished { job.progress.completedUnitCount = job.progress.totalUnitCount }
                else if end.success { job.updateTitle(end.pausedTitle, subtitle: "\(savedCount) saved · the rest will continue later") }
            }
            delivered.setTaskCompleted(success: end.success)
        } else if let identifier {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
        }
        notice = end.notice
    }
}

@MainActor
fileprivate final class TaskCompletion {
    private var task: BGTask?
    private var speechSync: UUID?
    var isPending: Bool { task != nil }
    init(_ task: BGTask) { self.task = task }

    func finishSpeech(engine: SyncEngine) {
        guard isPending, !Task.isCancelled else { finish(false); return }
        let id = UUID()
        speechSync = id
        engine.checkAfterSpeech(id: id) { self.finish($0) }
    }

    /// The original expiration handler stays installed through the handoff.
    /// A late expiration must never cancel another scheduler request.
    func expireSpeechSync(engine: SyncEngine) -> Bool {
        guard isPending, let speechSync else { return false }
        engine.expireRefresh(id: speechSync)
        finish(false)
        return true
    }
    func handleSyncExpiration(engine: SyncEngine, id: UUID) {
        task?.expirationHandler = { @Sendable in
            Task { @MainActor in
                guard self.isPending else { return }
                engine.expireRefresh(id: id)
                self.finish(false)
            }
        }
    }
    func finish(_ success: Bool) {
        guard let task else { return }
        self.task = nil
        task.expirationHandler = nil
        task.setTaskCompleted(success: success)
    }
}

@MainActor
final class IPhoneAutomation: KeeperAutomationServices {
    var isInBackground: Bool { UIApplication.shared.applicationState == .background }
    private let refreshID = "com.tinatsntx.pendantkeeper.sync"
    private let idleSyncID = "com.tinatsntx.pendantkeeper.idlesync"
    private weak var syncPolicy: AutoSyncScheduler?
    private var idleSyncQueued = false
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
        syncPolicy = engine.automation
        if #available(iOS 26.0, *) {
            automation.catchUp.register(scheduler, started: {
                automation.startCatchUpIfIdle(engine)
            }, expired: {
                automation.retryBlockedWake(engine)
                automation.stopRecentWork(.expired)
            })
        }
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
                if automation.extendRecentJob(engine: engine, task: task, completion: completion) { return }
                let expiration = ChargingExpiration { completion.finish(false) }
                let job = Task { @MainActor in
                    do {
                        try await automation.onRecentProcessing(engine: engine, deadline: .now + 3 * 60, expiration: expiration)
                        completion.finishSpeech(engine: engine)
                    } catch { completion.finish(false) }
                }
                task.expirationHandler = {
                    job.cancel()
                    // Recognition may take longer to unwind than the expiration
                    // grace period. Request the next wake before releasing iOS.
                    Task { @MainActor in
                        if !completion.expireSpeechSync(engine: engine) { automation.retryBlockedWake(engine) }
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { expiration.endedGracePeriod() }
                }
            }
        }
        scheduler.register(forTaskWithIdentifier: idleSyncID, using: .main) { task in
            MainActor.assumeIsolated {
                guard let task = task as? BGProcessingTask else { task.setTaskCompleted(success: false); return }
                self.idleSyncQueued = false
                let completion = TaskCompletion(task)
                let id = UUID()
                completion.handleSyncExpiration(engine: engine, id: id)
                engine.backgroundRefresh(id: id, idle: true) { completion.finish($0) }
            }
        }
        scheduler.register(forTaskWithIdentifier: refreshID, using: .main) { task in
            MainActor.assumeIsolated {
                guard let task = task as? BGAppRefreshTask else { task.setTaskCompleted(success: false); return }
                let completion = TaskCompletion(task)
                let deadline = ContinuousClock.now.advanced(by: .seconds(22))
                let id = UUID()
                self.refreshQueued = false
                self.setRefreshEnabled(engine.automation?.state.enabled == true)
                completion.handleSyncExpiration(engine: engine, id: id)
                engine.backgroundRefresh(id: id) { success in
                    guard success else { completion.finish(false); return }
                    // Sync finalizes its phase after this callback returns.
                    Task { @MainActor in
                        await automation.useRefreshTime(engine: engine, completion: completion, until: deadline)
                    }
                }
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
                        completion.finishSpeech(engine: engine)
                    } catch { completion.finish(false) }
                }
                task.expirationHandler = {
                    job.cancel()
                    Task { @MainActor in _ = completion.expireSpeechSync(engine: engine) }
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
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: idleSyncID)
            refreshQueued = false
            idleSyncQueued = false
            return
        }
        if !refreshQueued {
            let request = BGAppRefreshTaskRequest(identifier: refreshID)
            request.earliestBeginDate = Date(timeIntervalSinceNow: 5 * 60)
            do {
                try BGTaskScheduler.shared.submit(request)
                refreshQueued = true
            } catch {
                syncPolicy?.noteBackground("App refresh submission failed (\((error as NSError).code))", at: Date())
                NSLog("Keeper background refresh unavailable: %@", error.localizedDescription)
            }
        }
        if !idleSyncQueued, let syncPolicy {
            let request = BGProcessingTaskRequest(identifier: idleSyncID)
            request.requiresExternalPower = false
            request.requiresNetworkConnectivity = false
            let now = Date()
            let earliest = syncPolicy.nextCatchUp(at: now)
            request.earliestBeginDate = earliest
            do {
                try BGTaskScheduler.shared.submit(request)
                idleSyncQueued = true
                syncPolicy.noteBackground("Idle sync requested, eligible in \(Int(earliest.timeIntervalSince(now)))s", at: now)
            } catch {
                syncPolicy.noteBackground("Idle sync submission failed (\((error as NSError).code))", at: now)
            }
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
