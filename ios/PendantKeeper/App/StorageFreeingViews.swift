#if canImport(SwiftUI)
import SwiftUI
import PendantCore

struct StorageFreeingSettings: View {
    let hasPassedTrial: Bool
    let pending: Bool
    /// Bind the saved owner preference even while an operation is pending.
    let ownerWantsAutomatic: Bool
    let canStartTrial: Bool
    let notice: String?
    let setAutomatic: (Bool) -> Void
    let startTrial: () -> Void
    @State private var confirming = false

    var body: some View {
        Section("Pendant storage") {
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
