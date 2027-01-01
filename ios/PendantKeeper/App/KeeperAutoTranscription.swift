import Foundation
import Observation

/// The range is only a filter for displaying counts. Older recording sessions
/// can occur within a single download. An open newest page is not part of it.
extension SyncOutcome {
    func includesAudio(device: String, session: UInt32, first: UInt32, last: UInt32) -> Bool {
        guard isClean, peripheral?.uuidString == device, let window, received == window.count,
              let stored = window.stored, first <= last, session <= window.session else { return false }
        return last >= stored.first && first <= stored.last
    }
}

/// Only counts and queue events can reach diagnostics. In particular, never
/// forward the queue's raw error strings, recording IDs or transcription text.
struct SpeechProgress: Equatable, Sendable {
    struct Counts: Equatable, Sendable {
        let saved: Int
        let queued: Int
        let inCloud: Int
        let tooShort: Int
        let retryLimit: Int
        var total: Int { saved + queued + inCloud + tooShort + retryLimit }

        var detail: String {
            var items = ["\(queued.formatted()) waiting"]
            if inCloud > 0 { items.append("\(inCloud.formatted()) in iCloud") }
            if tooShort > 0 { items.append("\(tooShort.formatted()) below the minimum length") }
            if retryLimit > 0 { items.append("\(retryLimit.formatted()) reached the retry limit") }
            return items.joined(separator: " · ")
        }

        var diagnostic: String {
            "clips=\(total) saved=\(saved) queued=\(queued) inCloud=\(inCloud) short=\(tooShort) retryLimit=\(retryLimit)"
        }
    }

    let library: Counts?
    let downloadID: UUID?
    let download: Counts?
    let queued: Int
    let recent: Int?
    let lastRun: Date?
    let lastSave: Date?
    let engineUnavailable: Bool
    let hadFailure: Bool

    func counts(for outcome: SyncOutcome?) -> Counts? {
        guard let downloadID, downloadID == outcome?.id else { return nil }
        return download
    }
}

/// Owned by the application delegate. A Bluetooth or protected-data event can
/// deliver work without SwiftUI rendering another frame. Observe again after
/// the mutation, coalescing a burst of changes into one current decision.
@MainActor
final class RecentSpeechObserver {
    struct Work: Equatable {
        enum Access { case ready, betweenClips, blocked }
        let access: Access
        let archive: Int?
        let retry: Int
    }

    static func access(engine: SyncEngine, available: Bool) -> Work.Access {
        // Track the engine's observable lock even when UIKit's synchronous
        // protected-data check (included in available) is false.
        guard engine.protectedDataAvailable, available, engine.archiveReady, engine.recordingDatesComplete,
              !engine.archiveOpening, !engine.exporting, !engine.diskFull, !engine.ioFaulted,
              engine.journalProblem == nil else { return .blocked }
        // A clean replay can read already committed audio without using the
        // link. A real recovery, a new capture, STOP or storage work cannot.
        if engine.localSpeechDuringReplay { return .ready }
        if !engine.linkReadsAllowed { return .betweenClips }
        return engine.recoveryNeeded ? .blocked : .ready
    }

    private var last: Work?
    private let read: @MainActor () -> Work
    private let changed: @MainActor (Work.Access) -> Void

    init(read: @escaping @MainActor () -> Work, changed: @escaping @MainActor (Work.Access) -> Void) {
        self.read = read
        self.changed = changed
        observe()
    }

    private func observe() {
        let current = withObservationTracking { read() } onChange: { [weak self] in
            Task { @MainActor in self?.observe() }
        }
        guard last != current else { return }
        last = current
        changed(current.access)
    }
}

/// One per automatic writer. A processing delivery may extend an existing
/// UIKit assertion. Neither expiry may cancel work still covered by the other.
@MainActor
final class RecentSpeechBudget {
    private var shortExpired = false
    private var processing: ((Bool) -> Void)?
    private var done = false

    func adopt(_ completion: @escaping (Bool) -> Void) -> Bool {
        guard !done, processing == nil, !shortExpired else { return false }
        processing = completion
        return true
    }

    func expireShort() -> Bool {
        shortExpired = true
        return !done && processing == nil
    }

