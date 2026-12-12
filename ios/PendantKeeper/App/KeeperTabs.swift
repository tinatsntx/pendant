import Foundation

/// Keeper's tabs from parity plan §4: Today · Ask · Reminders · Recordings · Pendant. Reminders joined in Phase 4a-2.
///
/// The layout is an open owner decision [A]. To go back to the earlier four tabs (Today · Recordings · Sync ·
/// Archive), change the `TabView` in `PendantKeeperApp.swift` back and drop `.ask`, `.reminders` and `.pendant`
/// here; the Sync and Archive screens themselves are unchanged, and the Pendant tab only switches between them.
/// Dropping only `.reminders` (and its `tabContent` case) takes the Reminders tab away; the to-dos stay stored.
enum KeeperTab: String, CaseIterable, Hashable, Sendable {
    case today
    case ask
    case reminders
    case recordings
    case pendant

    var title: String {
        switch self {
        case .today: "Today"
        case .ask: "Ask"
        case .reminders: "Reminders"
        case .recordings: "Recordings"
        case .pendant: "Pendant"
        }
    }

    var systemImage: String {
        switch self {
        case .today: "calendar"
        case .ask: "bubble.left.and.text.bubble.right"
        case .reminders: "checklist"
        case .recordings: "waveform"
        case .pendant: "wave.3.right.circle"
        }
    }
}

/// What the Pendant tab switches between: Sync (whose first section is the Pendant card, with battery and
/// signal) and Archive (storage, the storage-free trial, iCloud offload, transcription, export, AI settings,
/// Diagnostics and About). Both screens are the ones the Sync and Archive tabs showed; sync logic is untouched.
enum PendantTabSection: String, CaseIterable, Hashable, Sendable {
    case sync
    case archive

    var title: String {
        switch self {
        case .sync: "Sync"
        case .archive: "Archive"
        }
    }
}

#if !SWIFT_PACKAGE
import Observation
import SwiftUI

/// Which tab is shown, and a chat the Ask tab should open (from Today's Ask entry).
@MainActor
@Observable
final class KeeperNavigation {
    enum AskRequest: Hashable {
        case newChat
        case chat(String)
    }

    var tab: KeeperTab = .today
    /// Set by Today's Ask entry; the Ask tab opens it and clears it.
    var askRequest: AskRequest?

    func openAsk(_ request: AskRequest) {
        askRequest = request
        tab = .ask
    }
}

/// Which of the Pendant tab's two screens is shown.
@MainActor
@Observable
final class PendantTabSelection {
    var section: PendantTabSection = .sync
}

/// The Pendant tab: the Sync screen (with the Pendant card) and the Archive screen, one at a time. The screen not
/// shown is removed, as switching tabs did when they were tabs of their own: its tasks stop and its `onDisappear`
/// runs (Diagnostics' synthetic storage test stops; the Pendant card stops reading). What must outlive a switch
/// is held outside the screens: a full backup's iCloud download (`StorageOffloadDownloadRequest`) resumes when
/// Archive is shown again (review round 1 of PR #60, F9). Each screen shows the switch at its root only
/// (`PendantSectionPicker`), never over a page pushed inside it (Gemini G5).
struct PendantTab: View {
    @State private var selection = PendantTabSelection()

    var body: some View {
        Group {
            switch selection.section {
            case .sync: SyncTab()
            case .archive: ArchiveTab()
            }
        }
        .environment(selection)
    }
}

/// The Sync | Archive switch as the first section of a root screen's list. It scrolls with the list under the
/// screen's large title; a top safe-area inset inside the navigation stack collided with that title and smeared
/// it (Mac verify of c87a9b2). Nothing outside the Pendant tab.
struct PendantSectionPickerSection: View {
    var body: some View {
        Section {
            PendantSectionPicker()
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
        }
    }
}

/// The Pendant tab's Sync | Archive switch, drawn by each screen's root. Nothing outside the Pendant tab.
struct PendantSectionPicker: View {
    @Environment(PendantTabSelection.self) private var selection: PendantTabSelection?

    var body: some View {
        if let selection {
            Picker("Pendant", selection: Binding(get: { selection.section }, set: { selection.section = $0 })) {
                ForEach(PendantTabSection.allCases, id: \.self) { section in
                    Text(section.title).tag(section)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
    }
}
#endif
