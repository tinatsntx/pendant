import Foundation
import Observation
import PendantAssistant
import PendantAudio
import PendantAudioUI
import PendantConversations
import PendantCore
import PendantModels
import PendantTranscripts
import PendantTranscriptsUI
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

@MainActor
@Observable
final class KeeperMedia: ArchiveConsumer {
    let index: RecordingIndex
    let recordingLibrary = RecordingLibraryLoad()
    let automaticScans = AutomaticSpeechRead<RecordingIndex.Snapshot>()
    private let transcriptDirectory: URL
    private(set) var transcripts: TranscriptStore?
    private(set) var refreshID = 0
    /// A privacy scan may finish without adding a transcript or changing the
    /// recording library. Wake readers that could previously show only dates.
    private(set) var privacyReadyRevision = 0
    private(set) var hasIndexed = false
    var speechScanID: UUID?
    var speechPagesChecked: Int?
    private(set) var audioByDay: [String: RecordingDayCoverage] = [:]
    private(set) var latestRecordingStart: Date?
    private var recordings: [String: Recording] = [:]
    private(set) var undated: [Recording] = []
    /// The privacy index (`KeeperPrivacy.archiveIndex`). Scans tell it how they ended so it can judge
    /// Private days; it never changes which recordings a list, Transcribe or scheduling sees: each of
    /// them uses its own scan, as on `main` (review of 808ec7d, Codex finding 1).
    let privacyIndex: ArchivePageIndex

    init(library: KeeperArchive) throws {
        let support = library.root.deletingLastPathComponent()
        let audio = support.appending(path: "Derived Audio", directoryHint: .isDirectory)
        try Self.prepare(audio)
        // Kept beside the Private marks, in the iPhone's backup.
        let bluetoothIDs = BluetoothIDOrder(file: support.appending(path: "Assistant Library/bluetooth-ids.json"))
        index = try RecordingIndex(archive: library.archive, derivedRoot: audio, bluetoothIDs: bluetoothIDs)
        transcriptDirectory = support.appending(path: "Transcript Library", directoryHint: .isDirectory)
        privacyIndex = KeeperPrivacy.shared?.archiveIndex
            ?? ArchivePageIndex(archiveGeneration: { KeeperArchive.privacyGeneration }, requiresTrustedDates: true)
        library.addConsumer(self)
        Self.active = self
    }

    /// The media for the open archive, if any, so a hand-off or Shortcut can bring the privacy index up
    /// to date (`ensurePrivacyIndex`).
    private(set) weak static var active: KeeperMedia?
    /// Opens the shared archive and its media, waiting for an open already under way, as a cold-launch
    /// charging wake does (`KeeperAutomation.openMedia`). Set at launch.
    static var opener: (@MainActor () async throws -> KeeperMedia)?
    /// Join an ongoing archive upgrade before timing the privacy check. A
    /// cancelled wake stops waiting, but never cancels the shared upgrade.
    static var waitForArchiveUpdate: (@MainActor () async throws -> Void)?

    func openTranscriptStore() throws -> TranscriptStore {
        if let transcripts { return transcripts }
        // One store per process, shared with the Shortcuts actions and the Private marks.
        let store = try KeeperTranscripts.store(at: transcriptDirectory)
        transcripts = store
        return store
    }

