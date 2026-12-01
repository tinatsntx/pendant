import Combine
import SwiftUI
import UIKit

@main
struct PendantKeeperApp: App {
    var body: some Scene {
        WindowGroup { TrialView() }
    }
}

@MainActor
private struct TrialView: View {
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("m1-storage-profile") private var profile = StorageProfile.afterFirstUnlock
    @State private var trial = StorageTrial()

    var body: some View {
        NavigationStack {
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
                Section("Device") {
                    LabeledContent("Bluetooth", value: "Inactive")
                }
            }
            .navigationTitle("Pendant Keeper")
        }
        .task(id: profile) { trial.open(profile) }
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
