#if os(iOS)
import SwiftUI
import UniformTypeIdentifiers
import PendantCore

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
    @State private var downloading = false
    @State private var pickingCloudFolder = false
    @State private var confirmingClearFolder = false
    @State private var progress = 0
    @State private var total = 0
    @State private var problem: String?
    private var busy: Bool { engine.exporting || engine.isBusy || engine.maintainingStorage }
    private var refreshKey: String { "\(revision)-\(engine.archiveReady)-\(engine.summary.pages)" }

    var body: some View {
        let available = usage?.available ?? storage.isCloudAvailable
        let folderName = usage?.cloudFolderName ?? storage.cloudFolderName
        let isUserPicked = usage?.isUserPickedFolder ?? storage.isUserPickedFolder
        let cloudBytes = usage?.cloudBytes ?? 0
        Section("Recording storage") {
            LabeledContent("Original audio on this iPhone") {
                if let usage {
                    Text((usage.phoneBytesIncomplete ? "At least " : "") + bytes(usage.phoneBytes))
                } else {
                    HStack(spacing: 6) {
                        ProgressView()
                        Text("Calculating…").foregroundStyle(.secondary)
                    }
                }
            }
            LabeledContent("Original audio in cloud") {
                if let usage {
                    Text(bytes(usage.cloudBytes))
                } else {
                    Text("—").foregroundStyle(.secondary)
                }
            }
            if let folderName {
                LabeledContent("Cloud folder", value: folderName)
            }
            if available {
                Stepper("Keep on iPhone: last \(days) \(days == 1 ? "day" : "days")", value: $days, in: 1...365)
                    .disabled(busy)
                if engine.maintainingStorage {
                    VStack(alignment: .leading, spacing: 6) {
                        if let outcome = engine.maintenanceOutcome, outcome.total > 0 {
                            ProgressView(value: Double(min(outcome.checked, outcome.total)), total: Double(outcome.total))
                            Text("Checking \(outcome.checked.formatted()) of \(outcome.total.formatted()) pages · \(outcome.offloaded.formatted()) offloaded"
                                 + (outcome.awaitingUpload > 0 ? " · \(outcome.awaitingUpload.formatted()) uploading" : ""))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        } else {
                            HStack {
                                ProgressView()
                                Text("Offloading older recordings…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Button("Stop offloading", role: .destructive) { engine.cancelStorageMaintenance() }
                    }
                } else {
                    Button("Offload older recordings now") { engine.runStorageMaintenanceNow() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!engine.canRunStorageMaintenanceNow)
                }
                if isUserPicked {
                    Button("Change cloud folder…") { pickingCloudFolder = true }
                        .disabled(busy)
                    Button("Stop using cloud folder", role: .destructive) { confirmingClearFolder = true }
                        .disabled(busy)
                }
                if cloudBytes > 0 && !downloading {
                    Button("Complete export with cloud audio") { downloading = true }
                        .disabled(busy)
                }
            } else {
                Button("Choose iCloud Drive folder…") { pickingCloudFolder = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy)
                Text("Pick a folder in iCloud Drive (or Files) to offload older original audio off this iPhone and download it on demand when played.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if available || cloudBytes > 0 {
                Text("After upload and SHA-256 verification, your cloud folder holds the original audio and Keeper downloads it on demand when you play it. Transcripts, summaries and search stay on this iPhone.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if downloading {
                ProgressView("Downloading from cloud", value: Double(progress), total: Double(max(1, total)))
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
            if let message = engine.maintenanceMessage { Text(message).font(.footnote).foregroundStyle(.secondary) }
            if let problem = engine.maintenanceProblem { Text(problem).font(.footnote).foregroundStyle(.red) }
            if let problem { Text(problem).font(.footnote).foregroundStyle(.red) }
        }
        .fileImporter(isPresented: $pickingCloudFolder, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let url):
                do {
                    _ = try engine.chooseCloudFolder(url)
                    usage = nil
                    problem = nil
                } catch {
                    problem = "Could not use that folder: \(error.localizedDescription)"
                }
            case .failure(let error):
                problem = error.localizedDescription
            }
        }
        .confirmationDialog("Stop using this cloud folder?", isPresented: $confirmingClearFolder) {
            Button("Stop using folder", role: .destructive) {
                engine.clearCloudFolder()
                usage = nil
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Files already uploaded stay in your cloud folder. Keeper won’t offload new recordings until you choose a folder again.")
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
