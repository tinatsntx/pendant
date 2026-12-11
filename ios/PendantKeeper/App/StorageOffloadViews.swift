#if os(iOS)
import Observation
import SwiftUI
import PendantCore

/// A full backup's iCloud download, asked for and not yet finished or cancelled.
@MainActor
@Observable
final class StorageOffloadDownloadRequest {
    static let shared = StorageOffloadDownloadRequest()
    var active = false
}

struct StorageOffloadSection: View {
    @Environment(SyncEngine.self) private var engine
    let storage: KeeperStorageOffload
    let revision: Int
    let startCompleteExport: () -> Void
    @AppStorage(KeeperStorageOffload.retentionKey) private var days = KeeperStorageOffload.defaultRetentionDays
    @State private var usage: KeeperStorageUsage?
    @State private var exports: [URL] = []
    @State private var selected: URL?
    @State private var confirming = false
    /// Whether "Full backup with iCloud audio" is downloading. Held outside the view, so switching the Pendant tab
    /// to Sync and back resumes the download as switching tabs did when Archive was a tab of its own (review
    /// round 1 of PR #60, F9): the download task stops while Archive isn't shown and starts again when it is.
    @State private var download = StorageOffloadDownloadRequest.shared
    private var downloading: Bool {
        get { download.active }
        nonmutating set { download.active = newValue }
    }
    @State private var progress = 0
    @State private var total = 0
    @State private var problem: String?
    private var busy: Bool { engine.exporting || engine.isBusy || engine.maintainingStorage }
    private var refreshKey: String { "\(revision)-\(engine.archiveReady)-\(engine.summary.pages)" }

    var body: some View {
        let available = usage?.available ?? storage.isCloudAvailable
        let cloudBytes = usage?.cloudBytes ?? 0
        Section {
            LabeledContent("Recordings on this iPhone") {
                if let usage {
                    Text((usage.phoneBytesIncomplete ? "At least " : "") + bytes(usage.phoneBytes))
                } else {
                    HStack(spacing: 6) {
                        ProgressView()
                        Text("Calculating…").foregroundStyle(.secondary)
                    }
                }
            }
            if available || cloudBytes > 0 {
                LabeledContent("In iCloud Drive") {
                    if let usage {
                        Text(bytes(usage.cloudBytes))
                    } else {
                        Text("—").foregroundStyle(.secondary)
                    }
                }
            }
            if available {
                Stepper("Keep on iPhone: last \(days) \(days == 1 ? "day" : "days")", value: $days, in: 1...365)
                    .disabled(busy)
                if engine.maintainingStorage {
                    VStack(alignment: .leading, spacing: 6) {
                        if let outcome = engine.maintenanceOutcome, outcome.total > 0 {
                            ProgressView(value: Double(min(outcome.checked, outcome.total)), total: Double(outcome.total))
                            Text("Checking \(outcome.checked.formatted()) of \(outcome.total.formatted()) pages · \(outcome.offloaded.formatted()) moved"
                                 + (outcome.awaitingUpload > 0 ? " · \(outcome.awaitingUpload.formatted()) uploading" : ""))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        } else {
                            HStack {
                                ProgressView()
                                Text("Moving older recordings to iCloud…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Button("Stop", role: .destructive) { engine.cancelStorageMaintenance() }
                    }
                } else {
                    Button("Move older recordings to iCloud") { engine.runStorageMaintenanceNow() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!engine.canRunStorageMaintenanceNow)
                }
                if cloudBytes > 0 && !downloading {
                    Button("Full backup with iCloud audio") { downloading = true }
                        .disabled(busy)
                }
            }
            if downloading {
                ProgressView("Downloading from iCloud", value: Double(progress), total: Double(max(1, total)))
                Button("Cancel download") { downloading = false }
            }
            if !exports.isEmpty {
                Menu("Delete a saved backup…") {
                    ForEach(exports, id: \.self) { folder in
                        Button(folder.lastPathComponent, role: .destructive) { selected = folder; confirming = true }
                    }
                }
                .disabled(busy)
            }
            if let message = engine.maintenanceMessage { Text(message).font(.footnote).foregroundStyle(.secondary) }
            if let problem = engine.maintenanceProblem { Text(problem).font(.footnote).foregroundStyle(.red) }
            if let problem { Text(problem).font(.footnote).foregroundStyle(.red) }
        } header: {
            Text("Phone storage")
        } footer: {
            if available || cloudBytes > 0 {
                Text("Older audio moves to iCloud Drive and downloads automatically when you play it. Transcripts and search stay on this iPhone.")
            } else {
                Text("Recordings are saved on this iPhone and included in your iPhone’s iCloud Backup when turned on in iOS Settings.")
            }
        }
        .task(id: refreshKey) { await refresh() }
        .task(id: downloading) {
            guard downloading else { return }
            do {
                let storage = storage
                let entries = try await Task.detached { try storage.cloudEntriesForExport() }.value
                progress = 0
                total = entries.count
                for entry in entries {
                    try Task.checkCancellation()
                    while try await !Task.detached(operation: { try storage.prepareExportPage(entry) }).value {
                        try await Task.sleep(for: .seconds(1))
                    }
                    progress += 1
                }
                try Task.checkCancellation()
                startCompleteExport()
            } catch is CancellationError { return }
            catch { problem = error.localizedDescription }
            downloading = false
        }
        .confirmationDialog("Delete \(selected?.lastPathComponent ?? "backup") from this iPhone?", isPresented: $confirming) {
            if let selected {
                Button("Delete backup", role: .destructive) {
                    let storage = storage
                    Task {
                        do { try await Task.detached { try storage.deleteConfirmedExport(selected, documents: .documentsDirectory) }.value }
                        catch { problem = "The backup was kept. \(error.localizedDescription)" }
                        await refresh()
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Keeper verifies your saved recordings before deleting this copy.")
        }
    }

    private func refresh() async {
        guard engine.archiveReady else { return }
        let storage = storage
        do {
            let current = try await engine.storageUsage()
            let folders = try await Task.detached { try storage.exports(in: .documentsDirectory) }.value
            try Task.checkCancellation()
            usage = current
            exports = folders
            problem = nil
        } catch { if !Task.isCancelled { problem = error.localizedDescription } }
    }

    private func bytes(_ count: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file)
    }
}
#endif
