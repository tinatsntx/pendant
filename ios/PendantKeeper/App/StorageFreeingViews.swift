#if canImport(SwiftUI)
import SwiftUI
import PendantCore

struct StorageFreeingSettings: View {
    let autoFreeAfterSync: Bool
    let canToggleAutoFree: Bool
    let hasPassedTrial: Bool
    let pending: Bool
    /// Bind the saved owner preference even while an operation is pending.
    let ownerWantsAutomatic: Bool
    let canStartTrial: Bool
    let canFreeBacklog: Bool
    let manualFreeBlock: String?
    let isFreeingBacklog: Bool
    let backlogFreed: Int?
    let backlogTarget: Int?
    let backlogPercentFree: Int?
    let notice: String?
    let setAutoFree: (Bool) -> Void
    let setAutomatic: (Bool) -> Void
    let startTrial: () -> Void
    let startBacklogFree: () -> Void
    let stopBacklogFree: () -> Void
    @State private var confirming = false
    @State private var confirmingBacklog = false
    @State private var confirmingAutoFree = false

    private var visibleNotice: String? {
        guard let notice, !notice.isEmpty else { return nil }
        if autoFreeAfterSync && !hasPassedTrial && !pending && notice.contains("Run the first storage-free trial again") {
            return nil
        }
        return notice
    }

    var body: some View {
        Section {
            if let freed = backlogFreed, let target = backlogTarget {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: Double(min(freed, max(1, target))), total: Double(max(1, target)))
                    Text("Freeing space: \(freed.formatted()) of \(target.formatted()) pages"
                         + (backlogPercentFree.map { " (\($0)% free)" } ?? ""))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Button("Stop freeing", role: .destructive, action: stopBacklogFree)
            } else if isFreeingBacklog {
                HStack {
                    ProgressView()
                    Text("Preparing to free space on Pendant…")
                        .foregroundStyle(.secondary)
                }
                Button("Stop freeing", role: .destructive, action: stopBacklogFree)
            } else if let manualFreeBlock {
                Label(manualFreeBlock, systemImage: "exclamationmark.triangle").font(.footnote)
                Text("Use Sync on the Pendant tab to check for new recordings.").font(.footnote)
            } else {
                Button("Free space on Pendant") { confirmingBacklog = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canFreeBacklog)
                    .confirmationDialog("Free space on Pendant?", isPresented: $confirmingBacklog) {
                        Button("Free space on Pendant", role: .destructive, action: startBacklogFree)
                    } message: {
                        Text("Deletes older recordings from your Pendant that are already saved on this iPhone, while keeping the newest 64 pages on your Pendant.")
                    }
            }
            Toggle("Auto-free Pendant space", isOn: Binding(
                get: { autoFreeAfterSync },
                set: { next in
                    if next { confirmingAutoFree = true } else { setAutoFree(false) }
                }
            ))
            .disabled(!canToggleAutoFree)
            .confirmationDialog("Turn on auto-free?", isPresented: $confirmingAutoFree) {
                Button("Turn on auto-free", role: .destructive) { setAutoFree(true) }
            } message: {
                Text("After a complete sync, Keeper checks the recordings saved on this iPhone before clearing older pages from your Pendant. It keeps at least the newest 64 pages. If your iPhone locks, Keeper can check again after unlock.")
            }
            if hasPassedTrial || pending {
                if pending && !hasPassedTrial && ownerWantsAutomatic {
                    Button("Keep automatic freeing off after trial") { setAutomatic(false) }
                }
                Button(hasPassedTrial ? "Storage-free trial passed" : "Run first storage-free trial") { confirming = true }
                    .disabled(!canStartTrial || pending)
                    .confirmationDialog("Free up to 32 verified pages on this Pendant?", isPresented: $confirming) {
                        Button("Run first storage-free trial", role: .destructive, action: startTrial)
                    } message: {
                        Text("Confirm that iCloud Backup is on and your iPhone backup is current. The Pendant permanently deletes these pages. Keeper checks the remaining pages. \(ownerWantsAutomatic ? "Passing this trial turns on automatic storage freeing." : "Automatic storage freeing will stay off.")")
                    }
            }
            if pending {
                Text("Waiting for the Pendant to confirm the last storage-free request.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if let visibleNotice {
                Text(visibleNotice)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Pendant storage")
        } footer: {
            Text("Auto-free checks the copies on this iPhone before clearing older pages from your Pendant. It keeps at least the newest 64 pages and can resume after unlock.")
        }
    }
}
#endif
