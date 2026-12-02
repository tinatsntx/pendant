import AVFoundation
import Observation
import PendantAudio
import SwiftUI

/// Playback, seeking, speed selection, and sharing for one indexed recording.
public struct RecordingDetailView: View {
    private let recording: Recording
    private let index: RecordingIndex
    private let supplement: ((@escaping (TimeInterval) -> Void) -> AnyView)?
    /// Encoded-audio position in seconds, applied once a player is ready.
    public let initialOffset: TimeInterval?

    public init(recording: Recording, index: RecordingIndex, initialOffset: TimeInterval? = nil) {
        self.recording = recording
        self.index = index
        self.initialOffset = initialOffset
        supplement = nil
    }

    /// Additional list content can seek the same player, even before its audio is ready.
    public init<Supplement: View>(
        recording: Recording, index: RecordingIndex, initialOffset: TimeInterval? = nil,
        @ViewBuilder supplement: @escaping (@escaping (TimeInterval) -> Void) -> Supplement
    ) {
        self.recording = recording
        self.index = index
        self.initialOffset = initialOffset
        self.supplement = { AnyView(supplement($0)) }
    }

    public init<Supplement: View>(
        recording: Recording, index: RecordingIndex, initialPosition: TimeInterval,
        @ViewBuilder supplement: @escaping (@escaping (TimeInterval) -> Void) -> Supplement
    ) {
        self.init(recording: recording, index: index, initialOffset: initialPosition, supplement: supplement)
    }

    public var body: some View {
        RecordingDetail(recording: recording, index: index, initialOffset: initialOffset, supplement: supplement)
            .id(recording.playbackRevision)
    }
}

// All player, sharing and task state belongs to this particular content revision.
private struct RecordingDetail: View {
    let recording: Recording
    let index: RecordingIndex
    let initialOffset: TimeInterval?

    let supplement: ((@escaping (TimeInterval) -> Void) -> AnyView)?

    @State private var playback = RecordingPlayback()
    @State private var m4a: AudioExportResult?
    @State private var ogg: URL?
    @State private var playbackError: String?
    @State private var oggError: String?
    @State private var playbackAttempt = 0
    @State private var exportingOgg = false
    @State private var rate: Float = 1
    @State private var scrubbing = false
    @State private var requestedDownload = false
    @State private var downloadedPages = 0
    @State private var scrubTime = 0.0

    init(recording: Recording, index: RecordingIndex, initialOffset: TimeInterval?,
         supplement: ((@escaping (TimeInterval) -> Void) -> AnyView)?) {
        self.supplement = supplement
        self.recording = recording
        self.index = index
        self.initialOffset = initialOffset
    }