    private static func prepare(_ directory: URL) throws {
        try SyncJournalStore.prepare(directory, policy: IPhoneFilePolicy())
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUnlessOpen],
                                              ofItemAtPath: directory.path)
    }

    func archiveDidChange(archive: KeeperArchive) {
        // The privacy index already went stale when the archive changed (`KeeperArchive.privacyGeneration`
        // moves at each commit, before anyone is told), so a scan started since stays current.
        recordingLibrary.invalidate()
        refreshID += 1
    }

    func update(_ snapshot: RecordingIndex.Snapshot) {
        recordings = Dictionary(uniqueKeysWithValues: snapshot.recordings.map { ($0.id, $0) })
        undated = snapshot.recordings.filter { !$0.hasTrustedDate }.sorted { $0.id < $1.id }
        audioByDay = snapshot.audioByDay
        latestRecordingStart = snapshot.recordings.first?.calendarStart
        hasIndexed = true
    }

    /// Whether the iPhone is unlocked now.
    static var isUnlocked: Bool {
        #if canImport(UIKit)
        UIApplication.shared.isProtectedDataAvailable
        #else
        true
        #endif
    }

    /// Counts locks and unlocks (`protectedDataChanged`), so a scan that spans one is rejected even if
    /// the iPhone is unlocked again by the time it ends.
    private(set) static var protectedDataChanges = 0

    /// Call synchronously when the iPhone locks or unlocks, before anything else hears of it: pages
    /// become readable or unreadable, so an earlier scan may have missed some. Moves the archive's
    /// generation and with it the privacy epoch (`KeeperArchive.archiveChanged`).
    static func protectedDataChanged() {
        protectedDataChanges += 1
        KeeperSpeakers.shared.lock()
        KeeperArchive.archiveChanged()
        active?.recordingLibrary.invalidate()
    }

    /// Build the page clock beside the background scan. Constructing and
    /// sorting hundreds of thousands of page spans cannot occupy the UI thread.
    struct AudioScan: Sendable {
        let snapshot: RecordingIndex.Snapshot
        let clock: ArchivePageClock
        nonisolated init(_ snapshot: RecordingIndex.Snapshot) {
            self.snapshot = snapshot
            clock = KeeperMedia.pageClock(snapshot)
        }
    }

    /// Call before a scan of the archive starts, for the privacy index only. Returns what to call when it
    /// ends, with its snapshot or with nil when it failed; that says how the index took it
    /// (`ArchivePageIndex.finish`). A cancelled scan is abandoned instead: the caller does not call it.
    /// It is accepted only when it read to the end with the iPhone unlocked from start to end, with no
    /// lock or unlock between, no newer scan published or failed first, and no archive change while it
    /// ran. Pages it could not read do not reject it: the privacy index records them, and only
    /// transcripts that touch them are refused. The outcome only says whether the scan was published to
    /// the privacy index: the caller always goes on with its own snapshot, as on `main`.
    func beginScan() -> @MainActor (AudioScan?) -> ArchivePageIndex.ScanOutcome {
        let startedUnlocked = Self.isUnlocked
        let changesAtStart = Self.protectedDataChanges
        let index = privacyIndex
        let scan = index.beginScan()
        return { [weak self] result in
            let unlockedThroughout = startedUnlocked && Self.isUnlocked && Self.protectedDataChanges == changesAtStart
            let wasMissing = index.current == nil
            let outcome = index.finish(scan, clock: result?.clock, unlockedThroughout: unlockedThroughout)
            if wasMissing && outcome == .accepted { self?.privacyReadyRevision &+= 1 }
            return outcome
        }
    }

    /// Every page's wall-clock span in a snapshot, and the pages it could not use, for the privacy index.
    nonisolated static func pageClock(_ snapshot: RecordingIndex.Snapshot) -> ArchivePageClock {
        ArchivePageClock(pages: snapshot.recordings.flatMap { recording in
            recording.pageSpans.map {
                ArchivePageClock.Page(device: recording.scope.device, session: recording.scope.session,
                                      epoch: recording.scope.epoch, page: $0.page, span: $0.span)
            }
        }, unreadable: problemPages(snapshot), unknownDates: snapshot.recordings.compactMap {
            $0.hasTrustedDate ? nil : RecordingRange.pages(device: $0.scope.device, session: $0.scope.session,
                                                            epoch: $0.scope.epoch, first: $0.firstIndex, last: $0.lastIndex)
        }, sameAudio: SameAudio(snapshot.samePages.map {
            SameAudio.Run(pages: .pages(device: $0.devices[0], session: $0.session, epoch: $0.epoch, first: $0.first, last: $0.last),
                          devices: $0.devices)
        }))
    }

    /// The pages a snapshot reports a problem with, any problem, as whole-page ranges.
    nonisolated static func problemPages(_ snapshot: RecordingIndex.Snapshot) -> [RecordingRange] {
        snapshot.issues.map {
            RecordingRange.pages(device: $0.scope.device, session: $0.scope.session, epoch: $0.scope.epoch,
                                 first: $0.indices.lowerBound, last: $0.indices.upperBound)
        }
    }

    /// How long a hand-off or Shortcut waits for the archive to open on a cold launch.
    static let archiveOpenTimeout: Duration = .seconds(20)

    /// Scans the archive now if the privacy index is not current, as automatic transcription does,
    /// first waiting for the archive to open if Keeper was just launched (a Shortcut run by an
    /// automation). Read-only. Called before a hand-off or a Shortcut is composed or released while a
    /// day is marked. The action is refused afterwards only if the archive did not open in time, the
    /// iPhone is locked, or the scan failed (`PrivacyIndexRefresh`).
    static func ensurePrivacyIndex() async {
        guard let index = KeeperPrivacy.shared?.archiveIndex else { return }
        if index.current == nil {
            do {
                try await waitForArchiveUpdate?()
                try Task.checkCancellation()
            } catch { return }
        }
        _ = await PrivacyIndexRefresh.ensure(index: index, timeout: archiveOpenTimeout,
                                             open: { try await openForPrivacy() }, scan: { await scanForPrivacy() })
    }

    /// Waits for the archive to be ready to read, even when its media is already open (a launch while
    /// locked opens the media before the ledger can be read): the opener waits for the archive as a
    /// charging wake does (`SyncEngine.archiveForProcessing`), within `ensurePrivacyIndex`'s timeout.
    private static func openForPrivacy() async throws {
        guard let opener else {
            if active != nil { return }
            throw KeeperArchiveError.notIndexed
        }
        _ = try await opener()
    }

    private static func scanForPrivacy() async {
        guard let media = active else { return }
        _ = await media.automaticScans.joinIfRunning(generation: KeeperArchive.privacyGeneration)
        guard !Task.isCancelled, media.privacyIndex.current == nil else { return }
        let finish = media.beginScan()
        let index = media.index
        let worker = Task.detached(priority: .userInitiated) { try AudioScan(index.refresh()) }
        do {
            let snapshot = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
            _ = finish(snapshot)
        } catch is CancellationError {
            // Abandoned, not failed: an unfinished scan changes nothing.
        } catch {
            _ = finish(nil)
        }
    }

    func includesCalendarStart(_ date: Date) -> Bool {
        recordings.values.contains { $0.calendarStart == date }
    }

    func recording(id: String) -> Recording? { recordings[id] }
}

