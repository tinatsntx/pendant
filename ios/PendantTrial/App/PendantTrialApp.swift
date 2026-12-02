import Combine
import SwiftUI
import UIKit

@main
struct PendantTrialApp: App {
    @StateObject private var trial = TrialSession()
    @State private var confirmation: RecoveryConfirmation?
    @Environment(\.scenePhase) private var scenePhase

    private enum RecoveryConfirmation {
        case abandon(UUID), recorder(UUID), idle(window: UUID, peripheral: UUID)
        case abandonConflict(TrialFiles.OwnerReview)

        var title: String {
            switch self {
            case .abandon: "Abandon the saved recording window?"
            case .abandonConflict: "Abandon the conflicting recovery records?"
            case .recorder: "Use this Pendant for cleanup?"
            case .idle: "Did a fresh status check show downloads are off?"
            }
        }
    }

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
                            Button("Abandon saved window…", role: .destructive) { confirmation = .abandon(id) }
                        case .available(_, abandoned: true):
                            if trial.recoveryPeripheral == nil {
                                Button("Identify the saved Pendant") { trial.findRecoveryRecorder() }
                            } else {
                                Button("Finish batch cleanup") { trial.retryBatchCleanup() }
                            }
                        case .blocked:
                            Button("Retry recovery check") { trial.reloadRecovery() }
                            if let id = trial.blockedWindow {
                                Button("Abandon unverifiable window…", role: .destructive) { confirmation = .abandon(id) }
                            }
                            if trial.pendingCleanup != nil {
                                if trial.recoveryPeripheral == nil {
                                    Button("Identify the saved Pendant") { trial.findRecoveryRecorder() }
                                } else {
                                    Button("Retry batch cleanup") { trial.retryBatchCleanup() }
                                }
                            }
                        case .none:
                            Button("Check Pendant storage") { trial.find() }
                        case .ownerReview(let review):
                            ForEach(review.paths, id: \.self) { Text($0).textSelection(.enabled) }
                            Text("Evidence copy in Trial Evidence: \(review.filename)")
                            Button("Abandon conflicting records…", role: .destructive) { confirmation = .abandonConflict(review) }
                        }
                        if let id = trial.pendingCleanup, let peripheral = trial.recoveryPeripheral {
                            Button("Check idle on a fresh connection") { trial.retryBatchCleanup(freshStatusOnly: true) }
                            Button("Log an idle observation…") {
                                confirmation = .idle(window: id, peripheral: peripheral)
                            }
                        }
                    case .finding, .identifying:
                        ForEach(trial.names.keys.sorted(by: { $0.uuidString < $1.uuidString }), id: \.self) { id in
                            Button("\(trial.names[id] ?? "Pendant") · \(id.uuidString.suffix(6))") {
                                if trial.phase == .identifying { confirmation = .recorder(id) }
                                else { trial.choose(id) }
                            }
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
            .confirmationDialog(confirmation?.title ?? "", isPresented: Binding(
                get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }
            ), presenting: confirmation) { decision in
                switch decision {
                case .abandon(let id):
                    Button("Abandon saved window", role: .destructive) { trial.abandon(id) }
                case .abandonConflict(let review):
                    Button("Abandon conflicting records", role: .destructive) { trial.abandon(review) }
                case .recorder(let id):
                    Button("Use this Pendant") { trial.recoverRecorder(id) }
                case .idle(let window, let peripheral):
                    Button("I verified downloads are off") { trial.confirmRecorderIdle(window: window, peripheral: peripheral) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { decision in
                switch decision {
                case .abandon:
                    Text("The saved archives stay on this iPhone. If cleanup is pending, a fresh status reply from this Pendant must show downloads are off before any new batch can start.")
                case .abandonConflict:
                    Text("All recovery copies and archives stay on this iPhone. Continue only if the records are from the same physical Pendant. You will need to identify it and confirm its download mode through batch cleanup.")
                case .recorder(let id):
                    Text("Confirm that \(id.uuidString) identifies the same physical Pendant used for the saved window.")
                case .idle(_, let peripheral):
                    Text("Log an observation from a fresh status check of this same Pendant (\(peripheral.uuidString)). The app still requires its own matching status reply before starting a batch.")
                }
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
