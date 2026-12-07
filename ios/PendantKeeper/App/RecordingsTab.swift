import Foundation
import Observation
import PendantAssistant
import PendantAudio
import PendantAudioUI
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
    private let transcriptDirectory: URL
    private(set) var transcripts: TranscriptStore?
    private(set) var refreshID = 0
    private(set) var hasIndexed = false
    private(set) var recordings: [String: Recording] = [:]
    /// The pages the last accepted scan could not use, as whole-page ranges.
    private(set) var issuePages: [RecordingRange] = []
    /// The accepted scan the lists show (`AcceptedScans.listing`). A Private switch turned off from them
    /// is checked against it when the change is applied (`AssistantLibrary.setPrivate(_:range:endingSessionListedBy:archive:)`).
    private(set) var listedScan: ArchivePageIndex.Scan?
    /// Every scan of this archive, from the Recordings list and automatic transcription. They overlap
    /// (at launch, at unlock, after a sync), so each learns whether it was accepted, superseded by a
    /// newer one (not an error) or rejected (`AcceptedScans`).
    let scans: AcceptedScans<RecordingIndex.Snapshot>

    init(library: KeeperArchive) throws {
        let support = library.root.deletingLastPathComponent()
        let audio = support.appending(path: "Derived Audio", directoryHint: .isDirectory)
        try Self.prepare(audio)
        index = try RecordingIndex(archive: library.archive, derivedRoot: audio)
        transcriptDirectory = support.appending(path: "Transcript Library", directoryHint: .isDirectory)
        scans = AcceptedScans(index: AIServices.shared?.archiveIndex
            ?? ArchivePageIndex(archiveGeneration: { KeeperArchive.privacyGeneration }))
        library.addConsumer(self)
        Self.active = self
    }

    /// The media for the open archive, if any, so a hand-off or Shortcut can bring the privacy index up
    /// to date (`ensurePrivacyIndex`).
    private(set) weak static var active: KeeperMedia?
    /// Opens the shared archive and its media, waiting for an open already under way, as a cold-launch
    /// charging wake does (`KeeperAutomation.openMedia`). Set at launch.
    static var opener: (@MainActor () async throws -> KeeperMedia)?

    func openTranscriptStore() throws -> TranscriptStore {
        if let transcripts { return transcripts }
        // One store per process, shared with the Shortcuts actions and the Private marks.
        let store = try KeeperTranscripts.store(at: transcriptDirectory) { try Self.prepare(transcriptDirectory) }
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
        refreshID += 1
    }

    /// Shows the latest accepted scan, whichever finished last.
    private func showLatestAccepted() {
        guard let listing = scans.listing, listing.scan != listedScan else { return }
        recordings = Dictionary(uniqueKeysWithValues: listing.snapshot.recordings.map { ($0.id, $0) })
        issuePages = Self.problemPages(listing.snapshot)
        listedScan = listing.scan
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
        KeeperArchive.archiveChanged()
    }

    /// Call before a scan of the archive starts. Returns what to do when it ends, with its snapshot or
    /// with nil when it failed; that call says how it ended (`AcceptedScans.finish`). A cancelled scan
    /// is abandoned instead: the caller does not call it (`AcceptedScans.abandon`).
    /// It is accepted only when it read to the end with the iPhone unlocked from start to end, with no
    /// lock or unlock between, no newer scan published or failed first, and no archive change while it
    /// ran. Pages it could not read do not reject it: the privacy index records them, and only
    /// transcripts that touch them are refused. A scan overtaken by a newer one or by an archive change
    /// is superseded: not an error, and the caller may use the newer accepted snapshot. Only an accepted
    /// scan updates the lists, and only an accepted snapshot may feed automatic transcription.
    func beginScan() -> @MainActor (RecordingIndex.Snapshot?) -> RecordingRefreshOutcome {
        let startedUnlocked = Self.isUnlocked
        let changesAtStart = Self.protectedDataChanges
        let scans = self.scans
        let scan = scans.begin()
        return { [weak self] snapshot in
            let unlockedThroughout = startedUnlocked && Self.isUnlocked && Self.protectedDataChanges == changesAtStart
            let result = scans.finish(scan, snapshot: snapshot, clock: snapshot.map(Self.pageClock),
                                      unlockedThroughout: unlockedThroughout)
            self?.showLatestAccepted()
            switch result {
            case .accepted: return .accepted
            case .superseded(let newer): return .superseded(newer)
            case .rejected: return .rejected
            }
        }
    }

    /// Every page's wall-clock span in a snapshot, and the pages it could not use, for the privacy index.
    nonisolated static func pageClock(_ snapshot: RecordingIndex.Snapshot) -> ArchivePageClock {
        ArchivePageClock(pages: snapshot.recordings.flatMap { recording in
            recording.pageSpans.map {
                ArchivePageClock.Page(device: recording.scope.device, session: recording.scope.session,
                                      epoch: recording.scope.epoch, page: $0.page, span: $0.span)
            }
        }, unreadable: problemPages(snapshot))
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
        guard let index = AIServices.shared?.archiveIndex else { return }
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
        let finish = media.beginScan()
        let index = media.index
        let worker = Task.detached(priority: .userInitiated) { try index.refresh() }
        do {
            let snapshot = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
            _ = finish(snapshot)
        } catch is CancellationError {
            // Abandoned, not failed (`AcceptedScans.abandon`).
        } catch {
            _ = finish(nil)
        }
    }

    func recording(id: String) -> Recording? { recordings[id] }
}