struct KeeperLibraryTab: View {
    enum Section { case today, recordings }
    private enum Destination: Hashable {
        case search(String)
        case searchHit(String, TimeInterval)
        case passage(recordingID: String, offset: TimeInterval)
        /// Today's Starred list (phase 3b-2).
        case starred
        /// The running pause and the finished ones.
        case pauses
    }

    let section: Section
    @Environment(SyncEngine.self) private var engine
    @Environment(KeeperAutomation.self) private var automation
    @Environment(KeeperNavigation.self) private var navigation
    @Environment(\.scenePhase) private var scenePhase
    @State private var path = NavigationPath()
    @State private var aiState = KeeperAIState.shared
    /// Imported Limitless history (phase 6a-2): its days join Today's list, and its pages go on Today's stack.
    @State private var history = KeeperHistory.shared
    @State private var handoff: HandoffRequest?
    /// What Today says about its last pull (`TodayPullTracker`).
    @State private var pull = TodayPullTracker()
    @State private var savedStore: TranscriptStore?

    init(section: Section) { self.section = section }

    private var mayReadSavedLibrary: Bool {
        section == .today && engine.protectedDataAvailable && engine.libraryProblem == nil &&
        !engine.ioFaulted && !engine.diskFull && !engine.archiveStoppedForProtection &&
        !engine.archivePausedUnlocked && !engine.recoveringArchive && !engine.showsRecordingUpdate
    }

