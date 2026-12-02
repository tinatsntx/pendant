import Foundation
import Observation
import PendantAudio
import PendantAudioUI
import PendantTranscripts
import PendantTranscriptsUI
import SwiftUI

@MainActor
@Observable
final class KeeperMedia: ArchiveConsumer {
    let index: RecordingIndex
    let transcripts: Result<TranscriptStore, any Error>
    private(set) var refreshID = 0
    private(set) var hasIndexed = false
    private var recordings: [String: Recording] = [:]

    init(library: KeeperArchive) throws {
        let support = library.root.deletingLastPathComponent()
        let audio = support.appending(path: "Derived Audio", directoryHint: .isDirectory)
        try Self.prepare(audio)
        index = try RecordingIndex(archive: library.archive, derivedRoot: audio)
        transcripts = Result {
            let directory = support.appending(path: "Transcript Library", directoryHint: .isDirectory)
            try Self.prepare(directory)
            return try TranscriptStore(directory: directory)
        }
        library.addConsumer(self)
    }

    private static func prepare(_ directory: URL) throws {
        try SyncJournalStore.prepare(directory, policy: IPhoneFilePolicy())
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUnlessOpen],
                                              ofItemAtPath: directory.path)
    }

    func archiveDidChange(archive: KeeperArchive) {
        refreshID += 1
    }

    func update(_ snapshot: RecordingIndex.Snapshot) {
        recordings = Dictionary(uniqueKeysWithValues: snapshot.recordings.map { ($0.id, $0) })
        hasIndexed = true
    }

    func recording(id: String) -> Recording? { recordings[id] }
}

struct RecordingsTab: View {
    @Environment(SyncEngine.self) private var engine
    @State private var media: KeeperMedia?
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            if let media {
                RecordingsView(index: media.index, refreshID: media.refreshID, onRefresh: media.update) { recording, index in
                    KeeperRecordingDetail(recording: recording, index: index, transcripts: media.transcripts)
                }
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        NavigationLink {
                            KeeperTranscriptSearch(media: media)
                        } label: {
                            Label("Search", systemImage: "magnifyingglass")
                        }
                        .disabled(!media.hasIndexed)
                    }
                }
            } else if let problem = problem ?? engine.libraryProblem {
                ContentUnavailableView {
                    Label("Recordings Unavailable", systemImage: "waveform")
                } description: {
                    Text(problem)
                } actions: {
                    Button("Retry") {
                        if engine.library == nil { engine.launch() }
                        else { prepare() }
                    }
                }
                .navigationTitle("Recordings")
            } else {
                ProgressView()
                    .navigationTitle("Recordings")
            }
        }
        .task(id: engine.library?.root) { if media == nil { prepare() } }
    }

    private func prepare() {
        guard let library = engine.library else {
            problem = engine.libraryProblem
            return
        }
        do {
            media = try KeeperMedia(library: library)
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
    }
}

private struct KeeperTranscriptSearch: View {
    private struct Selection: Hashable {
        let recordingID: String
        let offset: TimeInterval
    }

    let media: KeeperMedia
    @State private var selection: Selection?
    @State private var missingRecording = false

    var body: some View {
        Group {
            switch media.transcripts {
            case .success(let store):
                TranscriptSearchView(store: store) { id, seconds in
                    if media.recording(id: id) != nil {
                        selection = Selection(recordingID: id, offset: seconds)
                    } else {
                        missingRecording = true
                    }
                }
            case .failure(let error):
                ContentUnavailableView("Search Unavailable", systemImage: "exclamationmark.circle",
                                       description: Text(error.localizedDescription))
            }
        }
        .navigationTitle("Search Transcripts")
        .navigationDestination(item: $selection) { hit in
            if let recording = media.recording(id: hit.recordingID) {
                KeeperRecordingDetail(recording: recording, index: media.index, transcripts: media.transcripts,
                                      initialOffset: hit.offset)
            } else {
                ContentUnavailableView("Recording Unavailable", systemImage: "waveform")
            }
        }
        .alert("Recording Unavailable", isPresented: $missingRecording) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("This transcript’s recording isn’t in the current recordings list.")
        }
    }
}

private struct KeeperRecordingDetail: View {
    let recording: Recording
    let index: RecordingIndex
    let transcripts: Result<TranscriptStore, any Error>
    var initialOffset: TimeInterval?

    var body: some View {
        RecordingDetailView(recording: recording, index: index, initialOffset: initialOffset) { seek in
            Section("Transcript") {
                switch transcripts {
                case .success(let store):
                    KeeperTranscript(recording: recording, index: index, store: store, seek: seek)
                case .failure(let error):
                    Label(error.localizedDescription, systemImage: "exclamationmark.triangle")
                }
            }
        }
    }
}

private struct KeeperTranscript: View {
    let recording: Recording
    let index: RecordingIndex
    let store: TranscriptStore
    let seek: (TimeInterval) -> Void
    @State private var transcript: Transcript?
    @State private var loadError: String?

    var body: some View {
        TranscribeButton(recordingID: recording.id, recordingStart: recording.start, store: store, wallClockAt: { offset in
            recording.transcriptDate(at: offset)
        }) {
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
            do {
                let saved = try await store.transcript(for: recording.id)
                try Task.checkCancellation()
                transcript = saved
                loadError = nil
            } catch {
                if !Task.isCancelled { loadError = error.localizedDescription }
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
