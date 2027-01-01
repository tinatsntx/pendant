import SwiftUI
import UIKit

@main
struct PendantKeeperApp: App {
    @UIApplicationDelegateAdaptor(KeeperAppDelegate.self) private var delegate

    var body: some Scene {
        WindowGroup {
            KeeperRootView(delegate: delegate)
                .environment(delegate.engine)
                .environment(delegate.automation)
                .environment(delegate.pendantLink)
                .environment(delegate.navigation)
                .environment(delegate.ask)
                .environment(delegate.reminders)
                .environment(delegate.recaps)
                .environment(delegate.recapAlerts)
        }
    }
}

private struct KeeperRootView: View {
    let delegate: KeeperAppDelegate
    @Environment(SyncEngine.self) private var engine
    @Environment(KeeperAutomation.self) private var automation
    @Environment(KeeperNavigation.self) private var navigation
    @Environment(KeeperRemindersService.self) private var reminders
    @Environment(\.scenePhase) private var scenePhase
    @State private var aiState = KeeperAIState.shared

    private var libraryWorkActive: Bool {
        engine.archiveOpening || (!engine.recordingDatesComplete && engine.recordingUpdatePause == nil)
            || automation.media?.recordingLibrary.isLoading == true
    }

    private var keepScreenAwake: Bool {
        engine.shouldKeepScreenAwake || libraryWorkActive
    }

    var body: some View {
        // Today · Ask · Reminders · Recordings · Pendant (parity plan §4, an owner decision [A]: see `KeeperTab`).
        TabView(selection: Binding(get: { navigation.tab }, set: { navigation.tab = $0 })) {
            ForEach(KeeperTab.allCases, id: \.self) { tab in
                tabContent(tab)
                    .tabItem { Label(tab.title, systemImage: tab.systemImage) }
                    .tag(tab)
                    // Suggestions waiting for a decision; zero hides the badge.
                    .badge(tab == .reminders ? reminders.badge : 0)
            }
        }
        // The Reminders badge, read in the foreground once the library is open (never while the archive opens at
        // launch), after a to-do changes here or in a charging run, and as soon as a Private mark is asked for.
        // While the last badge read's marks couldn't judge, also when the archive opens or changes (S2).
        .task(id: BadgeReload(revision: reminders.revision, privacy: aiState.privacyRevision,
                              active: scenePhase == .active, libraryOpen: automation.media != nil,
                              archive: reminders.badgeWaitsForMarks ? automation.media?.refreshID ?? -1 : nil)) {
            guard scenePhase == .active, automation.media != nil else { return }
            await reminders.refreshBadge()
        }
        // Phase 4b-1: runs of the morning recap and scheduled prompts missed while no charging wake came are caught up
        // when Keeper is in the foreground with its library open and no sync batch running, never announced.
        .task(id: RecapCatchUp(active: scenePhase == .active, libraryOpen: automation.media != nil, busy: engine.isBusy)) {
            guard scenePhase == .active, automation.media != nil, !engine.isBusy else { return }
            await KeeperRecapsService.shared.catchUp(engine: engine)
        }
        .onAppear {
            let active = scenePhase == .active
            engine.setStorageForeground(active)
            delegate.setLibraryWorkActive(libraryWorkActive)
            delegate.setEngineKeepAwake(engine.shouldKeepScreenAwake, resetTimer: active)
            if active {
                engine.automation?.setReminderForeground(true)
                engine.returnToForeground(protectedDataAvailable: UIApplication.shared.isProtectedDataAvailable)
            }
        }
        .alert("Pendant storage", isPresented: Binding(
            get: { scenePhase == .active && engine.storageFreeingAlert != nil },
            set: { if !$0 { engine.storageFreeingAlert = nil } }
        )) {
            Button("OK") { engine.storageFreeingAlert = nil }
        } message: { Text(engine.storageFreeingAlert ?? "") }
        .onChange(of: keepScreenAwake, initial: true) { _, _ in
            delegate.setLibraryWorkActive(libraryWorkActive)
            delegate.setEngineKeepAwake(engine.shouldKeepScreenAwake)
        }
        .onChange(of: libraryWorkActive, initial: true) { _, active in
            delegate.setLibraryWorkActive(active)
        }
        .onChange(of: scenePhase) { _, next in
            let active = next == .active
            engine.setStorageForeground(active)
            engine.sceneBackgroundTimeChanged(remaining: next == .background ? UIApplication.shared.backgroundTimeRemaining : nil)
            if active {
                delegate.setLibraryWorkActive(libraryWorkActive)
                delegate.setEngineKeepAwake(engine.shouldKeepScreenAwake, resetTimer: true)
                engine.automation?.setReminderForeground(true)
                engine.returnToForeground(protectedDataAvailable: UIApplication.shared.isProtectedDataAvailable)
                // A dictation language or speech model added in Settings may unblock queued recordings.
                automation.transcriptionEnginesChanged()
            } else if next == .background {
                engine.enteredBackground()
            }
        }
    }