struct KeeperLibraryTab: View {
    enum Section { case today, recordings }
    private enum Destination: Hashable {
        case search
        case passage(recordingID: String, offset: TimeInterval)
    }

    let section: Section
    @Environment(SyncEngine.self) private var engine
    @Environment(KeeperAutomation.self) private var automation
    @Environment(\.scenePhase) private var scenePhase
    @State private var path = NavigationPath()
    @State private var aiState = KeeperAIState.shared
    @State private var handoff: HandoffRequest?

    init(section: Section) { self.section = section }

    var body: some View {
        NavigationStack(path: $path) {
            if let media = automation.media {
                root(media)
                    .navigationDestination(for: Destination.self) { destination in
                        switch destination {
                        case .search:
                            if let store = media.transcripts {
                                TranscriptSearchView(store: store, onSelect: openPassage) { query, _ in
                                    if KeeperFeatures.transcriptExport {
                                        AskAppsMenu(selection: .search(query: query))
                                    }
                                }
                                .navigationTitle("Search Transcripts")
                            } else {
                                transcriptsUnavailable
                            }
                        case let .passage(id, offset):
                            if let recording = media.recording(id: id) {
                                KeeperRecordingDetail(recording: recording, index: media.index,
                                                      transcripts: media.transcripts, initialOffset: offset)
                            } else if !media.hasIndexed && automation.problem == nil {
                                ProgressView("Loading recordings")
                            } else {
                                ContentUnavailableView("Recording Unavailable", systemImage: "waveform")
                            }
                        }
                    }
            } else if let problem = automation.problem ?? engine.libraryProblem {
                ContentUnavailableView {
                    Label("Library Unavailable", systemImage: "exclamationmark.circle")
                } description: {
                    Text(problem)
                } actions: {
                    Button("Retry") {
                        if let library = engine.library { automation.schedule(in: library) }
                        else { engine.launch() }
                    }
                }
            } else {
                ProgressView("Opening library")
            }
        }
        .onChange(of: scenePhase) { _, phase in
            // A Shortcut may have saved an AI note while Keeper was in the background.
            if phase == .active { aiState.reload() }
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

    @ViewBuilder private func root(_ media: KeeperMedia) -> some View {
        switch section {
        case .today:
            if let store = media.transcripts {
                TodayView(store: store, onSelectPassage: openPassage, extraDays: { await KeeperAIState.noteDays($0) },
                          extrasRevision: aiState.revision, listedDayAccessory: { listed in
                    KeeperDayAccessory(listed: listed)
                })
            } else {
                transcriptsUnavailable
            }
        case .recordings:
            RecordingsView(index: media.index, refreshID: media.refreshID, beginRefresh: media.beginScan) { recording, index in
                KeeperRecordingDetail(recording: recording, index: index, transcripts: media.transcripts)
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    NavigationLink(value: Destination.search) {
                        Label("Search", systemImage: "magnifyingglass")
                    }
                    .disabled(!media.hasIndexed)
                }
            }
        }
    }

    private var transcriptsUnavailable: some View {
        ContentUnavailableView("Transcripts Unavailable", systemImage: "exclamationmark.circle",
                               description: Text(automation.problem ?? "Open Archive to retry."))
    }

    private func openPassage(_ id: String, _ offset: TimeInterval) {
        path.append(Destination.passage(recordingID: id, offset: offset))
    }
}

private struct KeeperRecordingDetail: View {
    let recording: Recording
    let index: RecordingIndex
    let transcripts: TranscriptStore?
    @Environment(KeeperAutomation.self) private var automation
    var initialOffset: TimeInterval?

