import Foundation
import Observation
import PendantAssistant
import PendantAudio
import PendantHistory
#if canImport(UIKit)
import UIKit
#endif

/// Keeper's imported Limitless history (parity plan phase 6a-2, docs/keeper-ai-design.md §21): the one shared store,
/// the one import that may run, and the reads the history screens and Today make. Read-only: the history is only
/// shown, and since phase 6a-3 (§22) its audio is played here. Since phase 6a-4 (§23) on-device Ask reads its text
/// through `KeeperHistoryAskSource`, below. Nothing here sends, shares or exports it.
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
/// - **One player** (phase 6a-3). `audio` plays only what `openAudio` hands it: a window's file, opened and checked in
///   full by the store (`playbackAudio(for:)`), read through `HistoryClipBytes`. No URL or path reaches it. Opening
///   another window closes the last; leaving its page, an import starting or ending closes it; the app leaving the
///   screen or the iPhone locking pauses it. It never plays until the owner taps Play.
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
    /// The one player for imported audio.
    let audio = OggOpusPlayer()
    /// The window `audio` holds, if any.
    private(set) var audioLink: HistoryAudioLink?
    private(set) var audioOwner: UUID?

    @ObservationIgnored private var store: LimitlessHistoryStore?
    @ObservationIgnored private var importTask: Task<Void, Never>?
    @ObservationIgnored private var watchers: [any NSObjectProtocol] = []
    @ObservationIgnored private var retryWatchers: [any NSObjectProtocol] = []
    @ObservationIgnored private var audioWatchers: [any NSObjectProtocol] = []
    @ObservationIgnored private var todayClock = HistoryReadClock()
    #if canImport(UIKit)
    @ObservationIgnored private var backgroundTime = UIBackgroundTaskIdentifier.invalid
    #endif

    private init() {}

    var isImporting: Bool { slot.isRunning }

    /// Keeper's support folder, beside the sync journal and the archive.
    private nonisolated static func supportFolder() -> URL? { try? SyncJournalStore.defaultDirectory() }

    /// The history file's place in the support folder. Naming it creates nothing.
    private nonisolated static func historyFile(in support: URL) -> URL {
        support.appending(path: LimitlessHistoryStore.folderName, directoryHint: .isDirectory)
            .appending(path: LimitlessHistoryStore.fileName)
    }

    /// Whether a history file is on this iPhone. Only looks: nothing is opened or created.
    nonisolated static func historyFileExists() -> Bool {
        guard let support = supportFolder() else { return false }
        return FileManager.default.fileExists(atPath: historyFile(in: support).path)
    }

    /// The shared store when a history is already on this iPhone, else nil. Looking never creates one.
    func storeIfPresent() -> LimitlessHistoryStore? {
        guard let support = Self.supportFolder() else { return nil }
        let file = Self.historyFile(in: support)
        // An import can cache the actor and then reject the folder before opening its database.
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        if let store { return store }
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
        // The import may replace or remove the audio being played.
        closeAudio()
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
        closeAudio()
        // Even a refused import may have opened the store and set a damaged copy aside: read again.
        todayClock.historyChanged()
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
        /// Local days with at least one entry or audio window, newest first, including days with no Keeper
        /// recordings. A day with only audio is listed, so audio with no lifelog can still be reached.
        var days: [String]
        /// The last import's report, as the store saved it (an import Keeper closed during reads as interrupted).
        var lastImport: HistoryImportReport?
        /// Whether the store set a damaged copy aside since it opened.
        var setAside: Bool

        /// No history on this iPhone yet.
        static let empty = Overview(days: [], lastImport: nil, setAside: false)
    }

    nonisolated static func overview(of store: LimitlessHistoryStore, zone: TimeZone) async throws -> Overview {
        let days = try await store.historyDayNames(timeZone: zone)
        let last = try await store.imports().first
        let setAside = await store.setAside
        return Overview(days: days, lastImport: last, setAside: !setAside.isEmpty)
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
    /// the days whose history holds the phrase. During an import only the unfiltered list uses cached days.
    /// A read already queued on the store can finish after the import.
    nonisolated static func days(matching phrase: String, zone: TimeZone) async -> [String] {
        let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        let (store, cached, ticket) = await MainActor.run { () -> (LimitlessHistoryStore?, [String], HistoryReadClock.Ticket?) in
            let history = KeeperHistory.shared
            let cached = history.todayZone == zone ? Array(history.todayDays) : []
            guard !Task.isCancelled, !history.isImporting, let store = history.storeIfPresent() else {
                return (nil, cached, nil)
            }
            return (store, cached, trimmed.isEmpty ? history.todayClock.begin() : nil)
        }
        guard let store else { return trimmed.isEmpty ? cached : [] }
        do {
            if let ticket {
                let days = try await store.historyDayNames(timeZone: zone)
                await shared.rememberTodayDays(days, zone: zone, ticket: ticket)
                return days
            }
            guard let words = HistorySearchState.normalized(trimmed) else { return [] }
            let hits = await HistoryOnDevice.hits(try await store.search(phrase: words, limit: 500))
            return HistoryDays.names(of: hits.map(\.entryStart), in: zone)
        } catch {
            if !Task.isCancelled { await shared.readFailed() }
            return trimmed.isEmpty ? cached : []
        }
    }

    private func rememberTodayDays(_ days: [String], zone: TimeZone, ticket: HistoryReadClock.Ticket) {
        guard !Task.isCancelled, !isImporting, todayClock.accepts(ticket) else { return }
        todayDays = Set(days)
        todayZone = zone
    }

    /// Retry once when protected data is available, even if the app became active before unlock.
    private func readFailed() {
        #if canImport(UIKit)
        guard retryWatchers.isEmpty else { return }
        let names = [UIApplication.didBecomeActiveNotification, UIApplication.protectedDataDidBecomeAvailableNotification]
        retryWatchers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.retryReads() }
            }
        }
        #endif
    }

    private func retryReads() {
        #if canImport(UIKit)
        guard UIApplication.shared.isProtectedDataAvailable, !retryWatchers.isEmpty else { return }
        #endif
        for watcher in retryWatchers { NotificationCenter.default.removeObserver(watcher) }
        retryWatchers = []
        todayClock.historyChanged()
        revision += 1
    }

    // MARK: Audio

    /// The audio windows a day page lists: every window overlapping the local day, one row each.
    nonisolated static func audio(on link: HistoryDayLink, in store: LimitlessHistoryStore) async throws -> [HistoryAudioRow] {
        guard let day = link.interval else { return [] }
        return HistoryAudioRow.rows(try await store.clips(overlapping: day), reference: day.start, timeZone: link.timeZone)
    }

    /// The audio windows an entry page lists: every window overlapping the entry's start to end, one row each.
    nonisolated static func audio(for page: HistoryEntryPage, zone: TimeZone,
                                  in store: LimitlessHistoryStore) async throws -> [HistoryAudioRow] {
        let span = DateInterval(start: page.start, end: max(page.start, page.end))
        return HistoryAudioRow.rows(try await store.clips(overlapping: span), reference: page.start, timeZone: zone)
    }

    /// Opens `link`'s audio in the one player, closing whatever it held. Nothing plays until the owner taps Play.
    /// Does nothing during an import, which can change the audio.
    func openAudio(_ link: HistoryAudioLink, owner: UUID) {
        guard !isImporting else { return }
        let store = storeIfPresent()
        audioLink = link
        audioOwner = owner
        watchAudio()
        audio.prepare {
            guard let store else { throw OggOpusFailure(HistoryPlaybackRefusal.gone.message) }
            do {
                return HistoryClipBytes(audio: try await store.playbackAudio(for: link))
            } catch let refusal as HistoryPlaybackRefusal {
                throw OggOpusFailure(refusal.message)
            } catch {
                throw OggOpusFailure(HistoryWording.audioUnavailable)
            }
        }
    }

    /// A departing page can close only its own player session. An import closes any session.
    func closeAudio(owner: UUID? = nil) {
        if let owner, owner != audioOwner { return }
        audioOwner = nil
        audioLink = nil
        audio.close()
        for watcher in audioWatchers { NotificationCenter.default.removeObserver(watcher) }
        audioWatchers = []
    }

    /// While a window is open: pause it when Keeper leaves the screen or the iPhone locks. Notifications only.
    private func watchAudio() {
        #if canImport(UIKit)
        guard audioWatchers.isEmpty else { return }
        let names = [UIApplication.didEnterBackgroundNotification, UIApplication.protectedDataWillBecomeUnavailableNotification]
        audioWatchers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.audio.suspend() }
            }
        }
        #endif
    }
}