    var body: some View {
        NavigationStack(path: $path) {
            let media = automation.media
            let libraryStore = media?.transcripts ?? (mayReadSavedLibrary ? savedStore : nil)
            if media != nil || (section == .today && libraryStore != nil) {
                root(media, store: libraryStore)
                    .navigationDestination(for: Destination.self) { destination in
                        switch destination {
                        case let .search(query):
                            if let store = libraryStore {
                                TranscriptSearchView(store: store, query: query, onSelect: { id, offset in
                                    path.append(Destination.searchHit(id, offset))
                                }, recordingDate: { media?.recording(id: $0)?.calendarStart }) { query, _ in
                                    if KeeperFeatures.transcriptExport {
                                        AskAppsMenu(selection: .search(query: query))
                                    }
                                }
                                .navigationTitle("Search Transcripts")
                            } else {
                                transcriptsUnavailable
                            }
                        case let .passage(id, offset):
                            KeeperPassageDestination(recordingID: id, offset: offset)
                        case let .searchHit(id, offset):
                            if media?.hasIndexed != true, let store = libraryStore {
                                SavedSearchPassage(store: store, id: id, offset: offset)
                            } else {
                                KeeperPassageDestination(recordingID: id, offset: offset)
                            }
                        case .starred:
                            StarredPassagesView(privacyRevision: aiState.privacyRevision, onSelect: openPassage)
                        case .pauses:
                            PausesView()
                        }
                    }
                    // Today's Recaps (phase 4b-2): history, an entry, schedules, and from an entry a cited passage
                    // (built only by `RecapRoute.playing`) or the transcript search a prompt no model answered offers.
                    .navigationDestination(for: RecapRoute.self) { route in
                        switch route {
                        case let .passage(id, offset):
                            KeeperPassageDestination(recordingID: id, offset: offset)
                        case let .search(words):
                            if let store = libraryStore {
                                TranscriptSearchView(store: store, query: words, onSelect: openPassage)
                                    .navigationTitle("Search Transcripts")
                            } else {
                                transcriptsUnavailable
                            }
                        case .history, .entry, .schedules:
                            RecapPage(route: route)
                        }
                    }
                    // Today's Limitless history (phase 6a-2): the history, a day and an entry, read-only.
                    .limitlessHistoryPages()
            } else {
                KeeperLibraryUnavailable()
                    .pauseBar(shown: section == .today)
            }
        }
        // Open the existing transcript library independently of the raw page
        // scan. Never create a second store, or read through a failed recovery.
        .task(id: mayReadSavedLibrary && scenePhase == .active) {
            guard mayReadSavedLibrary, scenePhase == .active, automation.media == nil,
                  KeeperMedia.isUnlocked else { savedStore = nil; return }
            let existing = await Task.detached(priority: .userInitiated) {
                try? KeeperTranscripts.existingTimelineStore()
            }.value
            guard !Task.isCancelled, mayReadSavedLibrary, KeeperMedia.isUnlocked, automation.media == nil else { return }
            savedStore = existing
        }
        .onChange(of: scenePhase) { _, phase in
            // A Shortcut may have saved an AI note while Keeper was in the background. Both library tabs
            // share one state, so only Today's tab reloads it, once per resume.
            if phase == .active, section == .today { aiState.reload() }
        }
        .onChange(of: engine.phase) { old, new in
            guard section == .today else { return }
            // `message` is the attempt's own outcome; the idle hint that follows it may already be maintenance's.
            pull.phaseChanged(wasIdle: old == .idle, isIdle: new == .idle, message: engine.message)
        }
        .onChange(of: engine.syncWaitsForExport) { _, waiting in
            guard section == .today, !waiting else { return }
            pull.exportWaitEnded(idle: engine.phase == .idle, journalProblem: engine.journalProblem,
                                 dropped: engine.keptTapDropped, message: engine.message)
        }
        // Transcript export is off in this release: no hand-off can be presented, and the sheet would
        // only say so (`KeeperFeatures.transcriptExport`).
        .environment(\.presentHandoff, presentHandoff)
        .sheet(item: $handoff) { request in
            if KeeperFeatures.transcriptExport {
                NavigationStack { HandoffSheet(target: request.target, selection: request.selection) }
            } else {
                Text(HandoffRefusal.turnedOff.message).padding()
            }
        }
    }

    /// Opens the hand-off sheet; nil while transcript export is off, so no hand-off can be presented.
    private var presentHandoff: (@MainActor @Sendable (HandoffRequest) -> Void)? {
        guard KeeperFeatures.transcriptExport else { return nil }
        return { [binding = $handoff] request in binding.wrappedValue = request }
    }