    var body: some View {
        RecordingDetailView(recording: recording, index: index, initialOffset: initialOffset) { seek in
            Section("Transcript") {
                if let store = transcripts {
                    KeeperTranscript(recording: recording, index: index, store: store, seek: seek)
                } else {
                    Label(automation.problem ?? "Transcripts unavailable", systemImage: "exclamationmark.triangle")
                }
            }
            PrivateMarkSection(subject: .recording(recording.id, range: recording.archiveRange,
                                                   sessionEndListing: recording.sessionEndListing))
            // Transcript export is off in this release (`KeeperFeatures.transcriptExport`).
            if KeeperFeatures.transcriptExport, transcripts != nil {
                AskAppsSection(selection: .recording(recording.id))
            }
        }
    }
}

private struct KeeperTranscript: View {
    let recording: Recording
    let index: RecordingIndex
    let store: TranscriptStore
    let seek: (TimeInterval) -> Void
    @Environment(KeeperAutomation.self) private var automation
    @State private var transcript: Transcript?
    @State private var loadError: String?

    var body: some View {
        TranscribeButton(recordingID: recording.id, recordingStart: recording.start, store: store,
                         sourceRevision: KeeperAutoTranscription.input(recording).source,
                         wallClockAt: { [recording] in recording.transcriptDate(at: $0) },
                         wallClockSpan: recording.wallClockSpan,
                         sourceAudio: recording.sourceAudio,
                         unreadablePages: recording.unreadablePagesInSession,
                         onCommitted: automation.manualTranscriptSaved) {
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
        }
        .task(id: recording.id) {
            for await _ in await store.updates() {
                do {
                    let saved = try await store.transcript(for: recording.id)
                    try Task.checkCancellation()
                    transcript = saved
                    loadError = nil
                } catch {
                    if !Task.isCancelled { loadError = error.localizedDescription }
                }
            }
        }
        if let loadError {
            Label(loadError, systemImage: "exclamationmark.triangle")
        }
        if let transcript {
            TranscriptView(recordingID: recording.id, transcript: transcript, embeddedInList: true, seek: seek)
        }
    }
}

extension Recording {
    func transcriptDate(at offset: TimeInterval) -> Date {
        wallClockDate(atAudioOffset: min(max(0, offset), duration)) ?? start.addingTimeInterval(offset)
    }
}

extension Recording {
    /// Whether this is, for certain, the last recording listed in its session, so turning it off may
    /// also clear the older mark it started that runs to the end of the session
    /// (`PrivateMarkSet.unmark`). Fails closed (`SessionListing.isLast`): false until a scan has been
    /// accepted, when this recording is not in it, when a later recording of its session is listed, or
    /// when the scan had a problem with a page of its session after its last page.
    ///
    /// Returns the accepted scan the list came from when it is, nil otherwise. The change is applied
    /// only while that scan is still current (`AssistantLibrary.setPrivate(_:range:endingSessionListedBy:archive:)`);
    /// otherwise only this recording's own audio is unmarked.
    @MainActor var sessionEndListing: ArchivePageIndex.Scan? {
        guard let media = KeeperMedia.active, media.hasIndexed, let scan = media.listedScan, let range = archiveRange,
              SessionListing.isLast(range, listed: media.recordings.values.compactMap(\.archiveRange), issues: media.issuePages)
        else { return nil }
        return scan
    }

    /// The pages of this recording's session that the accepted scan listing it could not read, for the
    /// shared transcript commit rule (`TranscriptStore.save`). Bound to the same scan as the recording:
    /// nil, so the store treats coverage as unknown (an incomplete read, which keeps a fuller saved
    /// transcript), until a scan has been accepted or when the latest accepted scan does not list this
    /// recording with the same audio (an older detail screen paired with a newer scan's problem list).
    /// `KeeperMedia.issuePages` holds every problem that scan reported, in any recording.
    @MainActor var unreadablePagesInSession: [ClosedRange<UInt32>]? {
        guard let media = KeeperMedia.active, media.hasIndexed, let range = archiveRange,
              media.recordings[id]?.archiveRange == range else { return nil }
        return media.issuePages.filter { $0.sameScope(range) }.map { $0.firstPage...$0.lastPage }
    }

    /// A recording that holds the rest of its last page ends at that page's end
    /// (`RecordingRange.recording`), so marks stay exact when recordings are regrouped.
    var archiveRange: RecordingRange? {
        RecordingRange.recording(device: scope.device, session: scope.session, epoch: scope.epoch, firstPage: firstIndex,
                                 firstPacket: UInt32(clamping: firstPacket), lastPage: lastIndex,
                                 endPacket: UInt32(clamping: endPacket), ownsRestOfLastPage: ownsRestOfLastPage)
    }

    /// The same, saved with each transcript (`Transcript.sourceAudio`): no end packet when the
    /// recording holds the rest of its last page, so the whole page counts.
    nonisolated var sourceAudio: TranscriptAudioRange {
        TranscriptAudioRange(device: scope.device, session: scope.session, epoch: scope.epoch, firstPage: firstIndex,
                             firstPacket: UInt32(clamping: firstPacket), lastPage: lastIndex,
                             endPacket: ownsRestOfLastPage ? nil : UInt32(clamping: endPacket))
    }
}