    func expireProcessing() -> Bool {
        guard let completion = processing else { return false }
        processing = nil
        completion(false)
        return shortExpired && !done
    }

    /// Returning to the app can end a processing grant mid-clip. Re-arm
    /// UIKit before the next app switch even if no other observer fires.
    func rearmShort() -> Bool {
        guard shortExpired, processing == nil, !done else { return false }
        shortExpired = false
        return true
    }

    func finish(_ success: Bool) {
        done = true
        let completion = processing
        processing = nil
        completion?(success)
    }
}

/// A blocked speech delivery must not submit an immediate copy of itself.
/// Disk and recovery faults wait for the engine to signal that work can resume.
enum RecentWake: Equatable {
    case process, retryLater, pause

    static let delay: TimeInterval = 15 * 60

    static func decision(fault: Bool, unlocked: Bool, busy: Bool) -> Self {
        if fault { return .pause }
        return unlocked && !busy ? .process : .retryLater
    }
}

/// Continue successful passes in the foreground or under an explicit iOS grant. A deadline with no
/// progress gets one immediate retry so an interrupted clip can yield its turn.
struct RecentSpeechPass {
    let ready: Bool
    let progressed: Bool
    let expired: Bool
    let message: String?
    var drained = false
    var failed = false
    /// A transcript couldn't be saved for lack of space, so the queue can't go on until there is more.
    var outOfSpace = false

    // A large first index can take the whole foreground pass. Give speech
    // its usual window once the index is ready, but never extend an iOS grant.
    static func recognitionDeadline(_ deadline: Date, now: Date, foreground: Bool, systemGrant: Bool) -> Date {
        guard foreground, !systemGrant else { return deadline }
        return max(deadline, now.addingTimeInterval(4 * 60 - 45))
    }

    var requestWake: Bool { ready && (progressed || expired) }

    func continueNow(active: Bool, continued: Bool = false, retried: Bool) -> Bool {
        (active || continued) && ready && (progressed || (expired && !retried))
    }
}

/// How a longer run the owner started came to an end. iOS shows "Task failed" for anything reported as
/// unsuccessful, so a planned pause (a sync, a lock, the owner's Stop) is not reported as a failure.
/// The queue keeps the remaining clips either way.
enum SpeechRunEnd: Equatable {
    enum Pause { case sync, busy, locked, archive, remaining, someFailed, stopped }
    case finished, paused(Pause), expired, failed

    /// How long a run may wait for a sync or storage check before it is paused. iOS ends a run that reports no
    /// progress, and a download can take hours. A quick check that finds nothing new fits within this.
    static let grace: TimeInterval = 30

    /// A run that saved nothing and whose last pass had failing clips is a failure. After real progress it
    /// isn't, but iOS and Today both say that some clips couldn't be transcribed. Those clips stay queued.
    /// A full iPhone stops the queue until there is more space, so that is always a failure.
    static func afterPass(drained: Bool, failed: Bool, outOfSpace: Bool, saved: Int) -> Self {
        if drained { return .finished }
        if outOfSpace { return .failed }
        guard failed else { return .paused(.remaining) }
        return saved == 0 ? .failed : .paused(.someFailed)
    }

    /// Only a lock explains an unreadable file. `deadline` means another automatic writer kept the queue busy.
    static func interrupted(by error: any Error, deadline: Bool, unlocked: Bool) -> Self {
        if deadline { return .paused(.busy) }
        return KeeperTranscriptionScan.explainedByLock(error, locked: !unlocked, lockChanged: false)
            ? .paused(.locked) : .failed
    }

    /// The archive can't be used at all, unlike the short wait during a sync. `fault` is a full iPhone or an
    /// archive or journal error, which needs the owner.
    static func blocked(unlocked: Bool, fault: Bool) -> Self {
        guard unlocked else { return .paused(.locked) }
        return fault ? .failed : .paused(.archive)
    }

    var success: Bool {
        switch self {
        case .finished, .paused: true
        case .expired, .failed: false
        }
    }

    /// What iOS shows for a run that ended early without failing.
    var pausedTitle: String {
        self == .paused(.someFailed) ? "Some clips couldn’t be transcribed" : "Transcription paused"
    }

