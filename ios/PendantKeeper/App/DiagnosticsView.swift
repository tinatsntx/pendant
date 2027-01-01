import PendantAudio
import SwiftUI
import UIKit

/// Developer diagnostics. The M1 synthetic storage test uses its own archives under
/// Application Support/M1 and never touches the Pendant or the sync archive.
struct DiagnosticsView: View {
    @Environment(SyncEngine.self) private var engine
    @Environment(KeeperAutomation.self) private var automation
    @State private var sharedReport: DiagnosticReportFile?
    @State private var exportStatus: String?
    @State private var preparingReport = false

    var body: some View {
        Form {
            Section {
                Button {
                    prepareReport(share: true)
                } label: {
                    Label("Export & share diagnostic report", systemImage: "square.and.arrow.up")
                }
                Button {
                    prepareReport(share: false)
                } label: {
                    Label("Copy report to clipboard", systemImage: "doc.on.doc")
                }
                if let exportStatus {
                    Text(exportStatus).font(.footnote).foregroundStyle(.secondary)
                }
                if preparingReport { ProgressView("Preparing report") }
            } header: {
                Text("Diagnostic report")
            } footer: {
                Text("Saves a plain-text report to Files › On My iPhone › \(KeeperAppName.display) › Exports and opens the share sheet. Includes app state, archive health, fault details, sync history, transcription counts, and Bluetooth events. Contains no audio, transcripts, or AI notes.")
            }
            .disabled(preparingReport)

            if engine.archiveStoppedForProtection || ((engine.ioFaulted || engine.archivePausedUnlocked) && engine.phase == .idle) {
                Section(engine.archiveStoppedForProtection ? "Archive stopped" : "Archive recovery") {
                    if let reason = engine.archiveProtectionReason {
                        Text(reason)
                        Text("Do not delete Keeper. The diagnostic report above includes archive details.")
                    } else if engine.ioFaulted {
                        if engine.recoveringArchive {
                            HStack { ProgressView(); Text("Recovering archive…").foregroundStyle(.secondary) }
                        } else {
                            if let problem = engine.libraryProblem { Text(problem) }
                            Button("Recover archive") { engine.retryArchivePreparation() }
                        }
                    } else if engine.archivePausedUnlocked {
                        Button("Retry opening archive") { engine.retryArchivePreparation() }
                    }
                    if let detail = engine.lastFaultDetail {
                        Text(detail).font(.caption2.monospaced()).textSelection(.enabled)
                    }
                }
            }

            Section("Sync journal") {
                LabeledContent("Events", value: engine.journal.events.count.formatted())
                LabeledContent("Syncs recorded", value: engine.journal.history.count.formatted())
                if let active = engine.journal.active {
                    LabeledContent("Batch may be active", value: active.batchMayBeActive ? "Yes" : "No")
                }
                Text(engine.journalURL.path).font(.caption2).textSelection(.enabled)
                if let root = engine.library?.root {
                    Text(root.path).font(.caption2).textSelection(.enabled)
                }
            }
            Section("Recent journal events") {
                ForEach(Array(engine.journal.events.suffix(20).reversed().enumerated()), id: \.offset) { _, event in
                    VStack(alignment: .leading) {
                        Text(event.action.rawValue).font(.caption.bold())
                        Text(event.date.formatted(date: .abbreviated, time: .standard)
                             + (event.requestID.map { " · request \($0)" } ?? "")
                             + (event.detail.map { " · \($0)" } ?? ""))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            Section("Bluetooth & sync events") {
                let events = engine.diagnostics.bluetoothEvents ?? []
                if events.isEmpty {
                    Text("None recorded.").foregroundStyle(.secondary)
                }
                ForEach(Array(events.reversed().enumerated()), id: \.offset) { _, event in
                    VStack(alignment: .leading) {
                        Text(event.detail).font(.caption.bold())
                        Text(bluetoothEventSubtitle(event))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            Section {
                if engine.diagnostics.statusRejections.isEmpty {
                    Text("None recorded.").foregroundStyle(.secondary)
                }
                ForEach(Array(engine.diagnostics.statusRejections.reversed().enumerated()), id: \.offset) { _, event in
                    VStack(alignment: .leading) {
                        Text(event.diagnosis).font(.caption.bold())
                        Text(event.date.formatted(date: .abbreviated, time: .standard) + " · " + event.phase.rawValue
                             + (event.requestID.map { " · request \($0)" } ?? ""))
                            .font(.caption2).foregroundStyle(.secondary)
                        Text(event.payload.compact).font(.caption2.monospaced()).textSelection(.enabled)
                    }
                }
                Text(engine.diagnosticsURL.path).font(.caption2).textSelection(.enabled)
                if let problem = engine.diagnosticsProblem { Text(problem).font(.caption2) }
            } header: {
                Text("Refused status replies")
            } footer: {
                Text("Field numbers, wire types, values and lengths of the last \(KeeperDiagnostics.limit) replies Keeper refused. No payload bytes.")
            }
            if !engine.diagnostics.storageFreeing.isEmpty {
                Section("Storage freeing notices (not shown)") {
                    ForEach(Array(engine.diagnostics.storageFreeing.reversed().enumerated()), id: \.offset) { _, notice in
                        VStack(alignment: .leading) {
                            Text(notice.detail).font(.caption)
                            Text(notice.last.formatted(date: .abbreviated, time: .standard)
                                 + (notice.repeats > 1 ? " · \(notice.repeats) times since "
                                    + notice.first.formatted(date: .abbreviated, time: .shortened) : ""))
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Section {
                NavigationLink("Synthetic storage test (M1)") { StorageTrialView() }
            }
        }
        .navigationTitle("Diagnostics")
        .sheet(item: $sharedReport) { report in
            DiagnosticShareSheet(url: report.url)
        }
    }

    private func prepareReport(share: Bool) {
        guard !preparingReport else { return }
        preparingReport = true
        Task {
            defer { preparingReport = false }
            let progress = await automation.speechProgress()
            guard !Task.isCancelled else { return }
            let text = buildReportText(speech: progress)
            if share { exportAndShareReport(text) }
            else { copyReportToClipboard(text) }
        }
    }

    private func buildReportText(speech: SpeechProgress?) -> String {
        let freeSpace = (try? URL.documentsDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
        let device = KeeperDiagnosticReport.DeviceSnapshot(
            iosVersion: "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)",
            deviceModel: UIDevice.current.model,
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            protectedDataAvailable: UIApplication.shared.isProtectedDataAvailable,
            idleTimerDisabled: UIApplication.shared.isIdleTimerDisabled,
            freeSpaceBytes: freeSpace
        )
        return KeeperDiagnosticReport.build(
            engine: engine,
            buildInfo: .current,
            device: device,
            automationProblem: automation.problem,
            speech: speech,
            speechRunning: automation.recentRunning,
            audioCoverage: device.protectedDataAvailable
                ? automation.media?.audioByDay.mapValues { $0.diagnosticCounts } ?? [:] : [:]
        )
    }

    private func exportAndShareReport(_ text: String) {
        do {
            let url = try KeeperDiagnosticReport.writeFile(text, in: .documentsDirectory)
            exportStatus = "Saved \(url.lastPathComponent) to Exports."
            sharedReport = DiagnosticReportFile(url: url)
        } catch {
            exportStatus = "Could not export report: \(error.localizedDescription)"
        }
    }

    private func copyReportToClipboard(_ text: String) {
        UIPasteboard.general.setItems(
            [["public.utf8-plain-text": text]],
            options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(600)]
        )
        exportStatus = "Copied diagnostic report to clipboard (local only, expires in 10 min)."
    }

    private func bluetoothEventSubtitle(_ event: BluetoothDiagnosticEvent) -> String {
        let base = "\(event.date.formatted(date: .abbreviated, time: .standard)) · \(event.phase)"
        guard let received = event.received, let total = event.total else { return base }
        return "\(base) · \(received.formatted())/\(total.formatted()) pages"
    }
}

private struct DiagnosticReportFile: Identifiable {
    let id = UUID()
    let url: URL
}

private struct DiagnosticShareSheet: UIViewControllerRepresentable {
    let url: URL
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        let coordinator = context.coordinator
        controller.completionWithItemsHandler = { _, _, _, _ in
            coordinator.finish()
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(dismiss: dismiss) }

    final class Coordinator: @unchecked Sendable {
        private let dismiss: DismissAction
        init(dismiss: DismissAction) { self.dismiss = dismiss }
        func finish() {
            Task { @MainActor in dismiss() }
        }
    }
}

@MainActor
struct StorageTrialView: View {
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("m1-storage-profile") private var profile = StorageProfile.afterFirstUnlock
    @State private var trial = StorageTrial()

    var body: some View {
        Form {
            Section("Synthetic storage test") {
                Picker("File protection", selection: $profile) {
                    ForEach(StorageProfile.allCases) { option in
                        Text(option.label).tag(option)
                    }
                }
                .disabled(trial.running)
                LabeledContent("Archive", value: trial.status)
                LabeledContent("Committed pages", value: trial.snapshot.committedPages.formatted())
                if !trial.snapshot.observedFileProtections.isEmpty {
                    LabeledContent("Observed protection", value: trial.snapshot.observedFileProtections.joined(separator: ", "))
                }
                if trial.running {
                    Button("Stop test") { trial.stop() }
                } else {
                    Button("Start synthetic capture") { trial.start() }
                        .disabled(!trial.canCapture || !trial.protectedDataAvailable)
                }
                Button("Prepare USB export") { trial.export() }
                    .disabled(!trial.canExport)
                if let message = trial.message {
                    Text(message).foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Storage test")
        .task(id: profile) { trial.open(profile) }
        .onDisappear { trial.stop() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { trial.availabilityChanged(UIApplication.shared.isProtectedDataAvailable) }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
            trial.availabilityChanged(false)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
            trial.availabilityChanged(true)
        }
    }
}