/// On-device Ask's read-only view of the history (phase 6a-4, docs/keeper-ai-design.md §23): the one lazy store, through
/// the history's own on-device check (`HistoryOnDevice`), never during an import. It reads only text: no audio, clip or
/// file reaches Ask. It writes nothing and never creates the store, so asking writes nothing to the history. Ask judges
/// every segment again (`ImportedHistoryPrivacy`) and keeps it on this iPhone.
struct KeeperHistoryAskSource: ImportedHistoryReading {
    /// Whether Ask has a history to search, for opening Ask on an iPhone with no transcripts yet.
    static func isPresent() -> Bool { KeeperHistory.historyFileExists() }

    func availability() async -> ImportedHistoryAvailability {
        await MainActor.run { () -> ImportedHistoryAvailability in
            let history = KeeperHistory.shared
            if history.isImporting { return .importing }
            guard KeeperHistory.historyFileExists() else { return .none }
            guard history.storeIfPresent() != nil else { return .unavailable }
            return .ready(revision: history.revision)
        }
    }

    func segments(matching phrase: String, startingIn interval: DateInterval?, entryIDs: Set<String>?, limit: Int) async throws -> [ImportedSegment] {
        let store = try await Self.readableStore()
        let found = try await store.search(phrase: phrase, limit: min(max(limit, 1), 500), startingIn: interval, entryIDs: entryIDs)
        return await HistoryOnDevice.hits(found).compactMap(Self.segment)
    }

