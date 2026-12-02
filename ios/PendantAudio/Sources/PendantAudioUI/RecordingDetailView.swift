import AVFoundation
import PendantAudio
import SwiftUI

/// Playback, seeking, speed selection, and sharing for one indexed recording.
public struct RecordingDetailView: View {
    private let recording: Recording
    private let index: RecordingIndex
    private let initialPosition: TimeInterval
    private let supplement: ((@escaping (TimeInterval) -> Void) -> AnyView)?

    @State private var player: AVAudioPlayer?
    @State private var m4a: URL?
    @State private var ogg: URL?
    @State private var playbackError: String?
    @State private var oggError: String?
    @State private var playbackAttempt = 0
    @State private var exportingOgg = false
    @State private var rate: Float = 1
    @State private var scrubbing = false
    @State private var scrubTime = 0.0
    @State private var pendingPosition: TimeInterval?

    public init(recording: Recording, index: RecordingIndex) {
        self.recording = recording
        self.index = index
        initialPosition = 0
        supplement = nil
    }

    /// Provides additional list content that can seek the player, including while audio is loading.
    public init<Supplement: View>(
        recording: Recording, index: RecordingIndex, initialPosition: TimeInterval = 0,
        @ViewBuilder supplement: @escaping (@escaping (TimeInterval) -> Void) -> Supplement
    ) {
        self.recording = recording
        self.index = index
        self.initialPosition = initialPosition.isFinite ? initialPosition : 0
        self.supplement = { AnyView(supplement($0)) }
    }

    public var body: some View {
        List {
            Section {
                if let player {
                    TimelineView(.periodic(from: .now, by: 0.2)) { _ in
                        controls(player)
                    }
                } else if let playbackError {
                    Label(playbackError, systemImage: "exclamationmark.triangle")
                    Button("Retry Playback") { playbackAttempt += 1 }
                } else {
                    ProgressView("Preparing audio…")
                }
            } header: {
                Text(recording.start, format: .dateTime.month().day().hour().minute().second())
            }

            if let supplement { supplement(seek) }

            Section("Share") {
                if let m4a { ShareLink(item: m4a) { Label("Share M4A", systemImage: "square.and.arrow.up") } }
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
        .onDisappear { player?.pause() }
    }

    private func controls(_ player: AVAudioPlayer) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            let position = scrubbing ? scrubTime : player.currentTime
            HStack {
                Text(clockTime(position))
                Spacer()
                Text(clockTime(player.duration))
            }
            .monospacedDigit()
            Slider(value: Binding(
                get: { min(position, player.duration) },
                set: { if scrubbing { scrubTime = $0 } else { player.currentTime = $0 } }
            ), in: 0...player.duration) { Text("Playback position") } onEditingChanged: { editing in
                if editing {
                    scrubTime = player.currentTime
                } else {
                    player.currentTime = scrubTime
                }
                scrubbing = editing
            }
            HStack {
                Button {
                    if player.isPlaying {
                        player.pause()
                    } else if !player.play() {
                        playbackError = "Audio playback could not start."
                        self.player = nil
                    }
                } label: {
                    Label(player.isPlaying ? "Pause" : "Play", systemImage: player.isPlaying ? "pause.fill" : "play.fill")
                }
                .buttonStyle(.borderedProminent)
                Spacer()
                Picker("Playback Speed", selection: $rate) {
                    Text("1×").tag(Float(1))
                    Text("1.5×").tag(Float(1.5))
                    Text("2×").tag(Float(2))
                }
                .pickerStyle(.segmented)
                .onChange(of: rate) { _, newRate in player.rate = newRate }
            }
        }
    }

    @MainActor
    private func preparePlayback() async {
        guard player == nil else { return }
        playbackError = nil
        let (index, recording) = (self.index, self.recording)
        do {
            let url = try await performAudioWork { try index.exportM4A(recording) }
            m4a = url
            let player = try AVAudioPlayer(contentsOf: url)
            player.enableRate = true
            player.rate = rate
            player.currentTime = min(max(0, pendingPosition ?? initialPosition), player.duration)
            self.player = player
        } catch is CancellationError {
            return
        } catch {
            playbackError = error.localizedDescription
        }
    }

    private func seek(to position: TimeInterval) {
        guard position.isFinite else { return }
        pendingPosition = position
        if let player { player.currentTime = min(max(0, position), player.duration) }
    }

    @MainActor
    private func prepareOgg() async {
        oggError = nil
        defer { exportingOgg = false }
        let (index, recording) = (self.index, self.recording)
        do {
            ogg = try await performAudioWork { try index.exportOgg(recording) }
        } catch is CancellationError {
            return
        } catch {
            oggError = error.localizedDescription
        }
    }
}
