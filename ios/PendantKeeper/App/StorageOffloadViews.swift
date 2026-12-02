#if os(iOS)
import SwiftUI
import PendantCore

struct StorageOffloadSection: View {
    let storage: KeeperStorageOffload
    let revision: Int
    let startCompleteExport: () -> Void
    @AppStorage(KeeperStorageOffload.retentionKey) private var days = 30
    @State private var usage: KeeperStorageUsage?
    @State private var exports: [URL] = []
    @State private var selected: URL?
    @State private var confirming = false
    @State private var downloading = false
    @State private var progress = 0
    @State private var total = 0
    @State private var problem: String?

    var body: some View {
        Section("Recording storage") {
            if let usage {
                LabeledContent("Original audio on this iPhone", value: (usage.phoneBytesIncomplete ? "At least " : "") + bytes(usage.phoneBytes))
                LabeledContent("Original audio in iCloud Drive", value: bytes(usage.cloudBytes))
                if usage.available {
                    Stepper("Offload recordings older than \(days) days", value: $days, in: 7...365)
                    if usage.cloudBytes > 0 {
                        if downloading {
                            ProgressView("Downloading from iCloud", value: Double(progress), total: Double(max(1, total)))
                            Button("Cancel download preparation") { downloading = false }
                        } else {
                            Button("Complete export with iCloud audio") { downloading = true }
                        }
                    }
                } else {
                    Text("iCloud offload needs the Apple Developer Program build — recordings stay on this iPhone")
                }
                if usage.available || usage.cloudBytes > 0 {
                    Text("After upload and verification, iCloud Drive holds the original. That audio is no longer included in iPhone backups. Transcripts, summaries and search stay on this iPhone.")
                }
            }
            if !exports.isEmpty {
                Menu("Delete a saved export…") {
                    ForEach(exports, id: \.self) { folder in
                        Button(folder.lastPathComponent, role: .destructive) { selected = folder; confirming = true }
                    }
                }
            }
            if let problem { Text(problem).foregroundStyle(.secondary) }
        }
        .task(id: revision) { await refresh() }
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
        .confirmationDialog("Delete \(selected?.lastPathComponent ?? "export") from this iPhone?", isPresented: $confirming) {
            if let selected {
                Button("Delete this export", role: .destructive) {
                    let storage = storage
                    Task {
                        do { try await Task.detached { try storage.deleteConfirmedExport(selected, documents: .documentsDirectory) }.value }
                        catch { problem = "The export was kept. \(error.localizedDescription)" }
                        await refresh()
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Keeper checks the archived originals before removing this saved copy.")
        }
    }

    private func refresh() async {
        let storage = storage
        do {
            (usage, exports) = try await Task.detached {
                (try storage.usage(), try storage.exports(in: .documentsDirectory))
            }.value
        } catch { problem = error.localizedDescription }
    }

    private func bytes(_ count: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file)
    }
}
#endif