    var notice: String? {
        let kept = " Saved transcripts are kept. Keeper continues automatically"
        switch self {
        case .finished: return nil
        case .paused(.sync): return "Longer run paused while Keeper syncs or checks storage." + kept + " when that finishes."
        case .paused(.busy): return "Longer run paused because Keeper is already transcribing." + kept + "."
        case .paused(.locked): return "Longer run paused when your iPhone locked." + kept + " after unlock."
        case .paused(.archive): return "Longer run paused while the archive is unavailable." + kept + " when it reopens."
        case .paused(.remaining): return "Longer run finished what it could for now." + kept + " with the remaining clips."
        case .paused(.someFailed): return "Longer run ended. Some clips couldn’t be transcribed." + kept + " with the remaining clips."
        case .paused(.stopped): return "Longer run stopped." + kept + " when it can."
        case .expired: return "iOS ended the longer run." + kept + " when it can."
        case .failed: return "The longer run ran into a problem." + kept + " when it can."
        }
    }
}

@MainActor
enum KeeperChargingRun {
    static func perform(work: () async throws -> Void, needsCharging: () async throws -> Bool,
                        request: () throws -> Void) async throws {
        do { try await work() }
        catch {
            // Retry an inaccessible backlog. Keep the work error if rescheduling also fails.
            if (try? await needsCharging()) != false {
                do { try request() }
                catch { NSLog("Keeper could not reschedule transcription: %@", error.localizedDescription) }
            }
            throw error
        }
        if try await needsCharging() { try request() }
    }
}

/// When a charging run should start. While the only transcription work waits on a temporarily
/// unavailable recognizer, the queue names a later start, so the retry is spaced instead of looping
/// (#36). Otherwise the system picks the time.
@MainActor
final class KeeperChargingStart {
    private var start: Date?

    /// Records the queue's next charging run from `next`, and whether a run is needed at all.
    func needsCharging(_ next: () async throws -> Date?) async throws -> Bool {
        // A check that fails leaves no start, so a retry request never carries an older spaced start.
        start = nil
        start = try await next()
        return start != nil
    }

    /// The earliest start for the request the latest check led to, while it is still in the future.
    func earliest(now: Date = Date()) -> Date? {
        start.flatMap { $0 > now ? $0 : nil }
    }

    /// Whether a charging request asking to start at `earliest` (nil: whenever the system allows) is
    /// submitted while another may already be queued with `queuedEarliest`. Submitting the same
    /// identifier replaces the queued request, so a spaced retry gives way to one that may start sooner,
    /// such as new work an engine can serve now. A request that may start at any time is kept.
    static func submits(queued: Bool, queuedEarliest: Date?, earliest: Date?) -> Bool {
        guard queued else { return true }
        guard let queuedEarliest else { return false }
        return earliest.map { $0 < queuedEarliest } ?? true
    }
}

/// Scheduling and the speech writer use the same automatic scan when they overlap.
/// Never reuse a completed read between jobs or borrow a snapshot from a view or the privacy index.
@MainActor
final class AutomaticSpeechRead<Value: Sendable> {
    @MainActor private final class Flight {
        let id: UUID
        let generation: UInt64
        let task: Task<Value, Error>
        var readers = Set<UUID>()
        init(id: UUID, generation: UInt64, task: Task<Value, Error>) {
            self.id = id
            self.generation = generation
            self.task = task
        }
    }

    private var current: Flight?

    /// A privacy reader may wait for an automatic scan already publishing a
    /// clock. It never lends a view snapshot to the automatic writer.
    func joinIfRunning(generation: UInt64) async -> Bool {
        guard let flight = current, flight.generation == generation, !flight.task.isCancelled else { return false }
        _ = await flight.task.result
        return true
    }

    func read(generation: UInt64, operation: @escaping @MainActor () async throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        let flight: Flight
        if let current, current.generation == generation, !current.task.isCancelled {
            flight = current
        } else {
            let id = UUID()
            let task = Task { @MainActor in
                defer { if self.current?.id == id { self.current = nil } }
                try Task.checkCancellation()
                return try await operation()
            }
            flight = Flight(id: id, generation: generation, task: task)
            current = flight
        }
        let reader = UUID()
        flight.readers.insert(reader)
        defer { release(reader, from: flight) }
        return try await withTaskCancellationHandler {
            let result = await flight.task.result
            try Task.checkCancellation()
            return try result.get()
        } onCancel: {
            Task { @MainActor in self.release(reader, from: flight) }
        }
    }

