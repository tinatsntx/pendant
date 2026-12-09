import SwiftUI
import UIKit

@main
struct PendantKeeperApp: App {
    @UIApplicationDelegateAdaptor(KeeperAppDelegate.self) private var delegate
    private var engine: SyncEngine { delegate.engine }
    @Environment(\.scenePhase) private var scenePhase
    private var libraryWorkActive: Bool {
        engine.archiveOpening || delegate.automation.media?.recordingLibrary.isLoading == true
    }

    var body: some Scene {
        WindowGroup {
            TabView {
                KeeperLibraryTab(section: .today)
                    .tabItem { Label("Today", systemImage: "calendar") }
                KeeperLibraryTab(section: .recordings)
                    .tabItem { Label("Recordings", systemImage: "waveform") }
                SyncTab()
                    .tabItem { Label("Sync", systemImage: "arrow.triangle.2.circlepath") }
                ArchiveTab()
                    .tabItem { Label("Archive", systemImage: "archivebox") }
            }
            .environment(engine)
            .environment(delegate.automation)
            .onAppear {
                engine.setStorageForeground(scenePhase == .active)
                if scenePhase == .active { engine.automation?.setReminderForeground(true) }
            }
            .alert("Pendant storage", isPresented: Binding(
                get: { scenePhase == .active && engine.storageFreeingAlert != nil },
                set: { if !$0 { engine.storageFreeingAlert = nil } }
            )) {
                Button("OK") { engine.storageFreeingAlert = nil }
            } message: { Text(engine.storageFreeingAlert ?? "") }
            .onChange(of: engine.phase) { _, phase in UIApplication.shared.isIdleTimerDisabled = phase != .idle }
            .onChange(of: libraryWorkActive, initial: true) { _, active in
                delegate.setLibraryWorkActive(active)
            }
            .onChange(of: scenePhase) { _, next in
                engine.setStorageForeground(next == .active)
                engine.sceneBackgroundTimeChanged(remaining: next == .background ? UIApplication.shared.backgroundTimeRemaining : nil)
                if next == .active {
                    delegate.setLibraryWorkActive(libraryWorkActive)
                    engine.automation?.setReminderForeground(true)
                    engine.returnToForeground(protectedDataAvailable: UIApplication.shared.isProtectedDataAvailable)
                } else if next == .background {
                    engine.automation?.setReminderForeground(false)
                }
            }
        }
    }
}

@MainActor
final class KeeperAppDelegate: NSObject, UIApplicationDelegate {
    private let radio = KeeperBluetooth()
    private let services = IPhoneAutomation()
    private let libraryBackground = IPhoneBackgroundTask(name: "Open recording library")
    lazy var automation = KeeperAutomation(requestCharging: services.submitChargingRequest)
    lazy var engine = SyncEngine.live(protectedDataAvailable: UIApplication.shared.isProtectedDataAvailable,
                                      radio: radio, services: services)

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // The privacy epoch's writers are wired before any archive commit or transcript save. This reads
        // no file: AI files (the usage ledger, the activity log) are read only when an AI feature first
        // needs them, so they can never delay sync or Bluetooth restoration.
        _ = KeeperPrivacy.shared
        engine.onArchiveNeedsScheduling = automation.schedule(in:)
        services.register(engine: engine, automation: automation)
        // A Shortcut can run while Keeper is still opening its archive after a cold launch.
        KeeperMedia.opener = { [automation, engine] in try await automation.openMedia(engine: engine) }
        if options?[.bluetoothCentrals] != nil { radio.openForRestoration() }
        engine.launch()
        return true
    }

    func applicationProtectedDataWillBecomeUnavailable(_ application: UIApplication) {
        // Synchronously, on the main actor, before the sync engine hears of it: text judged before a
        // lock is refused at its last check, and a scan spanning it is rejected.
        KeeperMedia.protectedDataChanged()
        engine.setProtectedDataAvailable(false)
    }

    func applicationProtectedDataDidBecomeAvailable(_ application: UIApplication) {
        KeeperMedia.protectedDataChanged()
        engine.setProtectedDataAvailable(true)
    }

    func setLibraryWorkActive(_ active: Bool) {
        if active {
            guard UIApplication.shared.applicationState != .background else { return }
            // Expiration releases the assertion. Work resumes with the process if iOS suspends it.
            libraryBackground.begin(expiration: {})
        } else {
            libraryBackground.end()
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
    private let name: String

    init(name: String = "Pendant sync") { self.name = name }

    var remainingBackgroundTime: TimeInterval? {
        UIApplication.shared.applicationState == .background ? UIApplication.shared.backgroundTimeRemaining : nil
    }

    func begin(expiration: @escaping @MainActor () -> Void) {
        guard task == .invalid else { return }
        task = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            // UIKit calls its expiration handler on the main thread.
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
    static func live(protectedDataAvailable available: Bool, radio: KeeperBluetooth, services: IPhoneAutomation) -> SyncEngine {
        let directory = (try? SyncJournalStore.defaultDirectory())
            ?? URL.applicationSupportDirectory.appending(path: "Pendant Keeper", directoryHint: .isDirectory)
        let policy = KeeperArchiveBackupPolicy(support: directory.resolvingSymlinksInPath(),
                                               documents: URL.documentsDirectory.resolvingSymlinksInPath(),
                                               flags: DeviceBackupFlags())
        let engine = SyncEngine(radio: radio, store: SyncJournalStore(directory: directory, policy: policy),
                          library: nil, protectedDataAvailable: available, openArchive: { unlocked in
            try KeeperArchive(root: directory.appending(path: "Archive"), protectedDataAvailable: unlocked, policy: policy)
        }, background: IPhoneBackgroundTask(), automation: AutoSyncScheduler(services: services), revokePermit: {
            // The unverified-batch hold fails closed before the archive opens (a cold launch).
            // The resolved path: Core refuses a symlinked component (`/var` on iOS) if the fallback directory is used.
            try KeeperFreeing.revokePermit(in: policy.support.appending(path: "Archive"))
        })
        engine.makeFreeing = { library, notify in
            try KeeperFreeing(archive: library.archive, verifyAudio: KeeperPageDecoder.verifies,
                              prepareBackup: policy.apply, notify: notify)
        }
        return engine
    }
}
