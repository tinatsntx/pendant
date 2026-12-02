#if canImport(SwiftUI)
import SwiftUI
import PendantCore

struct StorageFreeingSettings: View {
    let hasPassedTrial: Bool
    let pending: Bool
    /// Bind the saved owner preference even while an operation is pending.
    let ownerWantsAutomatic: Bool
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
            Button("First storage-free trial") { confirming = true }
                .disabled(pending)
                .confirmationDialog("Free up to 32 verified pages on this Pendant?", isPresented: $confirming) {
                    Button("Run first storage-free trial", role: .destructive, action: startTrial)
                } message: {
                    Text("The Pendant permanently deletes these pages. Keeper checks the phone copies, then downloads the remaining pages to verify the result.")
                }
            if pending { Text("Waiting for recorder status to check the previous storage-free request.") }
            if let notice { Text(notice) }
        }
    }
}
#endif