    private func release(_ reader: UUID, from flight: Flight) {
        guard flight.readers.remove(reader) != nil, flight.readers.isEmpty else { return }
        if current === flight { current = nil }
        flight.task.cancel()
    }
}

/// Automatic transcription always works from its own scan.
@MainActor
enum KeeperTranscriptionScan {
    /// `main`'s lock rule: closed, protected pages can look like a shorter recording, so a scan made
    /// while the iPhone is locked that met an unreadable page is not used.
    static func mayTranscribe(locked: Bool, unreadablePage: Bool) -> Bool {
        !(locked && unreadablePage)
    }

    /// A lock during a scan, or the queue check after it, makes files unreadable until the unlock, which
    /// schedules both again. The owner has nothing to fix, so that error isn't shown. Any other error is.
    nonisolated static func explainedByLock(_ error: any Error, locked: Bool, lockChanged: Bool) -> Bool {
        guard locked || lockChanged else { return false }
        let error = error as NSError
        return (error.domain == NSCocoaErrorDomain && error.code == CocoaError.Code.fileReadNoPermission.rawValue) ||
            (error.domain == NSPOSIXErrorDomain && [Int(EPERM), Int(EACCES)].contains(error.code))
    }

    /// `main`'s refresh: scan, apply `main`'s lock rule, and return this scan's own snapshot. `finish` only
    /// tells the privacy index about the scan (`KeeperMedia.beginScan`); its outcome
    /// (accepted, superseded by a newer scan, or rejected) never changes what transcription sees (review
    /// of 7dd4031, Codex finding 1: transcribing from a newer scan let one that could not read a page
    /// replace a complete transcript). A scan that fails, or that the lock rule refuses, is finished as
    /// failed and never published; a cancelled one is abandoned (left unfinished, it changes nothing).
    static func scan<Snapshot: Sendable, Outcome>(
        read: () async throws -> Snapshot, finish: @MainActor (Snapshot?) -> Outcome,
        locked: () -> Bool, unreadablePage: (Snapshot) -> Bool
    ) async throws -> Snapshot {
        let snapshot: Snapshot
        do {
            snapshot = try await read()
            try Task.checkCancellation()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            _ = finish(nil)
            throw error
        }
        guard mayTranscribe(locked: locked(), unreadablePage: unreadablePage(snapshot)) else {
            _ = finish(nil)
            throw CocoaError(.fileReadNoPermission)
        }
        _ = finish(snapshot)
        return snapshot
    }

    /// `main`'s scheduling after a sync: refresh the queue from the scan, then ask for a charging run if
    /// work remains. Every scan that returns schedules, superseded or not (Codex finding 2).
    static func schedule<Snapshot: Sendable>(
        scan: () async throws -> Snapshot, refreshQueue: (Snapshot) async throws -> Void,
        needsCharging: () async throws -> Bool, request: () throws -> Void
    ) async throws {
        let snapshot = try await scan()
        try await refreshQueue(snapshot)
        try Task.checkCancellation()
        if try await needsCharging() { try request() }
    }
}

/// Lives only inside one continuous speech job. Reuse the writer’s own
/// immutable input while draining more clips from the same archive. A commit,
/// move, lock/unlock, explicit refresh or a new job requires a fresh scan.
@MainActor
final class SpeechJobInput<Value: Sendable> {
    private var saved: (generation: UInt64, readAt: ContinuousClock.Instant, value: Value)?

    func invalidate() { saved = nil }

    func read(generation: () -> UInt64, usable: () -> Bool, now: ContinuousClock.Instant = .now,
              scan: () async throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        let start = generation()
        if let saved, saved.generation == start, usable(), now >= saved.readAt,
           now - saved.readAt < .seconds(15 * 60) { return saved.value }
        saved = nil
        let value = try await scan()
        try Task.checkCancellation()
        if start == generation(), usable() { saved = (start, now, value) }
        return value
    }
}

#if !SWIFT_PACKAGE
@preconcurrency import AVFoundation
@preconcurrency import SoundAnalysis
import PendantAssistant
import PendantAudio
import PendantTranscripts
import UIKit

