import SwiftUI
import UIKit

/// Developer diagnostics. The M1 synthetic storage test uses its own archives under
/// Application Support/M1 and never touches the Pendant or the sync archive.
struct DiagnosticsView: View {
    @EnvironmentObject private var engine: SyncEngine

    var body: some View {
        Form {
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
            Section {
                NavigationLink("Synthetic storage test (M1)") { StorageTrialView() }
            }
        }
        .navigationTitle("Diagnostics")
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
