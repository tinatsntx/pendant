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
        Section("Pendant storage") {
            if let freed = backlogFreed, let target = backlogTarget {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: Double(min(freed, max(1, target))), total: Double(max(1, target)))
                    Text("Freeing archived pages: \(freed.formatted()) of \(target.formatted())"
                         + (backlogPercentFree.map { " (\($0)% free on Pendant)" } ?? ""))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Button("Stop freeing", role: .destructive, action: stopBacklogFree)
            } else if isFreeingBacklog {
                HStack {
                    ProgressView()
                    Text("Preparing to free archived pages…")
                        .foregroundStyle(.secondary)
                }
                Button("Stop freeing", role: .destructive, action: stopBacklogFree)
            } else {
                Button("Free archived pages on Pendant") { confirmingBacklog = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canFreeBacklog)
                    .confirmationDialog("Free archived pages on Pendant?", isPresented: $confirmingBacklog) {
                        Button("Free archived pages", role: .destructive, action: startBacklogFree)
                    } message: {
                        Text("Deletes pages on your Pendant that are already saved in this iPhone’s archive, keeping the newest 64 pages on the Pendant. Runs in safe chunks and reconnects automatically if Bluetooth pauses.")
                    }
            }
            Toggle("Automatic storage freeing", isOn: Binding(
                get: { autoFreeAfterSync },
                set: { next in
                    if next { confirmingAutoFree = true } else { setAutoFree(false) }
                }
            ))
            .disabled(!canToggleAutoFree)
            .confirmationDialog("Turn on automatic storage freeing?", isPresented: $confirmingAutoFree) {
                Button("Turn on automatic freeing", role: .destructive) { setAutoFree(true) }
            } message: {
                Text("After each complete sync saves recordings to this iPhone, Keeper will automatically free older archived pages on your Pendant, always keeping the newest 64 pages.")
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
            Text("When Automatic storage freeing is on, Keeper frees archived pages on your Pendant after each complete sync while keeping the newest 64 pages. Turn on iCloud Backup for this iPhone and include Keeper in iOS Settings.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            if pending { Text("Waiting for recorder status to check the previous storage-free request.") }
            if let visibleNotice { Text(visibleNotice).font(.footnote) }
        }
    }
}
#endif
