import Combine
import SwiftUI
import UIKit

@main
struct PendantKeeperApp: App {
    @State private var engine = SyncEngine.live(protectedDataAvailable: UIApplication.shared.isProtectedDataAvailable)
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            TabView {
                SyncTab()
                    .tabItem { Label("Sync", systemImage: "arrow.triangle.2.circlepath") }
                RecordingsTab()
                    .tabItem { Label("Recordings", systemImage: "waveform") }
                ArchiveTab()
                    .tabItem { Label("Archive", systemImage: "archivebox") }
            }
            .environment(engine)
            .onAppear { engine.launch() }
            .onChange(of: engine.phase) { _, phase in UIApplication.shared.isIdleTimerDisabled = phase != .idle }
            .onChange(of: scenePhase) { _, next in
                engine.sceneBackgroundTimeChanged(remaining: next == .background ? UIApplication.shared.backgroundTimeRemaining : nil)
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
}

struct IPhoneFilePolicy: KeeperFilePolicy {
    let journalProtection: Data.WritingOptions = .completeFileProtectionUntilFirstUserAuthentication

    func excludeFromBackup(_ directory: URL) throws {
        var folder = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
    }
}

@MainActor
private final class IPhoneBackgroundTask: KeeperBackgroundTask {
    private var task = UIBackgroundTaskIdentifier.invalid
    var remainingBackgroundTime: TimeInterval? {
        UIApplication.shared.applicationState == .background ? UIApplication.shared.backgroundTimeRemaining : nil
    }

    func begin(expiration: @escaping @MainActor () -> Void) {
        guard task == .invalid else { return }
        task = UIApplication.shared.beginBackgroundTask(withName: "Pendant sync") { [weak self] in
            // UIKit calls its expiration handler on the main thread. Issue STOP before yielding the assertion.
            MainActor.assumeIsolated {
                expiration()
                self?.end()
            }
        }
    }

    func end() {
        let prior = task
        task = .invalid
        if prior != .invalid { UIApplication.shared.endBackgroundTask(prior) }
    }
}

extension SyncEngine {
    static func live(protectedDataAvailable available: Bool) -> SyncEngine {
        let directory = (try? SyncJournalStore.defaultDirectory())
            ?? URL.applicationSupportDirectory.appending(path: "Pendant Keeper", directoryHint: .isDirectory)
        let policy = IPhoneFilePolicy()
        return SyncEngine(radio: KeeperBluetooth(), store: SyncJournalStore(directory: directory, policy: policy),
                          library: nil, protectedDataAvailable: available, openArchive: { unlocked in
            try KeeperArchive(root: directory.appending(path: "Archive"), protectedDataAvailable: unlocked, policy: policy)
        }, background: IPhoneBackgroundTask())
    }
}
