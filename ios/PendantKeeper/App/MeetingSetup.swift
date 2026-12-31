import Foundation

/// Navigation only. Advancing through the guide never authorizes a hand-off.
enum NotesSetupStep: String, CaseIterable {
    case account, shortcut, condition, model, save, schedule, access

    var number: Int {
        switch self {
        case .account: 1
        case .shortcut, .condition, .model, .save: 2
        case .schedule: 3
        case .access: 4
        }
    }

    var title: String {
        switch self {
        case .account: "Connect ChatGPT"
        case .shortcut: "Start a shortcut"
        case .condition: "Skip empty runs"
        case .model: "Ask ChatGPT"
        case .save: "Bring notes back"
        case .schedule: "Choose when it runs"
        case .access: "Meeting access"
        }
    }

    var next: Self? { Self.allCases.drop { $0 != self }.dropFirst().first }
    var previous: Self? { Self.allCases.prefix { $0 != self }.last }

    func next(installer: Bool) -> Self? {
        self == .shortcut && installer ? .schedule : next
    }

    func previous(installer: Bool) -> Self? {
        self == .schedule && installer ? .shortcut : previous
    }

    static func resume(_ saved: String, hasDraft: Bool) -> Self {
        Self(rawValue: saved) ?? (hasDraft ? .access : .account)
    }

    static func accountMenu(major: Int) -> String {
        major >= 27 ? "Siri" : "Apple Intelligence & Siri"
    }
}

/// Send no text with a link. In particular, never run an existing shortcut based on its name.
enum SetupDestination {
    case settings, create, shortcuts

    func url(settingsURL: String) -> URL? {
        switch self {
        case .settings: URL(string: settingsURL)
        case .create: URL(string: "shortcuts://create-shortcut")
        case .shortcuts: URL(string: "shortcuts://")
        }
    }
}

#if canImport(UIKit) && KEEPER_AI_NETWORK
import PendantAssistant
import PendantModels
import SwiftUI
import UIKit

/// Keep the entry points separate. Watching TV needs neither a ChatGPT account nor transcript access.
@available(iOS 26.0, *)
struct MeetingSetupRows: View {
    private enum Destination: String, Identifiable {
        case notes, tv
        var id: String { rawValue }
    }

    let refresh: () -> Void
    @State private var destination: Destination?
    @AppStorage("keeper.meetingAutomation.enabledSince") private var since: Double = 0
    @AppStorage("keeper.meetingAutomation.lastSave") private var lastSave: Double = 0
    @AppStorage("keeper.notesGuide.page") private var page = ""

    private var notesStatus: String {
        if since > 0 && lastSave >= since {
            return "Draft saved " + Date(timeIntervalSince1970: lastSave).formatted(.relative(presentation: .named))
        }
        if NotesSetupStep.resume(page, hasDraft: lastSave > 0) == .access {
            return since > 0 ? "Waiting for a draft" : "Sharing off"
        }
        if since > 0 { return "Sharing on · Continue setup" }
        return page.isEmpty ? "Set up automatic drafts" : "Continue setup"
    }

    var body: some View {
        Section {
            Button { destination = .notes } label: {
                HStack {
                    Label {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("ChatGPT meeting notes")
                            Text(notesStatus).font(.caption).foregroundStyle(.secondary)
                        }
                    } icon: { Image(systemName: "sparkles") }
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                }
            }
            Button { destination = .tv } label: {
                HStack {
                    Label("TV & playback filtering", systemImage: "tv")
                    Spacer()
                    TimelineView(.periodic(from: .now, by: 60)) { context in
                        Text(PlaybackTimes.saved.watching(at: context.date) ? "Manual" : "Automatic")
                            .foregroundStyle(.secondary)
                    }
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .sheet(item: $destination, onDismiss: refresh) { choice in
            switch choice {
            case .notes: MeetingNotesSetup()
            case .tv: TVModeSetup()
            }
        }
    }
}



/// iOS exposes Keeper's own Settings page, not a public link to the system's ChatGPT extension.
private struct SetupButton: View {
    let title: String
    let destination: SetupDestination
    @State private var failed = false

    var body: some View {
        Button {
            Task { @MainActor in
                guard let url = destination.url(settingsURL: UIApplication.openSettingsURLString) else {
                    failed = true
                    return
                }
                failed = !(await UIApplication.shared.open(url))
            }
        } label: {
            Label(title, systemImage: "arrow.up.right").frame(maxWidth: .infinity, minHeight: 34)
        }
        .buttonStyle(.borderedProminent)
        .alert("Couldn’t open the app", isPresented: $failed) {
            Button("OK", role: .cancel) {}
        } message: {
            if destination == .settings {
                Text("Open the gray Settings app on your iPhone. Look for Siri in the main list.")
            } else {
                Text("Look for Shortcuts on your iPhone. If you removed it, reinstall Apple’s Shortcuts app from the App Store.")
            }
        }
    }
}

private struct GuideRow: View {
    let icon: String
    let title: String
    let detail: String

    init(_ icon: String, _ title: String, _ detail: String) {
        self.icon = icon
        self.title = title
        self.detail = detail
    }

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: icon).foregroundStyle(.tint).accessibilityHidden(true)
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }
}

