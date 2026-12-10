#if canImport(SwiftUI)
import SwiftUI
import PendantCore

struct StorageFreeingSettings: View {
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
    let setAutomatic: (Bool) -> Void
    let startTrial: () -> Void
    let startBacklogFree: () -> Void
    let stopBacklogFree: () -> Void
    @State private var confirming = false
    @State private var confirmingBacklog = false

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
            Toggle("Automatic storage freeing", isOn: Binding(get: { hasPassedTrial && ownerWantsAutomatic }, set: setAutomatic))
                .disabled(!hasPassedTrial || (pending && !ownerWantsAutomatic))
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
            Text("Turn on iCloud Backup for this iPhone and include Keeper. Verified pages must be at least 24 hours old. Keeper retains the newest 64 pages and requires a successful supervised trial before it can automatically free older pages.")
                .font(.footnote)
            Text("Keeper can check that the files are eligible for backup. Check the last completed device backup in Settings before running the trial.")
                .font(.footnote)
            if pending { Text("Waiting for recorder status to check the previous storage-free request.") }
            if let notice { Text(notice) }
        }
    }
}
#endif