    func entry(_ id: String) async throws -> [ImportedSegment]? {
        let store = try await Self.readableStore()
        guard let entry = await HistoryOnDevice.entry(try await store.entry(id: id)) else { return nil }
        return entry.segments.map { segment in
            ImportedSegment(entryID: entry.id, ordinal: segment.ordinal,
                            segmentHash: HistoryIdentifiers.segmentHash(entryID: entry.id, ordinal: segment.ordinal, text: segment.text),
                            text: segment.text, speaker: segment.speaker, entryStart: entry.start, entryEnd: entry.end,
                            start: segment.start, end: segment.end)
        }
    }

    /// The store while no import runs; it reads nothing during one.
    private static func readableStore() async throws -> LimitlessHistoryStore {
        let store = await MainActor.run { () -> LimitlessHistoryStore? in
            let history = KeeperHistory.shared
            return history.isImporting ? nil : history.storeIfPresent()
        }
        guard let store else { throw HistoryStoreError.unavailable(AskWording.historyUnavailable) }
        return store
    }

    /// A hit as Ask reads it; nil without its entry's end, which Ask needs to judge Private days.
    private static func segment(_ hit: HistorySearchHit) -> ImportedSegment? {
        guard let end = hit.entryEnd else { return nil }
        return ImportedSegment(entryID: hit.entryID, ordinal: hit.segment.ordinal, segmentHash: hit.segmentHash,
                               text: hit.segment.text, speaker: hit.segment.speaker, entryStart: hit.entryStart, entryEnd: end,
                               start: hit.segment.start, end: hit.segment.end)
    }
}

/// The only way imported audio reaches the player: a file the store opened and checked, read in bounded pieces. It has
/// no URL or path, so nothing else can be played through it.
private struct HistoryClipBytes: OggOpusByteSource {
    let audio: HistoryPlaybackAudio

    var byteCount: Int64 { audio.byteCount }

    func read(at offset: Int64, maximum: Int) throws -> Data {
        try audio.read(at: offset, maximum: maximum)
    }
}

/// The chosen folder's security-scoped access, started and ended by `HistoryImportRun` around one import.
private struct ChosenFolderAccess: HistoryFolderAccess {
    let url: URL

    func begin() -> Bool { url.startAccessingSecurityScopedResource() }
    func end() { url.stopAccessingSecurityScopedResource() }
}