struct ChatGPTAccountGuide: View {
    @Environment(\.scenePhase) private var phase
    @State private var availability: ProviderAvailability?
    private let major = ProcessInfo.processInfo.operatingSystemVersion.majorVersion

    var body: some View {
        Section {
            GuideRow("gearshape", "Start in iPhone Settings",
                     "The button opens Keeper’s page. Tap Back until you see the main Settings list.")
            GuideRow("sparkles", NotesSetupStep.accountMenu(major: major),
                     major >= 27 ? "Tap ChatGPT → Set Up. If you see Set Up Extensions or Extensions, tap that, then ChatGPT → Use Extension."
                                 : "Scroll down to Extensions and tap ChatGPT.")
            GuideRow("person.crop.circle", "Sign in to ChatGPT",
                     major >= 27 ? "Follow the prompts to sign in. If ChatGPT is already on, look for Sign In."
                                 : "Tap Set Up, then Use ChatGPT with an Account. If it’s already on, tap Sign In or check your account.")
            SetupButton(title: "Open iPhone Settings", destination: .settings)
        } footer: {
            Text("Use the account with your plan. Keeper can’t see which account is signed in.")
        }
        Section {
            if case .unavailable(let reason) = availability {
                Label(reason, systemImage: "info.circle").foregroundStyle(.secondary)
            }
            DisclosureGroup("Can’t find ChatGPT?") {
                Text("Check that Apple Intelligence is on. Search Settings for Siri. If you see Use Extension under ChatGPT, turn it on.")
                Text("Screen Time can hide ChatGPT. Check Content & Privacy Restrictions → Intelligence & Siri → Intelligence Extensions. A work or school policy may also restrict it.")
                Text("Availability depends on your iPhone, language and region. Keeper’s local notes still work without ChatGPT.")
            }
        }
        .task(id: phase) {
            if #available(iOS 26.0, *), phase == .active { availability = AppleOnDeviceProvider.systemAvailability() }
        }
    }
}