extension SpeechProgress {
    init(status: AutoTranscriptionStatus) {
        func counts(_ data: TranscriptionCounts) -> Counts {
            Counts(saved: data.saved, queued: data.queued, inCloud: data.inCloud,
                   tooShort: data.tooShort, retryLimit: data.retryLimit)
        }
        self.init(library: status.coverage.map { counts($0.library) },
                  downloadID: status.coverage?.groupID, download: status.coverage.map { counts($0.group) },
                  queued: status.queuedCount, recent: status.recentQueuedCount, lastRun: status.lastRun,
                  lastSave: status.lastTranscribedAt, engineUnavailable: status.engineUnavailableReason != nil,
                  hadFailure: status.lastFailure != nil)
    }
}

/// Own one instance alongside the shared KeeperMedia for the current archive.
@MainActor
final class KeeperAutoTranscription {
    typealias Input = SpeechJobInput<RecordingIndex.Snapshot>
    private let media: KeeperMedia
    private let store: TranscriptStore
    private let queue: AutoTranscriptionQueue
    private let lastDownload: @MainActor () -> SyncOutcome?
    private let requestCharging: @MainActor (_ earliest: Date?) throws -> Void
    private var running = false
    private let chargingStart = KeeperChargingStart()

    init(media: KeeperMedia, requestCharging: @escaping @MainActor (_ earliest: Date?) throws -> Void,
         lastDownload: @escaping @MainActor () -> SyncOutcome? = { nil }) throws {
        let store = try media.openTranscriptStore()
        self.media = media
        self.lastDownload = lastDownload
        self.store = store
        self.queue = OnDeviceTranscriber.automaticQueue(store: store) { TranscriptionLanguageSettings.shared.transcriptionLocale(for: $0) }
        self.requestCharging = requestCharging
    }

    private func downloadGroup(in snapshot: RecordingIndex.Snapshot) -> TranscriptionGroup? {
        guard let download = lastDownload(), download.isClean else { return nil }
        let members = snapshot.recordings.lazy.filter {
            download.includesAudio(device: $0.scope.device, session: $0.scope.session,
                                   first: $0.firstIndex, last: $0.lastIndex)
        }
        // The queue counts only listed recordings, even when the same pages
        // were saved twice under different Bluetooth identifiers.
        return TranscriptionGroup(id: download.id, recordingIDs: Set(members.map(\.id)))
    }

    /// Call after the archive commits a sync. The owner submits its existing charging request.
    func scheduleIfNeeded() async throws -> Bool {
        let queue = queue
        try await KeeperTranscriptionScan.schedule(scan: { try await refresh() },
                                                   refreshQueue: { try await queue.refresh($0.listedRecordings.map(Self.input),
                                                                                           group: self.downloadGroup(in: $0)) },
                                                   needsCharging: { try await needsCharging() }, request: { try requestChargingRun() })
        return await queue.hasReadySpeech
    }

    private func needsCharging() async throws -> Bool {
        let queue = queue
        return try await chargingStart.needsCharging { try await queue.nextChargingRun() }
    }

    private func requestChargingRun() throws {
        try requestCharging(chargingStart.earliest())
    }

