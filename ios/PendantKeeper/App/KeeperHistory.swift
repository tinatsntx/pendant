import Foundation
import Observation
import PendantHistory
#if canImport(UIKit)
import UIKit
#endif

/// Keeper's imported Limitless history (parity plan phase 6a-2, docs/keeper-ai-design.md §21): the one shared store,
/// the one import that may run, and the reads the history screens and Today make. Read-only: the history is only
/// shown. Nothing here sends, shares, exports, plays or asks a model about it.
///
/// - **One store, made lazily.** `LimitlessHistoryStore` lives in Keeper's support folder
///   (`Application Support/Pendant Keeper/Limitless History`, out of the device backup). It is made the first time
///   the owner imports, or when a history file is already on this iPhone. Looking never creates one, so an ordinary
///   launch writes nothing.
/// - **One import at a time** (`HistoryImportSlot`), owned here rather than by a screen, so leaving the screen
///   doesn't stop it. It runs off the main actor, on the store's actor, and stops between days when the owner taps
///   Stop, when the iPhone locks, or when iOS ends the time it gave after Keeper left the screen.
/// - **No folder is remembered.** The chosen folder's URL lives only for its import: no bookmark, no saved path,
///   no logging. Its security-scoped access is held for the whole import and ended on every path
///   (`HistoryImportRun`).
@MainActor
@Observable
final class KeeperHistory {
    static let shared = KeeperHistory()

    private(set) var slot = HistoryImportSlot<HistoryImportOutcome>()
    /// Moves each time an import ends, and when a read that failed (the iPhone was locked, say) may now succeed.
    /// Screens and Today read again when it moves.
    private(set) var revision = 0
    /// The days with history in Today's zone, as Today's list last read them, for its day pages' link.
    private(set) var todayDays: Set<String> = []
    private(set) var todayZone: TimeZone = .current

    @ObservationIgnored private var store: LimitlessHistoryStore?
    @ObservationIgnored private var importTask: Task<Void, Never>?
    @ObservationIgnored private var watchers: [any NSObjectProtocol] = []
    @ObservationIgnored private var retryWatcher: (any NSObjectProtocol)?
    #if canImport(UIKit)
    @ObservationIgnored private var backgroundTime = UIBackgroundTaskIdentifier.invalid
    #endif

    private init() {}

    var isImporting: Bool { slot.isRunning }

    /// Keeper's support folder, beside the sync journal and the archive.
    private static func supportFolder() -> URL? { try? SyncJournalStore.defaultDirectory() }

    /// The shared store when a history is already on this iPhone, else nil. Looking never creates one.
    func storeIfPresent() -> LimitlessHistoryStore? {
        if let store { return store }
        guard let support = Self.supportFolder() else { return nil }
        let file = support.appending(path: LimitlessHistoryStore.folderName, directoryHint: .isDirectory)
            .appending(path: LimitlessHistoryStore.fileName)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        return makeStore(support)
    }

    private func makeStore(_ support: URL) -> LimitlessHistoryStore {
        let made = LimitlessHistoryStore(support: support)
        store = made
        return made
    }

    // MARK: Importing

    /// Imports the folder the owner just chose in Files. Does nothing while an import runs.
    func startImport(_ folder: URL) {
        guard let ticket = slot.begin() else { return }
        guard let support = Self.supportFolder() else {
            importEnded(ticket, .refused(.storeUnavailable))
            return
        }
        let store = self.store ?? makeStore(support)
        let access = ChosenFolderAccess(url: folder)
        watchWhileImporting()
        importTask = Task { [weak self] in
            let outcome = await HistoryImportRun.run(folder: folder, access: access) { url in
                try await store.importFolder(at: url)
            }
            self?.importEnded(ticket, outcome)
        }
    }

    /// Asks the running import to stop after the day it is reading. Days saved before are kept.
    func stopImport(_ cause: HistoryImportStopCause = .owner) {
        guard slot.stop(cause) else { return }
        importTask?.cancel()
    }

    private func importEnded(_ ticket: Int, _ outcome: HistoryImportOutcome) {
        guard slot.finish(ticket, outcome) else { return }
        importTask = nil
        stopWatching()
        // Even a refused import may have opened the store and set a damaged copy aside: read again.
        revision += 1
    }

