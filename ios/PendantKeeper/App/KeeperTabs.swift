import Foundation

/// Keeper's tabs from parity plan Phase 3 (§4): Today · Ask · Recordings · Pendant. Reminders join in Phase 4.
///
/// The layout is an open owner decision [A]. To go back to the earlier four tabs (Today · Recordings · Sync ·
/// Archive), change the `TabView` in `PendantKeeperApp.swift` back and drop `.ask` and `.pendant` here; the Sync
/// and Archive screens themselves are unchanged, and the Pendant tab only switches between them.
enum KeeperTab: String, CaseIterable, Hashable, Sendable {
    case today
    case ask
    case recordings
    case pendant

    var title: String {
        switch self {
        case .today: "Today"
        case .ask: "Ask"
        case .recordings: "Recordings"
        case .pendant: "Pendant"
        }
    }

    var systemImage: String {
        switch self {
        case .today: "calendar"
        case .ask: "bubble.left.and.text.bubble.right"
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

/// The Pendant tab: the Sync screen (with the Pendant card) and the Archive screen, one at a time.
struct PendantTab: View {
    @State private var section: PendantTabSection = .sync

    var body: some View {
        Group {
            switch section {
            case .sync: SyncTab()
            case .archive: ArchiveTab()
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            Picker("Pendant", selection: $section) {
                ForEach(PendantTabSection.allCases, id: \.self) { section in
                    Text(section.title).tag(section)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            .padding(.vertical, 8)
            .background(.bar)
        }
    }
}
#endif
