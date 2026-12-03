#if os(iOS)
import SwiftUI
import PendantCore

struct StorageOffloadSection: View {
    @Environment(SyncEngine.self) private var engine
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
    @State private var forgetting: String?
    private var busy: Bool { engine.exporting || engine.isBusy || engine.maintainingStorage }

    var body: some View {
        Section("Recording storage") {
            if let usage {
                LabeledContent("Original audio on this iPhone", value: (usage.phoneBytesIncomplete ? "At least " : "") + bytes(usage.phoneBytes))
                LabeledContent("Original audio in iCloud Drive", value: bytes(usage.cloudBytes))
                if usage.available {
                    Stepper("Offload recordings older than \(days) days", value: $days, in: 7...365)
                        .disabled(busy)
                    if usage.cloudBytes > 0 && !downloading {
                        Button("Complete export with iCloud audio") { downloading = true }
                            .disabled(busy)
                    }
                } else {
                    Text("iCloud offload needs the Apple Developer Program build — recordings stay on this iPhone")
                }
                if usage.available || usage.cloudBytes > 0 {
                    Text("After upload and verification, iCloud Drive holds the original. That audio is no longer included in iPhone backups. Transcripts, summaries and search stay on this iPhone.")
                }
            }
            if downloading {
                ProgressView("Downloading from iCloud", value: Double(progress), total: Double(max(1, total)))
                Button("Cancel download preparation") { downloading = false }
            }
            if !exports.isEmpty {
                Menu("Delete a saved export…") {
                    ForEach(exports, id: \.self) { folder in
                        Button(folder.lastPathComponent, role: .destructive) { selected = folder; confirming = true }
                    }
                }
                .disabled(busy)
            }
            if usage?.available == true || usage.map({ $0.cloudBytes > 0 }) == true {
                Text("Recordings leave this iPhone only after Keeper has freed them from the Pendant, or after you forget an old Pendant.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            let forgettable = engine.summary.recorders.filter { !engine.summary.forgotten.contains($0) && engine.canForget($0) }
            if !forgettable.isEmpty {
                Menu("Forget a Pendant…") {
                    ForEach(forgettable, id: \.self) { device in
                        Button("Pendant \(device.prefix(8))", role: .destructive) { forgetting = device }
                    }
                }
                .disabled(busy)
            }
            ForEach(engine.summary.forgotten, id: \.self) { device in
                LabeledContent("Forgotten: Pendant \(device.prefix(8))") {
                    Button("Remember") { engine.rememberRecorder(device) }.disabled(busy)
                }
            }
            ForEach(engine.summary.rememberedAgain, id: \.self) { device in
                Text("Pendant \(device.prefix(8)) synced again after you forgot it. Keeper tracks it again, and its recordings stay on this iPhone until Keeper frees them from it.")
                    .foregroundStyle(.secondary)
            }
            if let problem = engine.maintenanceProblem { Text(problem).foregroundStyle(.secondary) }
            if let problem { Text(problem).foregroundStyle(.secondary) }
        }
        .confirmationDialog("Forget Pendant \(forgetting.map { String($0.prefix(8)) } ?? "")?",
                            isPresented: Binding(get: { forgetting != nil }, set: { if !$0 { forgetting = nil } })) {
            if let forgetting {
                Button("Forget this Pendant", role: .destructive) { engine.forgetRecorder(forgetting) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Use this for a Pendant you no longer use. Its old recordings can then move to iCloud Drive even though that Pendant may still hold them. If it syncs again, Keeper tracks it again.")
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
            let current = try await engine.storageUsage()
            let folders = try await Task.detached { try storage.exports(in: .documentsDirectory) }.value
            try Task.checkCancellation()
            usage = current
            exports = folders
        } catch { if !Task.isCancelled { problem = error.localizedDescription } }
    }

    private func bytes(_ count: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file)
    }
}
#endif