    /// While an import runs: stop it when the iPhone locks, and ask iOS for time to finish when Keeper leaves the
    /// screen, stopping it if that time runs out. Notifications only; nothing polls.
    private func watchWhileImporting() {
        #if canImport(UIKit)
        stopWatching()
        let center = NotificationCenter.default
        watchers = [
            center.addObserver(forName: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil,
                               queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.stopImport(.locked) }
            },
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil,
                               queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.askForBackgroundTime() }
            },
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil,
                               queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.endBackgroundTime() }
            },
        ]
        #endif
    }

    private func stopWatching() {
        for watcher in watchers { NotificationCenter.default.removeObserver(watcher) }
        watchers = []
        endBackgroundTime()
    }

    private func askForBackgroundTime() {
        #if canImport(UIKit)
        guard slot.isRunning, backgroundTime == .invalid else { return }
        backgroundTime = UIApplication.shared.beginBackgroundTask(withName: "Limitless history import") { [weak self] in
            // UIKit calls its expiration handler on the main thread.
            MainActor.assumeIsolated {
                self?.stopImport(.background)
                self?.endBackgroundTime()
            }
        }
        #endif
    }

    private func endBackgroundTime() {
        #if canImport(UIKit)
        let prior = backgroundTime
        backgroundTime = .invalid
        if prior != .invalid { UIApplication.shared.endBackgroundTask(prior) }
        #endif
    }

    // MARK: Reading

    /// What the history screen lists.
    struct Overview: Sendable, Equatable {
        /// Local days with at least one entry, newest first, including days with no Keeper recordings.
        var days: [String]
        /// The last import's report, as the store saved it (an import Keeper closed during reads as interrupted).
        var lastImport: HistoryImportReport?
        /// Whether the store set a damaged copy aside since it opened.
        var setAside: Bool

        /// No history on this iPhone yet.
        static let empty = Overview(days: [], lastImport: nil, setAside: false)
    }

    nonisolated static func overview(of store: LimitlessHistoryStore, zone: TimeZone) async throws -> Overview {
        let days = try await store.dayNames(timeZone: zone)
        let last = try await store.imports().first
        let setAside = await store.setAside
        return Overview(days: HistoryDays.newestFirst(days), lastImport: last, setAside: !setAside.isEmpty)
    }

    /// A day's entries, each lifelog once on the day it starts, through the on-device source check.
    nonisolated static func entries(on link: HistoryDayLink, in store: LimitlessHistoryStore) async throws -> [HistoryEntrySummary] {
        let found = try await store.entries(onDay: link.day, timeZone: link.timeZone)
        return await HistoryOnDevice.entries(found)
    }

    /// An entry's page, through the on-device source check. Nil when it is no longer stored.
    nonisolated static func page(for link: HistoryEntryLink, in store: LimitlessHistoryStore) async throws -> HistoryEntryPage? {
        let found = try await store.entry(id: link.entryID)
        guard let entry = await HistoryOnDevice.entry(found) else { return nil }
        return HistoryEntryPage(entry: entry, link: link)
    }

    /// Search hits for a phrase, through the on-device source check.
    nonisolated static func search(_ words: String, in store: LimitlessHistoryStore) async throws -> [HistorySearchHit] {
        let found = try await store.search(phrase: words, limit: HistorySearchState.limit)
        return await HistoryOnDevice.hits(found)
    }

    /// The days Today lists for imported history in its own zone: every day with history for an empty phrase, or
    /// the days whose history holds the phrase. Never creates the history, and never waits behind a running import
    /// (Today then keeps the days it read before; it reads again when the import ends).
    nonisolated static func days(matching phrase: String, zone: TimeZone) async -> [String] {
        let (store, cached) = await MainActor.run { () -> (LimitlessHistoryStore?, [String]) in
            let history = KeeperHistory.shared
            let cached = history.todayZone == zone ? Array(history.todayDays) : []
            return (history.isImporting ? nil : history.storeIfPresent(), cached)
        }
        let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let store else { return trimmed.isEmpty ? cached : [] }
        do {
            if trimmed.isEmpty {
                let days = try await store.dayNames(timeZone: zone)
                await shared.rememberTodayDays(days, zone: zone)
                return days
            }
            guard let words = HistorySearchState.normalized(trimmed) else { return [] }
            let hits = await HistoryOnDevice.hits(try await store.search(phrase: words, limit: 500))
            return HistoryDays.names(of: hits.map(\.entryStart), in: zone)
        } catch {
            await shared.readFailed()
            return trimmed.isEmpty ? cached : []
        }
    }

    private func rememberTodayDays(_ days: [String], zone: TimeZone) {
        todayDays = Set(days)
        todayZone = zone
    }

    /// A read failed, perhaps because the iPhone is locked: read again once Keeper is active, once.
    private func readFailed() {
        #if canImport(UIKit)
        guard retryWatcher == nil else { return }
        retryWatcher = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil,
                                                              queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.retryReads() }
        }
        #endif
    }

    private func retryReads() {
        if let retryWatcher { NotificationCenter.default.removeObserver(retryWatcher) }
        retryWatcher = nil
        revision += 1
    }
}

/// The chosen folder's security-scoped access, started and ended by `HistoryImportRun` around one import.
private struct ChosenFolderAccess: HistoryFolderAccess {
    let url: URL

    func begin() -> Bool { url.startAccessingSecurityScopedResource() }
    func end() { url.stopAccessingSecurityScopedResource() }
}
