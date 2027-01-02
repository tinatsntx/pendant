import Foundation

/// Keeper's tabs from parity plan §4: Today · Ask · Reminders · Recordings · Pendant. Reminders joined in Phase 4a-2.
/// Recaps (phase 4b-2) are not a tab: they open from Today's Recaps button and from a recap alert's tap.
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
import PendantAssistant
import SwiftUI

/// Which tab is shown, a chat the Ask tab should open (from Today's Ask entry), and the Recaps pages a tap on a recap
/// alert should open on Today (phase 4b-2).
@MainActor
@Observable
final class KeeperNavigation {
    enum AskRequest: Hashable {
        case newChat
        case chat(String)
    }

    /// Recaps pages to open on Today, numbered so a second tap on the same alert opens them again.
    struct RecapRequest: Equatable {
        let number: Int
        let pages: [RecapRoute]
    }

    var tab: KeeperTab = .today
    let pendantSelection = PendantTabSelection()

    func openPendantSync() {
        pendantSelection.section = .sync
        tab = .pendant
    }

    /// Set by Today's Ask entry; the Ask tab opens it and clears it.
    var askRequest: AskRequest?
    /// Set by a tap on a recap alert, possibly before any screen exists (a tap that launched Keeper); Today opens it
    /// once its library is shown, and clears it.
    private(set) var recapRequest: RecapRequest?
    private var recapRequests = 0

    func openAsk(_ request: AskRequest) {
        askRequest = request
        tab = .ask
    }

    /// A tap on a recap alert: Today shows the history, then the entry the alert named (`RecapRoute.pages(for:)`),
    /// on top of whatever it shows, so nothing open there is lost.
    func openRecaps(_ route: RecapAlertRoute) {
        recapRequests += 1
        recapRequest = RecapRequest(number: recapRequests, pages: RecapRoute.pages(for: route))
        tab = .today
    }

    /// The pages to open, once: Today takes them as it opens them.
    func takeRecapRequest() -> [RecapRoute]? {
        guard let request = recapRequest else { return nil }
        recapRequest = nil
        return request.pages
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
    @Environment(KeeperNavigation.self) private var navigation

    var body: some View {
        let selection = navigation.pendantSelection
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