    /// The live pass and iOS background deliveries share one writer with the charging pass.
    func runRecent(deadline: Date, expiration: ChargingExpiration?, extended: Bool, input: Input?,
                   mayStartClip: @escaping @MainActor @Sendable () -> Bool,
                   statusChanged: @escaping @MainActor @Sendable (String) -> Void,
                   didSaveClip: @escaping @MainActor @Sendable (Int) -> Void) async throws -> RecentSpeechPass {
        defer { expiration?.finishedReadingArchive() }
        while running {
            guard Date() < deadline else { throw TranscriptionWorkError.deadlineReached }
            try await Task.sleep(for: .milliseconds(250))
        }
        try Task.checkCancellation()
        // The charging writer can hold the queue across a sync start. Do
        // not begin another archive scan until the idle observer retries.
        guard mayStartClip() else {
            return RecentSpeechPass(ready: true, progressed: false, expired: false, message: nil)
        }
        running = true
        defer { running = false }
        let began = Date()
        let since = began.addingTimeInterval(-AutoTranscriptionQueue.recentWindow)
        let before = await queue.completedClips
        let failedBefore = await queue.failedClips
        var expired = false
        do {
            try await process(deadline: deadline, expiration: expiration, recentSince: since, input: input,
                              olderLimit: extended ? 200 : 24, mayStartClip: mayStartClip,
                              statusChanged: statusChanged, didSaveClip: didSaveClip)
        } catch TranscriptionWorkError.deadlineReached {
            expired = true
        }
        try Task.checkCancellation()
        let pending = try await needsCharging()
        if pending { try? requestChargingRun() }
        let status = try await store.autoTranscriptionStatus()
        let progressed = await queue.completedClips != before
        let ready = await queue.hasReadySpeech
        let message: String?
        if status.queuedCount == 0 { message = nil }
        else if let reason = status.engineUnavailableReason { message = reason }
        else if !ready, pending, await queue.hasDeferredSpeech {
            message = "Some clips need a longer session. Keeper will try them while charging."
        }
        else if expired { message = "More audio is waiting for transcription." }
        else if status.lastFailure != nil { message = "Some clips couldn’t be transcribed." }
        else { message = nil }
        return RecentSpeechPass(ready: pending && ready && status.queuedCount > 0 && status.engineUnavailableReason == nil,
                                progressed: progressed, expired: expired, message: message, drained: status.queuedCount == 0,
                                failed: await queue.failedClips != failedBefore,
                                outOfSpace: await queue.isWaitingForSpace())
    }

    /// Cancel the enclosing task from the BGProcessingTask expiration handler.
    func runCharging(deadline: Date, expiration: ChargingExpiration) async throws {
        guard !running else { throw TranscriptionWorkError.alreadyRunning }
        running = true
        defer { running = false }
        try await KeeperChargingRun.perform(work: {
            defer { expiration.finishedReadingArchive() }
            try await withTranscriptionDeadline(deadline) {
                try await self.process(deadline: deadline, expiration: expiration)
            }
        }, needsCharging: { try await needsCharging() }, request: { try requestChargingRun() })
    }

    private func process(deadline: Date, expiration: ChargingExpiration?, recentSince: Date? = nil,
                         input: Input? = nil, olderLimit: Int = 24, mayStartClip: @escaping @MainActor @Sendable () -> Bool = { true },
                         statusChanged: @escaping @MainActor @Sendable (String) -> Void = { _ in },
                         didSaveClip: @escaping @MainActor @Sendable (Int) -> Void = { _ in }) async throws {
        let snapshot: RecordingIndex.Snapshot
        if let input {
            // A new name may have arrived after the previous pass. The
            // replacement guard applies even if this job can reuse its scan.
            try await KeeperSpeakers.shared.placeOlderLabels()
            snapshot = try await input.read(generation: { KeeperArchive.privacyGeneration },
                usable: { mayStartClip() && KeeperMedia.isUnlocked && media.privacyIndex.current != nil },
                scan: { try await refresh() })
        } else {
            snapshot = try await refresh()
        }
        // All later input is a local file read. Neither recognition nor summaries
        // enter the archive or an NSFileCoordinator accessor.
        expiration?.finishedReadingArchive()
        // A Bluetooth sync can start while an index scan is finishing.
        // Recheck before queue work. The queue checks again at WAV export.
        guard mayStartClip() else { return }
        statusChanged("Checking which recordings need transcripts…")
        let recordings = snapshot.listedRecordings.map(Self.input)
        let group = downloadGroup(in: snapshot)
        let byID = Dictionary(uniqueKeysWithValues: snapshot.recordings.map { ($0.id, $0) })
        let index = media.index
        let summarizer = DailySummarizer()
        // A charging wake can be the first chance to recognize the latest hour.
        // Repair interrupted notes before the older backlog can consume the rest.
        let hour = Date().addingTimeInterval(-3600)
        let speechDeadline = RecentSpeechPass.recognitionDeadline(deadline, now: Date(),
            foreground: UIApplication.shared.applicationState == .active, systemGrant: expiration != nil || recentSince == nil)
        func recognize(until end: Date, recover: Bool = false) async throws {
            try await queue.run(recordings, deadline: end, recentSince: recentSince, olderLimit: olderLimit,
                                chargingPrioritySince: recentSince == nil ? hour : nil, group: group, recoverOneDeferred: recover,
                                beforeChargingBacklog: { [store] in try await summarizer.regenerateChangedDays(in: store) },
                                mayStartClip: {
                                    guard await mayStartClip() else { return false }
                                    if !recover { return true }
                                    return await MainActor.run { Self.canTryLongClip }
                                }, didSaveClip: { await didSaveClip($0) },
                                afterCommit: { transcript, url in
                guard let recording = byID[transcript.recordingID], recording.hasTrustedDate,
                      await mayStartClip(), await MainActor.run(body: { KeeperMedia.isUnlocked }) else { return }
                let changed = try? await Self.background {
                    LocalPlaybackProbe.check(transcript, recording: recording, wav: url)
                }
                if changed == true {
                    await MainActor.run { NotificationCenter.default.post(name: .keeperPlaybackChanged, object: nil) }
                }
            }) { id in
                try Task.checkCancellation()
                guard let recording = byID[id], !recording.inICloudDrive else { throw CocoaError(.fileReadNoSuchFile) }
                await statusChanged("Preparing audio for transcription…")
                let url = try await Self.background { try index.exportLocalWAV(recording) }
                try Task.checkCancellation()
                await statusChanged("Transcribing speech on this iPhone…")
                return url
            }
        }
        try await recognize(until: speechDeadline)
        // A charging wake is discretionary. Use one longer attempt for
        // previously interrupted audio while the app is actually open.
        // Never extend a background grant or block any newer, ready speech.
        if recentSince != nil, expiration == nil, Self.canTryLongClip, mayStartClip(),
           await queue.hasDeferredSpeech, !(await queue.hasReadySpeech), !(await queue.isWaitingForSpace()) {
            try Task.checkCancellation()
            try await recognize(until: Date().addingTimeInterval(8 * 60), recover: true)
        }
        if recentSince == nil { try await summarizer.regenerateChangedDays(in: store) }
    }

