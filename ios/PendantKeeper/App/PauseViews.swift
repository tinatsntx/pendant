import PendantModels
import SwiftUI

extension PrivateStretch {
    /// "Dec 24, 2026 at 2:05 PM to Dec 24, 2026 at 3:10 PM", in the iPhone's time zone now.
    var times: String {
        let from = start.formatted(date: .abbreviated, time: .shortened)
        guard let end else { return "since " + from }
        return from + " to " + end.formatted(date: .abbreviated, time: .shortened)
    }
}

extension View {
    /// Pause above a screen Today shows while its library isn't open: a pause needs only the Private marks. The screen
    /// takes the full size first, so the bar is at the top over a spinner too.
    func pauseBar(shown: Bool) -> some View {
        frame(maxWidth: .infinity, maxHeight: .infinity).safeAreaInset(edge: .top, spacing: 0) { if shown { PauseBar() } }
    }
}

/// Keep Resume and privacy problems visible. Starting a private interval lives in Archive.
struct PauseBar: View {
    /// Opens the list of pauses. Nil where there is no page to open it on.
    var openPauses: (() -> Void)?
    @State private var state = KeeperAIState.shared
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        // At accessibility sizes the bar scrolls inside a fixed height, button first, so it never pushes Today away.
        if state.runningPause != nil || state.marksProblem != nil || state.pauseProblem != nil {
            if textSize.isAccessibilitySize {
                ScrollView { content }.frame(height: 200).background(.bar)
            } else {
                content.background(.bar)
            }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 6) {
            PauseControls()
            if let openPauses, state.runningPause != nil || !state.finishedPauses.isEmpty {
                Button("Pauses", systemImage: "list.bullet", action: openPauses)
                    .font(.caption)
                    .accessibilityHint("Shows the running pause and finished ones, which you can remove.")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal)
        .padding(.vertical, 6)
    }
}

/// The button itself, with what it does and doesn't do.
struct PauseControls: View {
    @State private var state = KeeperAIState.shared

    var body: some View {
        if let problem = state.marksProblem {
            Label(problem + " " + PauseWording.unreadable, systemImage: "exclamationmark.triangle").font(.footnote)
        } else if let pause = state.runningPause {
            running(pause)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Button("Pause", systemImage: "pause.circle") { state.pause() }
                    .buttonStyle(.bordered)
                    .disabled(!state.marksLoaded)
                    .accessibilityLabel("Pause, mark time as Private")
                    .accessibilityHint(PauseWording.before)
                Text(PauseWording.before).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func running(_ pause: PrivateStretch) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { buttons }
                VStack(alignment: .leading, spacing: 6) { buttons }
            }
            // Counts on while the screen is open, so a pause left on for days says so.
            TimelineView(.periodic(from: .now, by: 30)) { _ in
                VStack(alignment: .leading, spacing: 4) {
                    VStack(alignment: .leading, spacing: 2) {
                        Label("Private \(pause.times)", systemImage: "lock.fill").font(.headline)
                        Text("On for \(PauseWording.length(pause.duration(at: .now())))").font(.subheadline)
                    }
                    .accessibilityElement(children: .combine)
                    if pause.clockMoved(at: .now()) {
                        Label(PauseWording.clockChanged, systemImage: "clock.badge.exclamationmark").font(.footnote)
                    }
                }
            }
            Text(PauseWording.keepsRecording).font(.footnote)
            if let problem = state.pauseProblem {
                Label(problem, systemImage: "exclamationmark.triangle").font(.footnote)
            }
        }
    }

    @ViewBuilder private var buttons: some View {
        if state.pauseEnding {
            Label(PauseWording.ending, systemImage: "hourglass").font(.headline)
        } else {
            Button("Resume", systemImage: "play.circle") { state.resume() }
                .buttonStyle(.borderedProminent)
                .accessibilityLabel("Resume, stop marking time as Private")
            if state.pauseUnsaved {
                Button("Save Again") { state.savePauseAgain() }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Save this pause again")
            }
        }
    }
}

/// The running pause, the finished ones and what a pause does and doesn't cover.
struct PausesView: View {
    @State private var state = KeeperAIState.shared
    @State private var removing: PrivateStretch?

    var body: some View {
        List {
            Section {
                PauseControls()
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text(PauseWording.partly)
                    Text(PauseWording.margin)
                    Text(PauseWording.flatBattery)
                    Text(PauseWording.turnOff)
                }
            }
            if state.privacyReadable {
                Section("Finished pauses") {
                    if state.finishedPauses.isEmpty {
                        Text("None yet").foregroundStyle(.secondary)
                    }
                    ForEach(state.finishedPauses, id: \.self) { pause in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(pause.times)
                            Text(PauseWording.length(pause.duration(at: .now()))).font(.footnote).foregroundStyle(.secondary)
                            if pause.clockChanged {
                                Label(PauseWording.clockChanged, systemImage: "clock.badge.exclamationmark").font(.footnote)
                            }
                            if let problem = state.removalProblem(pause) {
                                Label(problem, systemImage: "exclamationmark.triangle").font(.footnote)
                            }
                            Button("Remove", systemImage: "trash", role: .destructive) { removing = pause }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("Remove the pause \(pause.times)")
                        }
                    }
                }
            }
        }
        .navigationTitle("Pauses")
        .confirmationDialog("Remove this pause?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { pause in
            Button("Remove Pause", role: .destructive) { state.removePause(pause) }
            Button("Cancel", role: .cancel) {}
        } message: { pause in
            Text(pause.times + "\n" + PauseWording.removeWarning)
        }
    }
}