    @ViewBuilder private func root(_ media: KeeperMedia?, store: TranscriptStore?) -> some View {
        switch section {
        case .today:
            if let store {
                // Extra days: those with AI notes, and those with imported Limitless history in Today's own zone
                // (phase 6a-2), including days with no Keeper recordings. A search lists the days whose notes or
                // history hold the phrase; each index is searched apart.
                TodayView(store: store, onSelectPassage: openPassage, extraDays: { [store] phrase in
                    async let notes = KeeperAIState.noteDays(phrase)
                    let historyDays = await KeeperHistory.days(matching: phrase, zone: store.timeZone)
                    return Array(Set(await notes).union(historyDays))
                }, extrasRevision: aiState.revision &+ history.revision, pullToSync: pullToSync, syncStatus: todaySyncStatus,
                          openDay: { path.append($0) },
                          cards: TodayCards(loader: KeeperAutomation.todayCards(store: store),
                                            privacyRevision: aiState.privacyRevision, privacyReadable: aiState.privacyReadable),
                          searchTranscripts: { path.append(Destination.search($0)) },
                          recent: { AnyView(Group {
                              RecentConversations(store: store, refresh: media?.refreshID ?? -1)
                              TodayAskEntry(privacyRevision: aiState.privacyRevision, openStarred: { path.append(Destination.starred) },
                                            openHistory: { path.appendLimitlessHistory() },
                                            openRecaps: { path.append(RecapRoute.history) })
                              if let media, !media.undated.isEmpty {
                                  SwiftUI.Section(Recording.unknownDateLabel) {
                                      NavigationLink {
                                          List(media.undated) { recording in
                                              NavigationLink {
                                                  KeeperRecordingDetail(recording: recording, index: media.index, transcripts: store)
                                              } label: {
                                                  Label("Private · Page \(recording.firstIndex)", systemImage: "lock")
                                              }
                                          }
                                          .navigationTitle(Recording.unknownDateLabel)
                                      } label: {
                                          Label("Private recordings", systemImage: "lock")
                                      }
                                  }
                              }
                          }) },
                          savedDay: { day in
                              AnyView(RecentConversations(store: store, refresh: media?.refreshID ?? -1, earlierDay: day))
                          },
                          listedDayAccessory: { listed in
                    KeeperDayAccessory(listed: listed)
                    HistoryDaySection(day: listed.day)
                }, notesOnlyDay: { day in
                    // A day listed only for its AI notes or its imported Limitless history shows just those
                    // (`TodayListing.content`): its history appears as a link to that day's history page.
                    AINotesSection(day: day)
                    HistoryDaySection(day: day)
                })
                .navigationDestination(for: MeetingRoute.self) { route in
                    MeetingDetail(store: store, route: route, play: openPassage)
                        .id(route)
                }
                .navigationDestination(for: ConversationDayRoute.self) { date in
                    List { RecentConversations(store: store, refresh: media?.refreshID ?? -1, earlierDay: date.day) }
                        .navigationTitle("Conversations")
                }
                // A running privacy interval always has a visible way to resume.
                .safeAreaInset(edge: .top, spacing: 0) {
                    PauseBar(openPauses: { path.append(Destination.pauses) })
                }
                // A recap alert's tap (`KeeperNavigation.openRecaps`): its pages go on top of whatever Today shows,
                // so nothing open there, such as an unsaved schedule edit, is thrown away. Taken once.
                .onChange(of: navigation.recapRequest, initial: true) { _, _ in
                    guard let pages = navigation.takeRecapRequest() else { return }
                    for page in pages { path.append(page) }
                }
            } else {
                transcriptsUnavailable
                    .pauseBar(shown: true)
            }
        case .recordings:
            if let media {
                RecordingsView(index: media.index, refreshID: media.refreshID, load: media.recordingLibrary,
                               onRefresh: media.update) { recording, index in
                    KeeperRecordingDetail(recording: recording, index: index, transcripts: media.transcripts)
                }
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        NavigationLink(value: Destination.search("")) {
                            Label("Search", systemImage: "magnifyingglass")
                        }
                        .disabled(media.transcripts == nil)
                    }
                }
            }
        }
    }

    private var transcriptsUnavailable: some View {
        ContentUnavailableView("Transcripts Unavailable", systemImage: "exclamationmark.circle",
                               description: Text(automation.problem ?? "Open Pendant › Archive to retry."))
    }

    /// Today's pull: the same `syncNow` as the Sync tab's button, under that button's guards (`TodayPullToSync`).
    private func pullToSync() async {
        switch TodayPullToSync.decide(idle: engine.phase == .idle, canSync: engine.canSync) {
        case .start:
            // What `syncNow` reports it did. Arguments run in order: `syncNow` first, then the journal problem it
            // reported, if any (it reports one before anything else).
            pull.afterSyncNow(engine.syncNow(), journalProblem: engine.journalProblem)
        case .busy:
            pull.joinedRunningSync()
        case .unavailable:
            pull.couldNotStart(engine.libraryProblem ?? TodayPullToSync.unavailableNote)
        }
    }

    /// Only a deliberate pull needs a progress strip. Routine sync belongs in Pendant (`TodayPullTracker.status`).
    private var todaySyncStatus: String? {
        guard pull.awaitingOutcome || pull.note != nil else { return nil }
        if let status = engine.todayTransferStatus { return status }
        return pull.status(idle: engine.phase == .idle, choosing: engine.phase == .choosing, canSync: engine.canSync,
                           exportWaiting: engine.syncWaitsForExport, engineStatus: engine.syncStatusMessage)
    }

    private func openPassage(_ id: String, _ offset: TimeInterval) {
        path.append(Destination.passage(recordingID: id, offset: offset))
    }
}