    private static var canTryLongClip: Bool {
        UIApplication.shared.applicationState == .active && KeeperMedia.isUnlocked &&
        !ProcessInfo.processInfo.isLowPowerModeEnabled &&
        ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
    }

    private func refresh() async throws -> RecordingIndex.Snapshot {
        // Every automatic replacement of a transcript follows a refresh.
        try await KeeperSpeakers.shared.placeOlderLabels()
        // A commit, move, lock or unlock separates readers, even within one sync.
        let generation = KeeperArchive.privacyGeneration
        return try await media.automaticScans.read(generation: generation) { try await self.scanArchive() }
    }

    private func scanArchive() async throws -> RecordingIndex.Snapshot {
        let media = self.media
        let index = media.index
        let scanID = UUID()
        media.speechScanID = scanID
        media.speechPagesChecked = 0
        defer {
            if media.speechScanID == scanID {
                media.speechScanID = nil
                media.speechPagesChecked = nil
            }
        }
        let scan = try await KeeperTranscriptionScan.scan(
            read: {
                try await Self.background {
                    let snapshot = try index.refresh(progress: { count in
                        Task { @MainActor in
                            guard media.speechScanID == scanID else { return }
                            media.speechPagesChecked = max(media.speechPagesChecked ?? 0, count)
                        }
                    })
                    try Task.checkCancellation()
                    return KeeperMedia.AudioScan(snapshot)
                }
            }, finish: media.beginScan(),
            locked: { !UIApplication.shared.isProtectedDataAvailable },
            unreadablePage: { $0.snapshot.issues.contains { $0.reason == .unreadablePage } })
        let snapshot = scan.snapshot
        media.update(snapshot)
        return snapshot
    }

    nonisolated static func input(_ recording: Recording) -> TranscriptionRecording {
        TranscriptionRecording(id: recording.id, start: recording.start, duration: recording.duration,
                               firstPage: recording.firstIndex, lastPage: recording.lastIndex,
                               pageCount: recording.pageCount,
                               inICloudDrive: recording.inICloudDrive,
                               wallClockAt: { recording.transcriptDate(at: $0) })
    }

    private nonisolated static func background<T: Sendable>(
        _ operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let worker = Task.detached(priority: .utility, operation: operation)
        return try await withTaskCancellationHandler {
            return try await worker.value
        } onCancel: { worker.cancel() }
    }
}

