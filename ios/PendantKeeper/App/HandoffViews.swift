import PendantAssistant
import PendantModels
import PendantTranscripts
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// The Private switch for a day or a recording (§4.3). A Private item is never sent off the iPhone or
/// handed to another app.
struct PrivateMarkSection: View {
    enum Subject {
        /// A day as it is listed: `shown` is the absolute interval its passages were grouped by, in
        /// `timeZone`. A mark stores exactly that interval.
        case day(String, shown: DateInterval?, timeZone: String)
        /// A recording with its audio's positions in the archive now. A mark stores exactly them, and
        /// turning it off removes exactly them, nothing else. `span` is when it was recorded.
        case recording(String, range: RecordingRange?, span: DateInterval)
    }
    let subject: Subject
    @State private var state = KeeperAIState.shared

    var body: some View {
        Section {
            Toggle("Private", isOn: Binding(get: { isPrivate }, set: { value in
                switch subject {
                case let .day(day, shown?, zone): state.setPrivate(value, day: day, shown: shown, timeZone: zone)
                case .day: break
                case let .recording(_, range?, _): state.setPrivate(value, recording: range)
                case .recording: break
                }
            }))
            .disabled(state.marksProblem != nil || !state.marksLoaded || !canMark)
            if let problem = state.marksProblem ?? markProblem {
                Label(problem, systemImage: "exclamationmark.triangle").font(.footnote)
            }
            // A pause keeps this Private whatever the switch shows, so an "off" is never left unexplained.
            let pauses = state.pauses(covering: span)
            if !pauses.isEmpty {
                Label(PauseWording.covering(isDay: isDay, times: pauses.map(\.times).joined(separator: "; ")), systemImage: "pause.circle")
                    .font(.footnote)
            }
            if case let .day(day, shown, zone) = subject {
                let zones = state.otherZonesMarked(day: day, shown: shown, timeZone: zone)
                if !zones.isEmpty {
                    Text("This date is also marked Private as listed in \(zones.joined(separator: ", ")). Recordings from those hours stay on this iPhone.")
                        .font(.footnote)
                }
            }
        } footer: {
            switch subject {
            case .day: Text("A Private day's recordings stay on this iPhone: they are never handed to another app or sent to a model off the iPhone.")
            case .recording: Text("A Private recording stays on this iPhone: it is never handed to another app or sent to a model off the iPhone.")
            }
        }
    }

    private var isDay: Bool {
        if case .day = subject { return true }
        return false
    }

    /// The time the day or the recording covers.
    private var span: DateInterval? {
        switch subject {
        case let .day(_, shown, _): shown
        case let .recording(_, _, span): span
        }
    }

    private var canMark: Bool {
        switch subject {
        case .day(_, nil, _), .recording(_, nil, _): return false
        default: return true
        }
    }

    private var markProblem: String? {
        switch subject {
        case let .day(day, shown, zone): state.markProblem(day: day, shown: shown, timeZone: zone)
        case let .recording(_, range, _): state.markProblem(recording: range)
        }
    }

    private var isPrivate: Bool {
        switch subject {
        case let .day(day, shown, zone): state.isPrivate(day: day, shown: shown, timeZone: zone)
        case let .recording(_, range, _): state.isPrivate(recording: range)
        }
    }
}

/// A hand-off the owner asked for: the app and what to send.
struct HandoffRequest: Identifiable {
    let id = UUID()
    let target: HandoffTarget
    let selection: HandoffSelection
}

extension EnvironmentValues {
    /// Opens the hand-off sheet. Each library tab presents it once from its navigation stack, so a
    /// button inside a list never owns a sheet of its own.
    @Entry var presentHandoff: (@MainActor @Sendable (HandoffRequest) -> Void)? = nil
}

/// "Ask ChatGPT", "Ask Gemini" and "Ask Claude" for a selection, as a toolbar menu. Each opens a
/// sheet that shows the text's size and hands it to the chosen app through the share sheet.
struct AskAppsMenu: View {
    let selection: HandoffSelection
    @Environment(\.presentHandoff) private var present

    var body: some View {
        // Nothing to offer while transcript export is off (`KeeperFeatures.transcriptExport`).
        if KeeperFeatures.transcriptExport { menu }
    }

    private var menu: some View {
        Menu {
            ForEach(HandoffTarget.allCases) { app in
                Button(app.actionTitle) { present?(HandoffRequest(target: app, selection: selection)) }
            }
        } label: {
            Label("Ask another app", systemImage: "square.and.arrow.up")
        }
        .disabled(present == nil)
    }
}