    private struct RecapCatchUp: Hashable {
        let active: Bool
        let libraryOpen: Bool
        let busy: Bool
    }

    private struct BadgeReload: Hashable {
        let revision: Int
        let privacy: Int
        let active: Bool
        let libraryOpen: Bool
        let archive: Int?
    }

    @ViewBuilder private func tabContent(_ tab: KeeperTab) -> some View {
        // Today can open the existing transcript store independently. It checks
        // the completed date marker and any archive faults before first use.
        // A real migration still uses the progress/recovery surface below.
        if tab != .pendant && tab != .today && engine.archiveOpening && !engine.archiveReady {
            ProgressView("Updating recordings")
                .pauseBar(shown: tab == .today)
        } else if tab != .pendant && engine.showsRecordingUpdate {
            let dates = engine.displayedRecordingDates
            VStack(spacing: 14) {
                Text("Updating recordings").font(.headline)
                ProgressView(value: Double(dates.done), total: Double(max(1, dates.total)))
                Text("\(dates.done.formatted()) of \(dates.total.formatted()) pages").monospacedDigit()
                if let pause = engine.recordingUpdatePause { Text(pause) }
                if engine.recordingUpdateError != nil {
                    Button("Retry date update") { engine.retryRecordingUpdate() }
                }
                if engine.archiveReady {
                    Text("You can still sync and free space in the Pendant tab.").foregroundStyle(.secondary)
                }
            }
            .multilineTextAlignment(.center)
            .padding()
            .pauseBar(shown: tab == .today)
        } else if tab != .pendant && !engine.recordingDatesComplete && engine.library != nil &&
                  !(tab == .today && engine.archiveOpening) {
            KeeperLibraryUnavailable()
                .pauseBar(shown: tab == .today)
        } else {
            switch tab {
            case .today: KeeperLibraryTab(section: .today)
            case .ask: AskTab()
            case .reminders: RemindersTab()
            case .recordings: KeeperLibraryTab(section: .recordings)
            case .pendant: PendantTab()
            }
        }
    }
}

@MainActor
final class KeeperAppDelegate: NSObject, UIApplicationDelegate {
    private var speechObserver: RecentSpeechObserver?
    private let radio = KeeperBluetooth()
    private let services = IPhoneAutomation()
    private let libraryBackground = IPhoneBackgroundTask(name: "Open recording library")
    private var engineKeepAwake = false
    private var libraryKeepAwake = false
    private var keepAwakeTimer: Timer?
    lazy var automation = KeeperAutomation(requestCharging: services.submitChargingRequest(earliest:))
    lazy var engine = SyncEngine.live(protectedDataAvailable: UIApplication.shared.isProtectedDataAvailable,
                                      radio: radio, services: services)
    /// The Pendant card's battery and signal, read on the radio's open link.
    var pendantLink: PendantLinkStatus { radio.link }
    let navigation = KeeperNavigation()
    /// Ask (phase 3b-2), built once, the first time a screen needs it; nothing is opened at launch.
    let ask = KeeperAskService()
    /// The Reminders tab's to-dos and badge (phase 4a-2), opened the first time a screen needs them.
    let reminders = KeeperRemindersService.shared
    /// Recaps' history and schedules (phases 4b-1 and 4b-2), opened the first time a screen or a wake needs them.
    let recaps = KeeperRecapsService.shared
    /// The owner's opt-in recap alerts (phase 4b-2): off until turned on in Recaps › Schedules.
    let recapAlerts = KeeperRecapAlerts.shared