@available(iOS 26.0, *)
private struct MeetingNotesSetup: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("keeper.notesGuide.page") private var page = ""
    @AppStorage("keeper.meetingAutomation.enabledSince") private var since: Double = 0
    @AppStorage("keeper.meetingAutomation.lastSave") private var lastSave: Double = 0
    @AppStorage("keeper.notesGuide.manual") private var manual = false
    private let template = Bundle.main.url(forResource: "Keeper Notes", withExtension: "shortcut",
                                           subdirectory: "Shortcuts")

    private var installer: Bool { template != nil && !manual }

    private var step: NotesSetupStep {
        .resume(page, hasDraft: lastSave > 0)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Step \(step.number) of 4").font(.subheadline).foregroundStyle(.secondary)
                        ProgressView(value: Double(step.number), total: 4).accessibilityHidden(true)
                        Text(installer && step == .shortcut ? "Add Keeper Notes" : step.title).font(.title2.bold())
                    }
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                }
                if step != .access && since > 0 {
                    NavigationLink("Meeting sharing is on · Manage") {
                        List { access }
                            .navigationTitle("Meeting access")
                            .navigationBarTitleDisplayMode(.inline)
                    }
                }
                switch step {
                case .account:
                    if installer {
                        Section {
                            GuideRow("person.crop.circle", "Sign in to the ChatGPT app",
                                     "Open ChatGPT on this iPhone and check that you’re using the account with your plan. Return here to add Keeper Notes.")
                            Button("Use Apple’s ChatGPT extension instead") { manual = true }
                        }
                    } else {
                        ChatGPTAccountGuide()
                        if template != nil {
                            Button("Use the ready-made shortcut") { manual = false }
                        }
                    }
                case .shortcut where installer:
                    if let template {
                        Section {
                            ShareLink(item: template) {
                                Label("Add to Shortcuts", systemImage: "plus.app")
                                    .frame(maxWidth: .infinity, minHeight: 36)
                            }
                            .buttonStyle(.borderedProminent)
                            Text("Choose Shortcuts and confirm Add Shortcut. If Shortcuts isn’t listed, choose Save to Files and open Keeper Notes there.")
                            Text("This adds the steps to get a meeting, ask ChatGPT in a new chat and save the draft in Keeper. No meeting is sent when you add it.")
                            Button("Set up manually instead") {
                                manual = true
                                page = NotesSetupStep.account.rawValue
                            }
                        }
                    }
                case .shortcut, .condition, .model, .save: buildShortcut
                case .schedule: schedule
                case .access: access
                }
                if step == .account || step == .access {
                    Section {
                        DisclosureGroup("What does ChatGPT get?") {
                            GuideRow("iphone", "Transcription stays on iPhone",
                                     "Apple turns speech into text locally. Keeper sends no audio or saved speaker labels to ChatGPT.")
                            GuideRow("text.bubble", "Optional meeting drafts",
                                     "When you allow access, a shortcut can send one eligible transcript, timestamps and a note-writing prompt per run. Private and unverified recordings are excluded.")
                            Text("Notes ready means a shortcut saved a draft. Keeper can’t check your ChatGPT account or see how much of your plan you’ve used.")
                        }
                    }
                }
            }
            .listSectionSpacing(.compact)
            .id(step)
            .safeAreaInset(edge: .bottom) {
                if let next = step.next(installer: installer) {
                    VStack(spacing: 6) {
                        Text("Return here after each step. Keeper saves your place.")
                            .font(.caption).foregroundStyle(.secondary)
                        Button {
                            page = next.rawValue
                        } label: {
                            Label(step == .account ? "I’m signed in" :
                                    (installer && step == .shortcut ? "I added Keeper Notes" : "Next"),
                                  systemImage: "arrow.right.circle")
                                .frame(maxWidth: .infinity, minHeight: 32)
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                    .background(.bar)
                }
            }
            .navigationTitle("ChatGPT meeting notes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let previous = step.previous(installer: installer) {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { page = previous.rawValue } label: { Label("Back", systemImage: "chevron.left") }
                    }
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }

    private var buildShortcut: some View {
        Section {
            switch step {
            case .shortcut:
                GuideRow("plus.square", "New shortcut", "The button opens a blank editor. Name the shortcut Keeper Notes.")
                GuideRow("1.circle.fill", "Get Next Keeper Meeting", "In Search Actions, search for Keeper and tap this action.")
                SetupButton(title: "Create a shortcut", destination: .create)
            case .condition:
                GuideRow("2.circle.fill", "If", "Search for If and add it below Get Next Keeper Meeting.")
                GuideRow("checkmark.circle", "Has any value", "Tap the condition and choose has any value. This skips ChatGPT when there’s no meeting.")
            case .model:
                GuideRow("3.circle.fill", "Use Model", "Add this action inside If, above Otherwise. Choose ChatGPT as the extension model.")
                GuideRow("text.bubble", "Prompt", "Tap the prompt and select the result of Get Next Keeper Meeting. It already includes the instructions.")
                GuideRow("textformat", "Output", "Choose Text. Leave Follow Up off so the shortcut can continue on its own.")
            case .save:
                GuideRow("4.circle.fill", "Save Keeper Meeting Notes", "Add this below Use Model, still above Otherwise.")
                GuideRow("doc.text", "Original Meeting", "Select the result of Get Next Keeper Meeting.")
                GuideRow("sparkles", "Notes", "Select the response from Use Model. Save the shortcut.")
            default: EmptyView()
            }
            SetupButton(title: step == .shortcut ? "Return to Shortcuts" : "Back to Shortcuts", destination: .shortcuts)
        } footer: {
            if step == .model || step == .save {
                Text("To use a result, tap the field, choose Select Variable, then tap the output under the earlier action. Don’t type its name.")
            }
        }
    }

    private var schedule: some View {
        Section {
            GuideRow("clock.arrow.circlepath", "Automation", "In Shortcuts, tap Automation, then + or New Automation.")
            GuideRow("envelope", "App → Is Opened", "Choose an app you open often, such as Mail. Select Run Immediately and tap Next.")
            GuideRow("checkmark.circle", "Keeper Notes", "Choose the shortcut you just made. Confirm any prompts.")
            SetupButton(title: "Open Shortcuts", destination: .shortcuts)
        } footer: {
            Text("Each time you open the chosen app while unlocked, the shortcut can check for a meeting. You don’t need to open Keeper.")
        }
    }

    private var access: some View {
        Group {
            Section {
                Toggle("Allow meeting text in Shortcuts", isOn: Binding(
                    get: { since > 0 },
                    set: { since = $0 ? Date().timeIntervalSince1970 : 0 }
                ))
            } footer: {
                Text("While unlocked, any shortcut you run can get one verified, non-Private meeting per run without asking again. Only meetings starting after you turn this on qualify. Your shortcut decides where text goes. ChatGPT may save it to your account. Turning this off stops new requests.")
            }
            Section {
                if lastSave > 0 {
                    GuideRow("checkmark.circle", "Last draft saved",
                             Date(timeIntervalSince1970: lastSave).formatted(date: .abbreviated, time: .shortened))
                } else {
                    GuideRow("clock", "No draft saved yet", "Look for Notes ready on Today after a meeting. Apple may ask for permission on the first run.")
                }
                if step == .access {
                    Button("Review setup") { page = NotesSetupStep.account.rawValue }
                }
                SetupButton(title: "Open Shortcuts", destination: .shortcuts)
                DisclosureGroup("When will notes appear?") {
                    Text("Each run checks the last 24 hours for a work conversation that ended at least two minutes ago. Timing depends on sync, transcription and iOS. Keeper keeps up to 128 requests and drafts on this phone.")
                }
            }
        }
    }
}


