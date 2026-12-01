import Combine
import SwiftUI
import UIKit

@main
struct PendantTrialApp: App {
    @StateObject private var trial = TrialSession()
    @State private var windowToAbandon: UUID?
    @Environment(\.scenePhase) private var scenePhase
    var body: some Scene {
        WindowGroup {
            NavigationStack {
                List {
                    Section { Text(trial.message).accessibilityAddTraits(.isHeader) }
                    switch trial.phase {
                    case .idle:
                        switch trial.recovery {
                        case .available(let id, abandoned: false):
                            Button("Resume saved download") { trial.resume(id) }
                            Button("Abandon saved window…", role: .destructive) { windowToAbandon = id }
                        case .available(let id, abandoned: true):
                            Button("Finish batch cleanup") { trial.resume(id) }
                        case .blocked:
                            Button("Retry recovery check") { trial.reloadRecovery() }
                        case .none:
                            Button("Check Pendant storage") { trial.find() }
                        }
                    case .finding:
                        ForEach(trial.names.keys.sorted(by: { $0.uuidString < $1.uuidString }), id: \.self) { id in
                            Button("\(trial.names[id] ?? "Pendant") · \(id.uuidString.suffix(6))") { trial.choose(id) }
                        }
                    case .authorizeSkip:
                        Button("Discard listed pages in memory and continue") { trial.allowBaselineTransit() }
                    case .record:
                        Section("Record the test phrase") {
                            Text("Keep Limitless closed. Hold the Pendant’s side button once for two seconds, then release. When the white recording light comes on, say the phrase twice.")
                            Text("Maple lantern seven. The blue teacup is on the table.")
                            Text("Hold the button once for two seconds and release to stop. Once the white light goes out, start the downloads.")
                            Button("Recording stopped · Download twice") { trial.recorded() }
                        }
                    default: EmptyView()
                    }
                    if trial.phase != .idle && trial.phase != .done {
                        Button("Stop trial", role: .destructive) { trial.abort("Stopped by the operator.") }
                    }
                }.navigationTitle("Pendant Trial")
            }
            .onAppear { trial.resumeIfRequested() }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                trial.reloadRecovery()
            }
            .confirmationDialog("Abandon the saved recording window?", isPresented: Binding(
                get: { windowToAbandon != nil }, set: { if !$0 { windowToAbandon = nil } }
            ), presenting: windowToAbandon) { id in
                Button("Abandon saved window", role: .destructive) { trial.abandon(id) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("The saved archives stay on this iPhone. Any outstanding batch cleanup is still required before a new trial.")
            }
            .onChange(of: scenePhase) { _, next in
                if next == .background, trial.phase != .idle, trial.phase != .done {
                    trial.abort("Trial went into the background.")
                }
                UIApplication.shared.isIdleTimerDisabled = next == .active && trial.phase != .idle && trial.phase != .done
            }
            .onChange(of: trial.phase) { _, phase in
                UIApplication.shared.isIdleTimerDisabled = phase != .idle && phase != .done
            }
        }
    }
}