/// Why the recording library isn't open, with its recovery step, or a spinner while it opens: the Today and
/// Recordings tabs' screen, and the one a passage opened from Ask or the Starred list shows (review round 1 of
/// PR #60, F8), so an archive that can't open never leaves an endless "Loading recordings".
struct KeeperLibraryUnavailable: View {
    @Environment(SyncEngine.self) private var engine
    @Environment(KeeperAutomation.self) private var automation

    var body: some View {
        if engine.recoveringArchive {
            ProgressView("Recovering recording archive…")
        } else if engine.ioFaulted {
            ContentUnavailableView {
                Label("Archive Needs Recovery", systemImage: "exclamationmark.triangle")
            } description: {
                Text(engine.libraryProblem ?? "The archive stopped after an earlier storage error. Tap Recover archive to verify and reopen your recordings.")
            } actions: {
                Button("Recover archive") { engine.retryArchivePreparation() }
                    .buttonStyle(.borderedProminent)
            }
        } else if engine.diskFull {
            ContentUnavailableView {
                Label("iPhone Storage Full", systemImage: "externaldrive.badge.exclamationmark")
            } description: {
                Text(engine.libraryProblem ?? "Free space on this iPhone, then retry opening your recording archive.")
            } actions: {
                Button("Retry after freeing space") { engine.retryArchivePreparation() }
                    .buttonStyle(.borderedProminent)
            }
        } else if engine.archiveStoppedForProtection {
            ContentUnavailableView {
                Label("Archive Stopped", systemImage: "exclamationmark.triangle")
            } description: {
                Text("The archive stopped to protect your recordings. Do not delete Keeper. Open Pendant → Archive for details.")
            }
        } else if engine.archivePausedUnlocked {
            ContentUnavailableView {
                Label("Archive Paused", systemImage: "pause.circle")
            } description: {
                Text("Protected storage paused while opening the archive. Tap below to retry.")
            } actions: {
                Button("Retry opening archive") { engine.retryArchivePreparation() }
                    .buttonStyle(.borderedProminent)
            }
        } else if let problem = engine.libraryProblem ?? automation.problem {
            ContentUnavailableView {
                Label("Library Unavailable", systemImage: "exclamationmark.circle")
            } description: {
                Text(problem)
            } actions: {
                Button("Retry") {
                    if engine.archiveRetryLabel != nil { engine.retryArchivePreparation() }
                    else if let library = engine.library { automation.schedule(in: library) }
                }
            }
        } else {
            ProgressView(engine.archiveSetupMessage ?? "Opening library")
        }
    }
}

/// Explicit local transcript search can be read while playback is still
/// indexing. Never substitute this text for a checked recording or an AI source.
private struct SavedSearchPassage: View {
    let store: TranscriptStore
    let id: String
    let offset: TimeInterval
    @State private var segments: [TranscriptSegment] = []
    @State private var match: Int?
    @State private var failed = false