@available(iOS 26.0, *)
private struct TVModeSetup: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var watching = PlaybackTimes.saved.watching(at: Date())

    var body: some View {
        NavigationStack {
            List {
                Section("Automatic filtering") {
                    Text("Keeper looks for signs of a broadcast in saved speech. It can also check short parts of the saved audio on this iPhone. Likely playback is grouped separately in Conversations and left out of automatic suggestions. Recordings and search still include it.")
                    Text("TV dialogue can sound like a conversation. Open Likely playback under a date to review anything Keeper grouped there.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section {
                    Toggle("Watching TV", isOn: Binding(
                        get: { watching },
                        set: { next in
                            PlaybackTimes.saved.setWatching(next, at: Date())
                            NotificationCenter.default.post(name: .keeperPlaybackChanged, object: nil)
                            watching = next
                        }
                    ))
                } header: {
                    Text("Optional override")
                } footer: {
                    Text("Use this while watching on any screen. Keeper skips this time for reminder suggestions, weekly commitments and automatic meeting notes. Real conversations can be missed. Audio and transcripts stay available. TV mode ends after four hours.")
                }
                Section("Watching on this iPhone?") {
                    DisclosureGroup("Use an app shortcut instead") {
                        GuideRow("1.circle", "When Netflix opens",
                                 "In Shortcuts, tap Automation → + → App. Choose Netflix or another video app, Is Opened and Run Immediately.")
                        GuideRow("tv", "Set Keeper TV Mode",
                                 "Tap Next and create a blank automation. Add this action, turn Watching TV on and save.")
                        GuideRow("2.circle", "When Netflix closes",
                                 "Repeat for Is Closed. Use the same action with Watching TV off.")
                        SetupButton(title: "Open Shortcuts", destination: .shortcuts)
                    }
                }
            }
            .task(id: phase) {
                while phase == .active && !Task.isCancelled {
                    watching = PlaybackTimes.saved.watching(at: Date())
                    try? await Task.sleep(for: .seconds(60))
                }
            }
            .navigationTitle("Playback filtering")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}
#endif