extension Notification.Name {
    static let keeperPlaybackChanged = Notification.Name("keeper.playbackChanged")
}

/// The WAV is the existing on-device transcription input. No recording session,
/// microphone, player state, remote model, file export or offloaded audio fetch.
final class LocalPlaybackProbe: NSObject, SNResultsObserving {
    private let lock = NSLock()
    private var observed = MeetingSignal.SoundEvidence()
    private var results = 0
    private var failed = false
    private let finished = DispatchSemaphore(value: 0)

    // Label sets can differ by OS. A device without a dedicated media label
    // only samples ambiguous host cues. Music by itself never suppresses speech.
    private static let hasDirectLabel: Bool = {
        guard let request = try? SNClassifySoundRequest(classifierIdentifier: .version1) else { return false }
        return request.knownClassifications.contains { ["television", "tv", "radio", "television_sound"].contains($0) }
    }()

    func request(_ request: any SNRequest, didProduce result: any SNResult) {
        guard let result = result as? SNClassificationResult else { return }
        let time = result.timeRange.start.seconds
        guard time.isFinite, (0..<10).contains(time) else { return }
        lock.withLock {
            results += 1
            for item in result.classifications.prefix(4) {
                observed.observe(item.identifier, confidence: item.confidence, second: Int(time))
            }
        }
    }

    func request(_ request: any SNRequest, didFailWithError error: any Error) {
        lock.withLock { failed = true }
        finished.signal()
    }

    func requestDidComplete(_ request: any SNRequest) {
        finished.signal()
    }

    /// Called on the detached speech worker. A stream can deliver its final
    /// observations after the last buffer. A failed or late result is no vote.
    static func evidence(in buffer: AVAudioPCMBuffer) throws -> MeetingSignal.SoundEvidence? {
        guard !Task.isCancelled, buffer.frameLength > 0 else { return nil }
        let sample = LocalPlaybackProbe()
        let analyzer = SNAudioStreamAnalyzer(format: buffer.format)
        let request = try SNClassifySoundRequest(classifierIdentifier: .version1)
        request.overlapFactor = 0
        try analyzer.add(request, withObserver: sample)
        analyzer.analyze(buffer, atAudioFramePosition: 0)
        analyzer.completeAnalysis()
        return withExtendedLifetime(analyzer) {
            guard sample.finished.wait(timeout: .now() + 1) == .success, !Task.isCancelled else { return nil }
            return sample.lock.withLock { sample.failed || sample.results == 0 ? nil : sample.observed }
        }
    }

    static func check(_ transcript: Transcript, recording: Recording, wav: URL) -> Bool {
        guard !Task.isCancelled, wav.isFileURL, !ProcessInfo.processInfo.isLowPowerModeEnabled,
              ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue else { return false }
        var windows: [DateInterval] = []
        var probes = 0
        for segment in transcript.segments {
            guard !Task.isCancelled else { return false }
            guard probes < 3 else { break }
            guard segment.startOffset.isFinite, segment.startOffset >= 0,
                  segment.startOffset < recording.duration, segment.endOffset.isFinite,
                  segment.endOffset > segment.startOffset,
                  hasDirectLabel || MeetingSignal.needsPlaybackEvidence(segment.text) else { continue }
            probes += 1
            do {
                let file = try AVAudioFile(forReading: wav)
                let format = file.processingFormat
                let rate = format.sampleRate
                guard rate.isFinite, (8_000...192_000).contains(rate), file.length > 0,
                      segment.startOffset < Double(file.length) / rate else { continue }
                file.framePosition = AVAudioFramePosition(max(0, segment.startOffset - 2) * rate)
                let frames = AVAudioFrameCount(min(6 * rate, Double(file.length - file.framePosition)))
                guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { continue }
                try file.read(into: buffer, frameCount: frames)
                if try evidence(in: buffer)?.supportsPlayback(segment.text) == true {
                    let start = recording.transcriptDate(at: segment.startOffset)
                    let duration = min(30, segment.endOffset - segment.startOffset)
                    windows.append(DateInterval(start: start, duration: duration))
                }
            } catch { continue }
        }
        guard !Task.isCancelled else { return false }
        return PlaybackTimes.replaceDetections(for: recording.start, with: windows)
    }
}
#endif
