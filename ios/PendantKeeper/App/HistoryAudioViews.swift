import Foundation
import PendantAudio
import PendantHistory
import SwiftUI

// Phase 6a-3 of the parity plan (docs/keeper-ai-design.md §22): playing imported Limitless audio on this iPhone. A day's
// or an entry's audio windows are listed with their own times; each opens this page, which plays it through
// `KeeperHistory`'s one player. Nothing plays until the owner taps Play, and nothing here shares, exports, copies or
// saves the audio, or hands it to Ask, recaps or reminders.

/// A day's or an entry's audio windows, each opening its player page.
struct HistoryAudioSection: View {
    let rows: [HistoryAudioRow]
    let zone: TimeZone

    var body: some View {
        if !rows.isEmpty {
            Section {
                ForEach(rows) { row in
                    NavigationLink(value: HistoryRoute.audio(row.link)) {
                        HistoryAudioRowView(row: row, zone: zone)
                    }
                }
            } header: {
                Text(verbatim: HistoryWording.audioSection)
            } footer: {
                Text(verbatim: HistoryWording.audioFooter)
            }
        }
    }
}

private struct HistoryAudioRowView: View {
    let row: HistoryAudioRow
    let zone: TimeZone

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Label {
                Text(verbatim: HistoryWording.audioRowPrefix + " " + HistoryDates.window(row, zone))
            } icon: {
                Image(systemName: "waveform")
            }
            Text(verbatim: row.sourceLabel).font(.footnote).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

/// One audio window's player. It opens the window in `KeeperHistory`'s player when it appears (checking the file, not
/// playing it), and closes it when it goes.
struct HistoryAudioScreen: View {
    let link: HistoryAudioLink
    @State private var history = KeeperHistory.shared
    // Ask and Today may show the same window while one page is disappearing.
    @State private var audioOwner = UUID()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.timeZone) private var zone
    @State private var scrubbing = false
    @State private var scrubTime: TimeInterval = 0

    private struct Reload: Hashable {
        let revision: Int
        let importing: Bool
        let active: Bool
    }

    private var player: OggOpusPlayer { history.audio }
    private var isOpen: Bool { history.audioLink == link && history.audioOwner == audioOwner }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: HistoryWording.audioTitle).font(.title3.bold())
                    Text(verbatim: HistoryDates.dateTime(link.start, zone) + " \u{2013} " + HistoryDates.endTime(link.start, link.end, zone))
                        .font(.subheadline)
                    Text(verbatim: HistoryWording.title).font(.footnote).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            } footer: {
                Text(verbatim: HistoryWording.audioFooter)
            }
            Section {
                content
            } footer: {
                Text(verbatim: HistoryWording.audioNoAutoPlay + " " + HistoryWording.audioHere)
            }
        }
        .navigationTitle(Text(verbatim: HistoryWording.audioTitle))
        .navigationBarTitleDisplayMode(.inline)
        // Open when the page appears, in the foreground, and again after an import ends; never during one. Opening checks
        // the file and never plays.
        .task(id: Reload(revision: history.revision, importing: history.isImporting, active: scenePhase == .active)) {
            guard !Task.isCancelled else { return }
            open(again: false)
        }
        .task(id: player.isPlaying) { await player.trackPosition() }
        .onDisappear { history.closeAudio(owner: audioOwner) }
    }

    private func open(again: Bool) {
        guard scenePhase == .active, !history.isImporting else { return }
        if again || !isOpen || player.phase == .idle { history.openAudio(link, owner: audioOwner) }
    }

    @ViewBuilder private var content: some View {
        if history.isImporting {
            Text(verbatim: HistoryWording.audioWaitForImport)
        } else if !isOpen {
            ProgressView()
        } else {
            switch player.phase {
            case .idle, .preparing:
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    ProgressView()
                    Text(verbatim: HistoryWording.audioPreparing)
                }
                .accessibilityElement(children: .combine)
            case .failed(let failure):
                Label(failure.message, systemImage: "exclamationmark.triangle")
                Button("Try Again") { open(again: true) }
            case .ready, .playing:
                controls
            }
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 12) {
            let position = scrubbing ? scrubTime : player.position
            HStack {
                Text(verbatim: HistoryAudioClock.text(position))
                Spacer()
                Text(verbatim: HistoryAudioClock.text(player.duration))
            }
            .monospacedDigit()
            .accessibilityHidden(true)
            Slider(value: Binding(
                get: { min(position, player.duration) },
                set: { if scrubbing { scrubTime = $0 } else { player.seek(to: $0) } }
            ), in: 0...player.duration) {
                Text("Position in the audio")
            } onEditingChanged: { editing in
                if editing {
                    scrubTime = player.position
                } else {
                    player.seek(to: scrubTime)
                }
                scrubbing = editing
            }
            .accessibilityValue(Text(verbatim: HistoryAudioClock.spoken(position) + " of " + HistoryAudioClock.spoken(player.duration)))
            HStack(spacing: 12) {
                Button { player.skip(by: -15) } label: {
                    Label("Back 15 Seconds", systemImage: "gobackward.15")
                }
                .labelStyle(.iconOnly)
                Button {
                    if player.isPlaying { player.pause() } else { player.play() }
                } label: {
                    if player.isPlaying {
                        Label("Pause", systemImage: "pause.fill")
                    } else {
                        Label(player.atEnd ? "Play Again" : "Play", systemImage: "play.fill")
                    }
                }
                .buttonStyle(.borderedProminent)
                Button { player.skip(by: 30) } label: {
                    Label("Forward 30 Seconds", systemImage: "goforward.30")
                }
                .labelStyle(.iconOnly)
                Spacer()
                Button { player.stop() } label: {
                    Label("Stop", systemImage: "stop.fill")
                }
                .disabled(!player.isPlaying && player.position == 0)
            }
            .buttonStyle(.bordered)
            if let message = player.message {
                Label(message, systemImage: "pause.circle").font(.footnote)
            }
        }
    }
}

/// Positions in an audio window, counted from its start: never wall-clock times, since the audio isn't matched to them.
enum HistoryAudioClock {
    static func text(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.isFinite ? max(0, seconds) : 0)
        let hours = total / 3_600
        let minutes = total % 3_600 / 60
        let rest = total % 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%d:%02d", minutes, rest)
    }

    static func spoken(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.isFinite ? max(0, seconds) : 0)
        return Duration.seconds(total).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))
    }
}