    var body: some View {
        List {
            Section {
                if playback.isReady {
                    controls
                } else if recording.inICloudDrive && !requestedDownload {
                    Button { requestedDownload = true; playbackAttempt += 1 } label: {
                        Label("Download from iCloud", systemImage: "icloud.and.arrow.down")
                    }
                    .accessibilityHint("Plays the recording after download and verification.")
                } else if let playbackError {
                    Label(playbackError, systemImage: "exclamationmark.triangle")
                    Button("Retry Playback") { playbackAttempt += 1 }
                } else if recording.inICloudDrive && downloadedPages < recording.pageCount {
                    ProgressView("Downloading from iCloud", value: Double(downloadedPages), total: Double(recording.pageCount))
                } else {
                    ProgressView("Preparing audio…")
                }
                if let message = playback.message {
                    Label(message, systemImage: "exclamationmark.triangle")
                }
            } header: {
                Text(recording.start, format: .dateTime.month().day().hour().minute().second())
            }

            if let supplement { supplement { playback.requestOffset($0) } }

            Section("Share") {
                if let m4a {
                    ShareLink(item: m4a.url) { Label("Share M4A", systemImage: "square.and.arrow.up") }
                    if m4a.concealedPackets > 0 {
                        LabeledContent("Packets replaced with silence", value: String(m4a.concealedPackets))
                    }
                }
                if let ogg {
                    ShareLink(item: ogg) { Label("Share Ogg Opus", systemImage: "square.and.arrow.up") }
                } else if exportingOgg {
                    ProgressView("Preparing Ogg Opus…")
                } else {
                    Button("Prepare Ogg Opus") { exportingOgg = true }
                }
                if let oggError { Label(oggError, systemImage: "exclamationmark.triangle") }
            }

            if !recording.issues.isEmpty {
                Section("Archive Issues") {
                    ForEach(recording.issues) { IssueRow(issue: $0) }
                }
            }
        }
        .navigationTitle("Recording")
        .task(id: playbackAttempt) { await preparePlayback() }
        .task(id: exportingOgg) { if exportingOgg { await prepareOgg() } }
        .task(id: playback.isPlaying) { await playback.trackPosition() }
        .onChange(of: initialOffset, initial: true) { _, newOffset in playback.requestOffset(newOffset) }
        .onDisappear { playback.stop() }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 12) {
            let position = scrubbing ? scrubTime : playback.position
            HStack {
                Text(clockTime(position))
                Spacer()
                Text(clockTime(playback.duration))
            }
            .monospacedDigit()
            Slider(value: Binding(
                get: { min(position, playback.duration) },
                set: { if scrubbing { scrubTime = $0 } else { playback.seek(to: $0) } }
            ), in: 0...playback.duration) { Text("Playback position") } onEditingChanged: { editing in
                if editing {
                    scrubTime = playback.position
                } else {
                    playback.seek(to: scrubTime)
                }
                scrubbing = editing
            }
            HStack {
                Button {
                    playback.toggle()
                } label: {
                    Label(playback.isPlaying ? "Pause" : "Play",
                          systemImage: playback.isPlaying ? "pause.fill" : "play.fill")
                }
                .buttonStyle(.borderedProminent)
                Spacer()
                Picker("Playback Speed", selection: $rate) {
                    Text("1×").tag(Float(1))
                    Text("1.5×").tag(Float(1.5))
                    Text("2×").tag(Float(2))
                }
                .pickerStyle(.segmented)
                .onChange(of: rate) { _, newRate in playback.setRate(newRate) }
            }
        }
    }

    @MainActor
    private func preparePlayback() async {
        guard !playback.isReady else { return }
        playbackError = nil
        let (index, recording) = (self.index, self.recording)
        do {
            if recording.inICloudDrive {
                guard requestedDownload else { return }
                for page in 0..<recording.pageCount {
                    while try await !performAudioWork({ try index.prepareDownload(recording, page: page) }) {
                        try await Task.sleep(for: .seconds(1))
                    }
                    downloadedPages = page + 1
                }
            }
            let result = try await performAudioWork { try index.exportM4AResult(recording) }
            try Task.checkCancellation()
            m4a = result
            try playback.load(result.url, rate: rate)
            if requestedDownload { playback.toggle() }
        } catch is CancellationError {
            return
        } catch {
            playbackError = error.localizedDescription
        }
    }

    @MainActor
    private func prepareOgg() async {
        oggError = nil
        defer { exportingOgg = false }
        let (index, recording) = (self.index, self.recording)
        do {
            let url = try await performAudioWork { try index.exportOgg(recording) }
            try Task.checkCancellation()
            ogg = url
        } catch is CancellationError {
            return
        } catch {
            oggError = error.localizedDescription
        }
    }
}

@MainActor @Observable
final class RecordingPlayback {
    private var player: AVAudioPlayer?
    private var requestedOffset: TimeInterval?
    private(set) var isPlaying = false
    private(set) var position: TimeInterval = 0
    private(set) var message: String?
    #if os(iOS)
    private(set) var sessionActive = false
    #endif
    var duration: TimeInterval { player?.duration ?? 0 }
    var isReady: Bool { player != nil }

    func load(_ url: URL, rate: Float) throws {
        let player = try AVAudioPlayer(contentsOf: url)
        player.enableRate = true
        player.rate = rate
        self.player = player
        if let requestedOffset { seek(to: requestedOffset) }
    }

    func requestOffset(_ offset: TimeInterval?) {
        if let offset, !offset.isFinite { return }
        requestedOffset = offset
        if let offset { seek(to: offset) }
    }

    func seek(to offset: TimeInterval) {
        guard let player, offset.isFinite else { return }
        player.currentTime = min(max(0, offset), player.duration)
        position = player.currentTime
    }

    func setRate(_ rate: Float) { player?.rate = rate }

    func toggle() {
        guard let player else { return }
        message = nil
        if player.isPlaying {
            player.pause()
            deactivateSession()
        } else {
            #if os(iOS)
            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .spokenAudio)
                try session.setActive(true)
                sessionActive = true
            } catch {
                message = "Could not start the audio session: \(error.localizedDescription)"
                return
            }
            #endif
            if player.currentTime >= player.duration { seek(to: 0) }
            if !player.play() {
                message = "Audio playback could not start."
                deactivateSession()
            }
        }
        isPlaying = player.isPlaying
        position = player.currentTime
    }

    func trackPosition() async {
        while isPlaying && !Task.isCancelled {
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            guard !Task.isCancelled, let player else { return }
            position = player.currentTime
            isPlaying = player.isPlaying
            if !isPlaying { deactivateSession() }
        }
    }

    func stop() {
        player?.stop()
        player = nil
        isPlaying = false
        position = 0
        deactivateSession()
    }

    private func deactivateSession() {
        #if os(iOS)
        guard sessionActive else { return }
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            sessionActive = false
        } catch {
            message = "Could not release the audio session: \(error.localizedDescription)"
        }
        #endif
    }
}
