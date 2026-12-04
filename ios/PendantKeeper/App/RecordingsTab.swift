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

    init(library: KeeperArchive) throws {
        let support = library.root.deletingLastPathComponent()
        let audio = support.appending(path: "Derived Audio", directoryHint: .isDirectory)
        try Self.prepare(audio)
        index = try RecordingIndex(archive: library.archive, derivedRoot: audio)
        transcriptDirectory = support.appending(path: "Transcript Library", directoryHint: .isDirectory)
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

    func update(_ snapshot: RecordingIndex.Snapshot) {
        recordings = Dictionary(uniqueKeysWithValues: snapshot.recordings.map { ($0.id, $0) })
        hasIndexed = true
    }

    /// Call before a scan of the archive starts. Returns what to do when it ends: with its snapshot,
    /// which updates the lists and publishes each page's wall-clock span to the privacy index under the
    /// scan's number, or with nil when it failed or was cancelled, which leaves the privacy index not
    /// current. A scan that started or ended while the iPhone was locked, or found a page it could not
    /// read, counts as failed: it changes neither the lists nor the privacy index.
    func beginScan() -> @MainActor (RecordingIndex.Snapshot?) -> Void {
        #if canImport(UIKit)
        let startedUnlocked = UIApplication.shared.isProtectedDataAvailable
        #else
        let startedUnlocked = true
        #endif
        let privacy = AIServices.shared?.archiveIndex
        let scan = privacy?.beginScan()
        return { [weak self] snapshot in
            guard let snapshot else {
                if let privacy, let scan { privacy.scanFailed(scan) }
                return
            }
            #if canImport(UIKit)
            let endedUnlocked = UIApplication.shared.isProtectedDataAvailable
            #else
            let endedUnlocked = true
            #endif
            if !startedUnlocked || !endedUnlocked || snapshot.issues.contains(where: { $0.reason == .unreadablePage }) {
                if let privacy, let scan { privacy.scanFailed(scan) }
                return
            }
            self?.update(snapshot)
            guard let privacy, let scan else { return }
            privacy.publish(Self.pageClock(snapshot), from: scan)
        }
    }

    /// Every page's wall-clock span in a snapshot, for the privacy index.
    nonisolated static func pageClock(_ snapshot: RecordingIndex.Snapshot) -> ArchivePageClock {
        ArchivePageClock(pages: snapshot.recordings.flatMap { recording in
            recording.pageSpans.map {
                ArchivePageClock.Page(device: recording.scope.device, session: recording.scope.session,
                                      epoch: recording.scope.epoch, page: $0.page, span: $0.span)
            }
        })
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

    private static func openForPrivacy() async throws {
        if active != nil { return }
        guard let opener else { throw KeeperArchiveError.notIndexed }
        _ = try await opener()
    }

    private static func scanForPrivacy() async {
        guard let media = active else { return }
        let finish = media.beginScan()
        let index = media.index
        let worker = Task.detached(priority: .userInitiated) { try index.refresh() }
        do {
            let snapshot = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
            finish(snapshot)
        } catch {
            finish(nil)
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
                                    AskAppsMenu(selection: .search(query: query))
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
        .environment(\.presentHandoff, { [binding = $handoff] request in binding.wrappedValue = request })
        .sheet(item: $handoff) { request in
            NavigationStack { HandoffSheet(target: request.target, selection: request.selection) }
        }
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
                                                   endsSession: recording.isLastListedInSession))
            if transcripts != nil {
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
    /// This recording's audio in the archive, from its first position to just after its last packet,
    /// for the Private marks. A recording split mid-page ends where the next one starts.
    /// Whether no later recording of its session is listed, so turning it off may also clear an older
    /// mark running to the end of the session (`PrivateMarkSet.unmark`). False when the list is not open.
    @MainActor var isLastListedInSession: Bool {
        guard let listed = KeeperMedia.active?.recordings.values else { return false }
        return !listed.contains { $0.scope == scope && ($0.firstIndex, $0.firstPacket) > (firstIndex, firstPacket) }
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
