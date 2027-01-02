#if canImport(SwiftUI)
import SwiftUI
import PendantCore

struct StorageFreeingSettings: View {
    @Environment(SyncEngine.self) private var engine
    let autoFreeAfterSync: Bool
    let canToggleAutoFree: Bool
    let hasPassedTrial: Bool
    let pending: Bool
    /// Bind the saved owner preference even while an operation is pending.
    let ownerWantsAutomatic: Bool
    let canStartTrial: Bool
    let canFreeBacklog: Bool
    let manualFreeBlock: String?
    let matchedCopies: Bool
    let isFreeingBacklog: Bool
    let backlogFreed: Int?
    let backlogTarget: Int?
    let backlogPercentFree: String?
    let notice: String?
    let setAutoFree: (Bool) -> Void
    let setAutomatic: (Bool) -> Void
    let startTrial: () -> Void
    let startBacklogFree: () -> Void
    let stopBacklogFree: () -> Void
    @State private var confirming = false
    @State private var confirmingBacklog = false
    @State private var confirmingAutoFree = false

    var body: some View {
        Section {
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
            if let stop = engine.lastOldestPageStop {
                OldestPageWarning(stop: stop)
            } else if let target = engine.pageReviewTarget {
                SavedPageCheck(target: target).id(target)
            }
            if let freed = backlogFreed, let target = backlogTarget {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: Double(min(freed, max(1, target))), total: Double(max(1, target)))
                    Text("Freeing space: \(freed.formatted()) of \(target.formatted()) pages"
                         + (backlogPercentFree.map { " (\($0) free)" } ?? ""))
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
                if matchedCopies, engine.lastOldestPageStop != nil {
                    Text("The interrupted files match. The oldest page needs a separate check.").font(.footnote)
                } else {
                    Label(manualFreeBlock, systemImage: matchedCopies ? "info.circle" : "exclamationmark.triangle").font(.footnote)
                    Text("Use Sync on the Pendant tab to check for new recordings.").font(.footnote)
                }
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
            if let notice, notice != engine.oldestPageNotice {
                Text(notice)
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

struct OldestPageWarning: View {
    let stop: AutoSyncScheduler.OldestPageStop

    var body: some View {
        if let issue = stop.issue {
            VStack(alignment: .leading, spacing: 6) {
                Label("Auto-free paused", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).font(.headline)
                Text("Nothing was cleared at \(stop.checked.formatted(date: .abbreviated, time: .shortened)).")
                    .font(.subheadline.bold())
                Text(issue.explanation(page: stop.page)).font(.callout)
                Text("The Pendant clears pages in order. Keep the app and save a backup in Archive.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
            .accessibilityElement(children: .combine)
        }
    }
}

private struct SavedPageCheck: View {
    @Environment(SyncEngine.self) private var engine
    let target: SyncEngine.PageReviewTarget
    @State private var checking = false
    @State private var result: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if checking {
                ProgressView("Checking the saved index…")
                    .task {
                        result = await engine.reviewSavedPage(target)
                        checking = false
                    }
            } else {
                Button("Check oldest saved page") { checking = true }
                    .buttonStyle(.borderless)
                Text(result ?? "Check the first page of the last download on this iPhone. No sync or deletion.")
                    .font(.footnote).foregroundStyle(result == nil ? Color.secondary : Color.primary)
            }
        }
    }
}
#endif
