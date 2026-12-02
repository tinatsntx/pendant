import Combine
import SwiftUI
import UIKit

@main
struct PendantKeeperApp: App {
    @StateObject private var engine = SyncEngine.live(protectedDataAvailable: UIApplication.shared.isProtectedDataAvailable)
    @Environment(\.scenePhase) private var scenePhase
    @State private var backgroundTask = UIBackgroundTaskIdentifier.invalid

    var body: some Scene {
        WindowGroup {
            TabView {
                SyncTab()
                    .tabItem { Label("Sync", systemImage: "arrow.triangle.2.circlepath") }
                ArchiveTab()
                    .tabItem { Label("Archive", systemImage: "archivebox") }
                // A Recordings tab (playback, transcripts) is added here by the integrator via ArchiveConsumer.
            }
            .environmentObject(engine)
            .onAppear { engine.launch() }
            .onChange(of: engine.phase) { _, phase in updateActivity(busy: phase != .idle) }
            .onChange(of: scenePhase) { _, next in
                if next == .active {
                    engine.setProtectedDataAvailable(UIApplication.shared.isProtectedDataAvailable)
                    engine.launch()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
                engine.setProtectedDataAvailable(false)
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                engine.setProtectedDataAvailable(true)
            }
        }
    }

    /// Keep the screen awake during a sync and ask for extra background time so stall and stop
    /// timers can still run. With `bluetooth-central`, iOS also wakes the app for Pendant notifications.
    private func updateActivity(busy: Bool) {
        UIApplication.shared.isIdleTimerDisabled = busy
        if busy, backgroundTask == .invalid {
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Pendant sync") {
                let task = backgroundTask
                backgroundTask = .invalid
                if task != .invalid { UIApplication.shared.endBackgroundTask(task) }
            }
        } else if !busy, backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }
}