    var body: some View {
        Group {
            if let match {
                ScrollViewReader { reader in
                    List(segments.indices, id: \.self) { position in
                        let line = segments[position]
                        VStack(alignment: .leading, spacing: 5) {
                            Text(Duration.seconds(line.startOffset).formatted(.time(pattern: .hourMinuteSecond)))
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            Text(verbatim: line.text).lineSpacing(4)
                        }
                        .listRowBackground(position == match ? Color.accentColor.opacity(0.12) : Color.clear)
                    }
                    .onAppear { reader.scrollTo(match, anchor: .center) }
                }
                .safeAreaInset(edge: .bottom) {
                    Text("Playback is available once recordings finish indexing.").font(.footnote)
                        .frame(maxWidth: .infinity).padding(8).background(.bar)
                }
            } else if failed {
                ContentUnavailableView("Passage unavailable", systemImage: "text.magnifyingglass",
                    description: Text("Return to search to check the latest transcript."))
            } else {
                ProgressView("Opening saved transcript")
            }
        }
        .navigationTitle("Transcript")
        .task(id: PassageAnchor(recordingID: id, offset: offset)) {
            match = nil
            segments = []
            failed = false
            guard let saved = try? await store.displayTranscript(for: id), saved.recordingID == id,
                  let found = saved.segments.firstIndex(where: { $0.startOffset == offset }) else {
                if !Task.isCancelled { failed = true }
                return
            }
            guard !Task.isCancelled else { return }
            segments = saved.segments
            match = found
        }
    }
}

/// A recording opened at a passage: `Destination.passage(recordingID:offset:)` on Today, Search, the Starred list
/// and Ask's citations, all through the same recording view and player.
struct KeeperPassageDestination: View {
    let recordingID: String
    let offset: TimeInterval
    @Environment(KeeperAutomation.self) private var automation

    var body: some View {
        if let media = automation.media, let recording = media.recording(id: recordingID) {
            KeeperRecordingDetail(recording: recording, index: media.index,
                                  transcripts: media.transcripts, initialOffset: offset)
        } else if automation.media == nil {
            KeeperLibraryUnavailable()
        } else if automation.media.map({ !$0.hasIndexed }) ?? true, automation.problem == nil {
            ProgressView("Loading recordings")
        } else {
            ContentUnavailableView("Recording Unavailable", systemImage: "waveform")
        }
    }
}

private struct KeeperRecordingDetail: View {
    let recording: Recording
    let index: RecordingIndex
    let transcripts: TranscriptStore?
    @Environment(KeeperAutomation.self) private var automation
    var initialOffset: TimeInterval?
    /// Transcripts this screen saved, so the Stars section reads the new passages.
    @State private var transcriptSaves = 0
    @State private var selectedSpeaker: SpeakerPassage?

    var body: some View {
        RecordingDetailView(recording: recording, index: index, initialOffset: initialOffset) { seek in
            Section("Transcript") {
                if let store = transcripts {
                    KeeperTranscript(recording: recording, index: index, store: store, seek: seek,
                                     selectSpeaker: { selectedSpeaker = $0 },
                                     saved: { transcriptSaves += 1 })
                } else {
                    Label(automation.problem ?? "Transcripts unavailable", systemImage: "exclamationmark.triangle")
                }
            }
            if transcripts != nil {
                // Read again once this screen saves a transcript (review round 1 of PR #60, Gemini G4).
                RecordingStarsSection(recordingID: recording.id, seek: seek, transcriptSaves: transcriptSaves)
            }
            if recording.hasTrustedDate {
                PrivateMarkSection(subject: .recording(recording.id, range: recording.archiveRange, span: recording.wallClockSpan))
            } else {
                Section("Private") {
                    Text("Keeper keeps this recording Private because its date is unknown.")
                }
            }
            // Transcript export is off in this release (`KeeperFeatures.transcriptExport`).
            if KeeperFeatures.transcriptExport, transcripts != nil {
                AskAppsSection(selection: .recording(recording.id))
            }
        }
        .modifier(SpeakerLabels(selected: $selectedSpeaker))
    }
}

private struct KeeperTranscript: View {
    let recording: Recording
    let index: RecordingIndex
    let store: TranscriptStore
    let seek: (TimeInterval) -> Void
    let selectSpeaker: (SpeakerPassage) -> Void
    /// Called after a transcript of this recording is saved here.
    let saved: () -> Void
    @Environment(KeeperAutomation.self) private var automation
    @State private var transcript: Transcript?
    @State private var loadError: String?
    @State private var speechBusy = false