/// The same actions as rows, for a day or a recording.
struct AskAppsSection: View {
    let selection: HandoffSelection
    @Environment(\.presentHandoff) private var present

    var body: some View {
        // Nothing to offer while transcript export is off (`KeeperFeatures.transcriptExport`).
        if KeeperFeatures.transcriptExport { section }
    }

    private var section: some View {
        Section {
            ForEach(HandoffTarget.allCases) { app in
                Button(app.actionTitle) { present?(HandoffRequest(target: app, selection: selection)) }
                    .disabled(present == nil)
            }
        } header: {
            Text("Ask with your subscription")
        } footer: {
            Text("Hands the transcript text to the app you choose, which answers under your own account. Keeper sends nothing itself. Private recordings are left out.")
        }
    }
}

struct HandoffSheet: View {
    let target: HandoffTarget
    let selection: HandoffSelection
    @Environment(\.dismiss) private var dismiss
    @State private var state = KeeperAIState.shared
    @State private var question = ""
    @State private var includeDailyNote = false
    @State private var payload: HandoffPayload?
    @State private var refusal: String?
    @State private var notice: String?
    @State private var sharing: ShareItem?
    /// The inputs the current text was composed from. Share waits until it matches what is typed.
    @State private var composedFrom: String?
    /// Counts changes to the transcript library, so new passages (which can make a recording Private
    /// without a mark change) compose the text again.
    @State private var transcriptChanges = 0

    private var inputs: String { "\(question)|\(includeDailyNote)" }

    /// What the share sheet offers. It holds the payload, not its text: the text is handed over only
    /// when an app asks for it, after the last check (`KeeperAIState.releaseForShare`).
    private struct ShareItem: Identifiable {
        let id = UUID()
        let payload: HandoffPayload
    }

    var body: some View {
        Form {
            Section(selection.title) {
                TextField("Question (optional)", text: $question, axis: .vertical)
                    .lineLimit(1...4)
                if selection.offersDailyNote {
                    Toggle("Include the daily note", isOn: $includeDailyNote)
                }
            }
            Section {
                if let refusal {
                    Label(refusal, systemImage: "lock.fill")
                } else if let payload {
                    LabeledContent("Recordings", value: payload.sourceRecordingIDs.count.formatted())
                    LabeledContent("Passages", value: payload.passageCount.formatted())
                    LabeledContent("Size", value: "\(payload.wordCount.formatted()) words · \(payload.characterCount.formatted()) characters")
                    if payload.leftOutPrivate > 0 {
                        Label("\(payload.leftOutPrivate.formatted()) Private \(payload.leftOutPrivate == 1 ? "item stays" : "items stay") on this iPhone",
                              systemImage: "lock.fill")
                    }
                    if payload.truncated {
                        Label("Too long to send whole: \(payload.truncatedPassages.formatted()) later \(payload.truncatedPassages == 1 ? "item was" : "items were") left out, and the text says so. Choose less to include them.",
                              systemImage: "scissors")
                    }
                } else {
                    ProgressView("Preparing text")
                }
                if let notice { Text(notice).font(.footnote) }
            } header: {
                Text("What \(target.appName) receives")
            } footer: {
                Text("Keeper opens the share sheet with this text. Choose \(target.appName) there; if it is not listed, choose Copy and paste it into \(target.appName). \(target.appName) answers under your own account. Keeper makes no network request and never uses \(target.appName)'s sign-in.")
            }
            if let payload {
                Section("Preview") {
                    Text(verbatim: String(payload.text.prefix(1_500)) + (payload.text.count > 1_500 ? "…" : ""))
                        .font(.footnote.monospaced())
                        // Not selectable: text leaves only through Share…, which checks it first.
                }
            }
        }
        .navigationTitle(target.actionTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Share…") { Task { await share() } }
                    .disabled(payload == nil || refusal != nil || composedFrom != inputs)
            }
        }
        .task {
            guard let store = try? KeeperTranscripts.existingStore() else { return }
            for await _ in await store.updates() {
                transcriptChanges += 1
            }
        }
        .task(id: "\(inputs)|\(state.revision)|\(transcriptChanges)") {
            // Wait for typing to pause before composing again.
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            await compose()
        }
        .sheet(item: $sharing) { item in
            ShareSheet(source: CheckedShareText(release: { [state, payload = item.payload] in state.releaseForShare(payload) }))
                .ignoresSafeArea()
        }
        .onChange(of: state.shareRefusals) {
            // Refused as the app took it: nothing was shared. Compose again for the owner to check.
            sharing = nil
            notice = Self.changedNotice
            Task { await compose() }
        }
    }

    static let changedNotice = "Something changed, so nothing was shared. Check the text again, then share."

    private func compose() async {
        let from = inputs
        do {
            let composed = try await state.compose(selection, question: question, includeDailyNote: includeDailyNote)
            guard !Task.isCancelled else { return }
            payload = composed
            refusal = nil
            composedFrom = from
        } catch let error as HandoffRefusal {
            guard !Task.isCancelled else { return }
            payload = nil
            refusal = error.message
            // No new text to check, so no "prepared again" notice: the refusal says what happened.
            notice = nil
        } catch {
            guard !Task.isCancelled else { return }
            payload = nil
            refusal = "The transcripts could not be read."
            notice = nil
        }
    }

    /// Checks the text once more just before the share sheet opens: the settings revision, and each
    /// source recording against the Private marks and its transcript as they stand now. A passage
    /// transcribed on a marked day while the preview was open makes its recording Private without a
    /// mark change. If anything changed, composes again and asks the owner to check the text.
    private func share() async {
        guard let current = payload else { return }
        let from = composedFrom
        guard await state.isReleasable(current) else {
            await compose()
            // Only when there is new text to check; otherwise the refusal alone says what happened.
            notice = payload == nil || refusal != nil ? nil
                : "Private marks or transcripts changed, so the text was prepared again. Check it and share again."
            return
        }
        // The owner may have edited the question, or the text been composed again, during the check.
        guard payload == current, composedFrom == from, from == inputs else { return }
        // Synchronously, before the sheet opens. The same check runs again when the app the owner picks
        // asks for the text (`releaseForShare`), which is the hand-over itself.
        guard state.isCurrent(current) else {
            await compose()
            notice = Self.changedNotice
            return
        }
        notice = nil
        sharing = ShareItem(payload: current)
    }
}

