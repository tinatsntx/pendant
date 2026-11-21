import SwiftUI

@main
struct PendantTrialApp: App {
    @StateObject private var trial = TrialSession()
    @Environment(\.scenePhase) private var scenePhase
    var body: some Scene {
        WindowGroup {
            NavigationStack {
                List {
                    Section { Text(trial.message).accessibilityAddTraits(.isHeader) }
                    switch trial.phase {
                    case .idle:
                        if let id = trial.interruptedID {
                            Button("Resume interrupted download") { trial.resume(id) }
                        } else {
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
