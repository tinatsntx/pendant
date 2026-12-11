#if os(iOS)
import SwiftUI
import UIKit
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
    @State private var pickerPresenter: CloudFolderPickerPresenter?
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
                    Button("Change cloud folder…") { presentCloudFolderPicker() }
                        .disabled(busy || pickerPresenter != nil)
                    Button("Stop using cloud folder", role: .destructive) { confirmingClearFolder = true }
                        .disabled(busy)
                }
                if cloudBytes > 0 && !downloading {
                    Button("Complete export with cloud audio") { downloading = true }
                        .disabled(busy)
                }
            } else {
                Button("Choose iCloud Drive folder…") { presentCloudFolderPicker() }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy || pickerPresenter != nil)
                Text("In the picker, open iCloud Drive, tap into the folder you want to use (so you’re inside it), then tap Open in the top-right corner.")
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

    private func presentCloudFolderPicker() {
        guard pickerPresenter == nil else { return }
        let presenter = CloudFolderPickerPresenter()
        pickerPresenter = presenter
        engine.recordCloudFolderDiagnostic("Cloud folder picker presented")
        presenter.present { result in
            pickerPresenter = nil
            switch result {
            case .success(let url):
                guard let url else {
                    engine.recordCloudFolderDiagnostic("Cloud folder picker cancelled")
                    return
                }
                do {
                    let name = try engine.chooseCloudFolder(url)
                    usage = nil
                    problem = nil
                    engine.recordCloudFolderDiagnostic("Cloud folder selected: \(name)")
                } catch {
                    problem = "Could not use that folder: \(error.localizedDescription)"
                    engine.recordCloudFolderDiagnostic("Cloud folder save failed: \(error)")
                }
            case .failure(let error):
                problem = "Could not open folder picker: \(error.localizedDescription)"
                engine.recordCloudFolderDiagnostic("Cloud folder picker error: \(error)")
            }
        }
    }

    private func bytes(_ count: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file)
    }
}

/// Presents UIKit's native `UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)`
/// directly on the active view controller, avoiding SwiftUI `.fileImporter` presentation/callback bugs
/// inside `List` `Section`s on iOS 18/26.
@MainActor
private final class CloudFolderPickerPresenter: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
    private var completion: (@MainActor (Result<URL?, Error>) -> Void)?
    private var retainedSelf: CloudFolderPickerPresenter?

    func present(completion: @escaping @MainActor (Result<URL?, Error>) -> Void) {
        guard let host = Self.topViewController() else {
            completion(.failure(ArchiveOffloadError.inaccessible))
            return
        }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        picker.delegate = self
        picker.presentationController?.delegate = self
        self.completion = completion
        self.retainedSelf = self
        host.present(picker, animated: true)
    }

    private func finish(_ result: Result<URL?, Error>) {
        let callback = completion
        completion = nil
        retainedSelf = nil
        callback?(result)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        finish(.success(urls.first))
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        finish(.success(nil))
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        finish(.success(nil))
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        let keyWindow = activeScene?.windows.first(where: \.isKeyWindow) ?? activeScene?.windows.first
        var top = keyWindow?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }
}
#endif