    var body: some View {
        KeeperRecordingLanguagePicker(recordingID: recording.id, busy: speechBusy)
        // Resolved now, so the next (re)transcription of this recording uses its override or the default.
        let language = KeeperTranscriptionLanguage.shared.choice(for: recording.id)
        TranscribeButton(recordingID: recording.id, recordingStart: recording.start,
                         transcriber: OnDeviceTranscriber(language.transcriptionLocale), store: store,
                         sourceRevision: KeeperAutoTranscription.input(recording).source,
                         wallClockAt: { [recording] in recording.transcriptDate(at: $0) },
                         onCommitted: automation.manualTranscriptSaved) {
            try await KeeperSpeakers.shared.placeOlderLabels()
            try await index.prepareDownload(recording)
            let export = Task.detached(priority: .userInitiated) { [index, recording] in
                try index.exportWAV(recording, sampleRate: 16_000)
            }
            return try await withTaskCancellationHandler {
                try await export.value
            } onCancel: {
                export.cancel()
            }
        } onSaved: { saved in
            transcript = saved
            loadError = nil
            self.saved()
        }
        // The picker is disabled while this button works, so a rebuild for a new language never cancels it.
        .id(language)
        .onPreferenceChange(SpeechWorkInProgressKey.self) { busy in MainActor.assumeIsolated { speechBusy = busy } }
        // The button cancels its work when it leaves; it may unmount before reporting false.
        .onDisappear { speechBusy = false }
        .onChange(of: speechBusy) { _, busy in if !busy { automation.transcriptionEnginesChanged() } }
        .task(id: recording.id) {
            // The initial file is readable even while the store is rebuilding.
            // Subscription yields immediately, closing the gap if a save raced us.
            if let first = try? await store.displayTranscript(for: recording.id), !Task.isCancelled {
                transcript = first
                loadError = nil
            }
            guard !Task.isCancelled else { return }
            for await _ in await store.updates(includeStatus: false, recordingID: recording.id) {
                do {
                    let saved = try await store.transcript(for: recording.id)
                    try Task.checkCancellation()
                    if let saved, saved.recordingID != recording.id { throw CocoaError(.fileReadCorruptFile) }
                    if saved != transcript { transcript = saved }
                    loadError = nil
                } catch {
                    if Task.isCancelled { return }
                    transcript = nil
                    loadError = error.localizedDescription
                }
            }
        }
        if let loadError {
            Label(loadError, systemImage: "exclamationmark.triangle")
        }
        if let transcript {
            LabeledContent("Transcribed in", value: Self.languageLabel(transcript.localeIdentifier))
                .font(.footnote)
            TranscriptView(recordingID: recording.id, transcript: transcript, embeddedInList: true,
                           accessory: { segment in
                AnyView(SpeakerButton(passage: SpeakerPassage(recordingID: recording.id,
                    start: segment.startOffset, end: segment.endOffset, text: segment.text),
                    select: selectSpeaker))
            }, seek: seek)
        }
    }

    private static func languageLabel(_ identifier: String) -> String {
        let locale = Locale(identifier: identifier)
        let code = locale.language.languageCode?.identifier ?? identifier
        let name = Locale(identifier: "en").localizedString(forLanguageCode: code) ?? identifier
        return "\(name) (\(identifier))"
    }
}

extension Recording {
    func transcriptDate(at offset: TimeInterval) -> Date {
        wallClockDate(atAudioOffset: min(max(0, offset), duration)) ?? start.addingTimeInterval(offset)
    }
}

extension Recording {
    /// A recording that holds the rest of its last page ends at that page's end
    /// (`RecordingRange.recording`), so marks stay exact when recordings are regrouped.
    var archiveRange: RecordingRange? {
        RecordingRange.recording(device: scope.device, session: scope.session, epoch: scope.epoch, firstPage: firstIndex,
                                 firstPacket: UInt32(clamping: firstPacket), lastPage: lastIndex,
                                 endPacket: UInt32(clamping: endPacket), ownsRestOfLastPage: ownsRestOfLastPage)
    }
}