#if canImport(UIKit)
/// The system share sheet with plain text. The owner picks the app; Keeper cannot choose it for them.
struct ShareSheet: UIViewControllerRepresentable {
    let source: CheckedShareText

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [source], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// The share sheet's text, handed over only when the app the owner picked asks for it (Copy, which
/// writes it to the pasteboard, included): `release` runs the last synchronous check at that moment
/// and gives the text, or nil, in which case nothing is shared.
final class CheckedShareText: NSObject, UIActivityItemSource {
    private let release: @MainActor @Sendable () -> String?

    init(release: @escaping @MainActor @Sendable () -> String?) {
        self.release = release
        super.init()
    }

    nonisolated func activityViewControllerPlaceholderItem(_ activityViewController: UIActivityViewController) -> Any {
        ""
    }

    nonisolated func activityViewController(_ activityViewController: UIActivityViewController,
                                            itemForActivityType activityType: UIActivity.ActivityType?) -> Any? {
        let release = self.release
        return MainActor.assumeIsolated { release() }
    }
}
#endif

/// AI notes saved from Shortcuts for a day, with their source label. Shown as plain text: no links,
/// images or Markdown are rendered.
struct AINotesSection: View {
    let day: String
    @State private var state = KeeperAIState.shared

    var body: some View {
        let notes = state.notes(on: day)
        if !notes.isEmpty || state.notesProblem != nil || state.noteChangeProblem != nil {
            Section {
                if let problem = state.notesProblem ?? state.noteChangeProblem {
                    Label(problem, systemImage: "exclamationmark.triangle").font(.footnote)
                }
                ForEach(notes) { note in
                    VStack(alignment: .leading, spacing: 4) {
                        if let title = note.title { Text(verbatim: title).font(.headline) }
                        // Not selectable: AI notes never leave Keeper, not even by Copy.
                        Text(verbatim: note.text)
                        Text(verbatim: "\(note.sourceLabel) · \(note.created.formatted(date: .omitted, time: .shortened))")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .onDelete { offsets in offsets.map { notes[$0].id }.forEach(state.deleteNote) }
            } header: {
                Text("AI notes")
            } footer: {
                Text("Saved from Shortcuts. AI notes stay on this iPhone and in its backup, and are never handed to another app.")
            }
        }
    }
}

/// What Today adds to a day: its Private switch, the Ask actions and its AI notes. `listed` is the
/// day as the screen read it, with the interval its passages were grouped by.
struct KeeperDayAccessory: View {
    let listed: TranscriptDay

    var body: some View {
        AINotesSection(day: listed.day)
        PrivateMarkSection(subject: .day(listed.day, shown: listed.shown, timeZone: listed.timeZoneIdentifier))
        // Transcript export is off in this release (`KeeperFeatures.transcriptExport`).
        if KeeperFeatures.transcriptExport {
            AskAppsSection(selection: .day(listed.day))
        }
    }
}