    private var shouldKeepAwake: Bool {
        engineKeepAwake || libraryKeepAwake
    }

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // The privacy epoch's writers are wired before any archive commit or transcript save. This reads
        // no file: AI files (the usage ledger, the activity log) are read only when an AI feature first
        // needs them, so they can never delay sync or Bluetooth restoration.
        _ = KeeperPrivacy.shared
        // A running pause is known from memory when a sync asks. Making the state reads the marks off the main actor.
        let marks = KeeperAIState.shared
        engine.leavesPendantClock = { marks.leavesPendantClock(settingTo: $0) }
        // Phase 4b-2: a tap on a recap alert, including one that launched Keeper, opens its entry on Today. Other
        // alerts' taps open Keeper as before. Set before launch finishes, so the launching tap is delivered.
        KeeperRecapAlerts.routeTaps(to: self)
        automation.lastDownload = { [weak engine] in engine?.speechDownload }
        engine.onArchiveNeedsScheduling = automation.schedule(in:)
        engine.onKeepScreenAwakeChanged = { [weak self] active in
            self?.setEngineKeepAwake(active)
        }
        services.register(engine: engine, automation: automation)
        engine.onNewAudioArchived = automation.queueRecentWake
        speechObserver = RecentSpeechObserver(read: { [automation, engine] in
            .init(access: automation.speechAccess(engine), archive: automation.media?.refreshID,
                  retry: automation.recentRetry)
        }, changed: { [automation, engine] access in
            automation.updateRecentWork(engine: engine, access: access)
        })
        // Phase 4b-1: recaps and scheduled prompts queue their next run through the one charging request.
        KeeperRecapsService.shared.queueCharging = { [services] earliest in await services.submitRecapChargingRequest(earliest: earliest) }
        // A Shortcut can run while Keeper is still opening its archive after a cold launch.
        KeeperMedia.waitForArchiveUpdate = { [engine] in try await engine.waitForRecordingUpdate() }
        KeeperMedia.opener = { [automation, engine] in try await automation.openMedia(engine: engine) }
        if application.applicationState == .background { engine.pauseRecordingUpdate() }
        if options?[.bluetoothCentrals] != nil { radio.openForRestoration() }
        engine.launch()
        NotificationCenter.default.addObserver(self, selector: #selector(handleDidBecomeActive),
                                               name: UIApplication.didBecomeActiveNotification, object: nil)
        return true
    }

    func applicationProtectedDataWillBecomeUnavailable(_ application: UIApplication) {
        // Synchronously, on the main actor, before the sync engine hears of it: text judged before a
        // lock is refused at its last check, and a scan spanning it is rejected.
        KeeperMedia.protectedDataChanged()
        automation.stopRecentWork(.paused(.locked))
        engine.setProtectedDataAvailable(false)
        engine.noteLockState(idleTimerDisabled: application.isIdleTimerDisabled,
                             lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
                             appState: Self.applicationStateName(application.applicationState))
    }

    func applicationProtectedDataDidBecomeAvailable(_ application: UIApplication) {
        KeeperMedia.protectedDataChanged()
        // Launched while locked, Keeper couldn't read the marks. Read them before the sync an unlock starts.
        if !KeeperAIState.shared.privacyReadable { KeeperAIState.shared.reload() }
        engine.setProtectedDataAvailable(true)
        automation.retryRecent()
    }

    func setEngineKeepAwake(_ active: Bool, resetTimer: Bool = false) {
        let started = active && !engineKeepAwake
        engineKeepAwake = active
        applyIdleTimer(resetTimer: resetTimer || started)
    }

    func setLibraryWorkActive(_ active: Bool) {
        let started = active && !libraryKeepAwake
        libraryKeepAwake = active
        applyIdleTimer(resetTimer: started)
        if active {
            guard UIApplication.shared.applicationState != .background else { return }
            libraryBackground.begin { [weak self] in self?.engine.pauseRecordingUpdate() }
        } else {
            libraryBackground.end()
        }
    }

    @objc private func handleDidBecomeActive() {
        applyIdleTimer(resetTimer: true)
    }

    private func reassertIdleTimerIfActive() {
        guard shouldKeepAwake, UIApplication.shared.applicationState == .active else { return }
        applyIdleTimer(resetTimer: true)
    }

    private func applyIdleTimer(resetTimer: Bool) {
        let keepAwake = shouldKeepAwake
        if keepAwake && resetTimer && UIApplication.shared.isIdleTimerDisabled {
            UIApplication.shared.isIdleTimerDisabled = false
        }
        UIApplication.shared.isIdleTimerDisabled = keepAwake
        updateKeepAwakeTimer()
    }

    private func updateKeepAwakeTimer() {
        if shouldKeepAwake {
            guard keepAwakeTimer == nil else { return }
            let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.reassertIdleTimerIfActive()
                }
            }
            timer.tolerance = 5
            RunLoop.main.add(timer, forMode: .common)
            keepAwakeTimer = timer
        } else {
            keepAwakeTimer?.invalidate()
            keepAwakeTimer = nil
        }
    }

    private static func applicationStateName(_ state: UIApplication.State) -> String {
        switch state {
        case .active: "active"
        case .inactive: "inactive"
        case .background: "background"
        @unknown default: "unknown"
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
final class IPhoneBackgroundTask: KeeperBackgroundTask {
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
        }, background: IPhoneBackgroundTask(), automation: AutoSyncScheduler(services: services, interval: 5 * 60), revokePermit: {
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
