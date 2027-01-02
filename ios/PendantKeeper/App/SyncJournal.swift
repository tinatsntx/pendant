import Foundation
import PendantCore

/// The page range a correlated status reply reported before a batch was requested.
struct SyncWindow: Codable, Equatable {
    let oldest: UInt32
    let newest: UInt32
    let session: UInt32
    let freePages: UInt64
    let totalPages: UInt64

    init(oldest: UInt32, newest: UInt32, session: UInt32, freePages: UInt64, totalPages: UInt64) {
        self.oldest = oldest
        self.newest = newest
        self.session = session
        self.freePages = freePages
        self.totalPages = totalPages
    }

    init(_ state: StorageState) {
        self.init(oldest: state.oldest, newest: state.newest, session: state.session,
                  freePages: state.freePages, totalPages: state.totalPages)
    }

    /// Status can name the page the Pendant is still writing as `newest`. On December 2, 2026 a real Pendant
    /// reported 2799839…2799856 with 17 occupied slots (95232 total, 95215 free) under current session 270026,
    /// and three batches each delivered exactly 2799839…2799855. The open page is sealed and delivered later.
    /// When the occupied-slot count matches the inclusive range, or neither reading, every reported index is
    /// expected. A count that matches neither reading is a contradiction (`agreesWithOccupiedSlots`), and such
    /// a sync can never be complete.
    var newestIsOpen: Bool {
        oldest <= newest && freePages <= totalPages && totalPages - freePages == UInt64(newest - oldest)
    }

    /// The occupied-slot count matches the bounds under the open or the inclusive reading.
    var agreesWithOccupiedSlots: Bool {
        guard oldest <= newest, freePages <= totalPages else { return false }
        let occupied = totalPages - freePages, span = UInt64(newest - oldest)
        return occupied == span || occupied == span + 1
    }

    /// Stored pages this sync must cover to be complete.
    var count: Int { Int(newest) - Int(oldest) + (newestIsOpen ? 0 : 1) }

    /// The required stored range, or nil when the Pendant holds no sealed page.
    var stored: PageGap? {
        count > 0 ? PageGap(first: oldest, last: oldest + UInt32(count - 1)) : nil
    }

    /// Within the reported bounds, including an open newest page that was sealed during the batch.
    func contains(_ index: UInt32) -> Bool { index >= oldest && index <= newest }

    func requires(_ index: UInt32) -> Bool { stored.map { index >= $0.first && index <= $0.last } ?? false }

    /// Older journals saved gaps through an open newest page. Only stored pages can be missing.
    func clip(_ gaps: [PageGap]) -> [PageGap] {
        guard let stored else { return [] }
        return gaps.compactMap { gap in
            let first = max(gap.first, stored.first), last = min(gap.last, stored.last)
            return first <= last ? PageGap(first: first, last: last) : nil
        }
    }
}

extension TrialStorageSnapshot {
    /// The same rule as `SyncWindow.agreesWithOccupiedSlots`, for a saved or fresh status: empty bounds with no
    /// occupied slot, or bounds whose occupied count fits the open or the inclusive reading.
    var agreesWithOccupiedSlots: Bool {
        guard freePages <= totalPages else { return false }
        let occupied = totalPages - freePages
        guard !isEmpty else { return occupied == 0 }
        let span = UInt64(newest - Int64(oldest))
        return occupied == span || occupied == span + 1
    }
}

/// Inclusive missing intervals keep sparse and very large windows bounded by actual coverage.
struct PageGap: Codable, Equatable {
    let first: UInt32
    let last: UInt32
    var count: Int { Int(last) - Int(first) + 1 }
    var label: String { first == last ? String(first) : "\(first)–\(last)" }

    /// The caller supplies sorted indices. Skip directly to this gap in a fragmented window.
    func removing(_ covered: [UInt32]) -> [Self] {
        var lower = 0
        var upper = covered.count
        while lower < upper {
            let mid = lower + (upper - lower) / 2
            if covered[mid] < first { lower = mid + 1 } else { upper = mid }
        }
        var start = UInt64(first)
        var gaps: [Self] = []
        for index in covered[lower...] {
            if index > last { break }
            if UInt64(index) < start { continue }
            if UInt64(index) > start { gaps.append(Self(first: UInt32(start), last: index - 1)) }
            start = UInt64(index) + 1
        }
        if start <= last { gaps.append(Self(first: UInt32(start), last: last)) }
        return gaps
    }
}

struct OutstandingWindow: Codable, Equatable, Identifiable {
    let id: UUID
    let peripheral: UUID
    let window: SyncWindow
    var gaps: [PageGap]
}

struct RememberedPendant: Codable, Equatable {
    let id: UUID
    var name: String
}

/// Optional on disk so recovery never infers the origin of an older batch from the current attempt.
enum SyncOrigin: String, Codable { case manual, automatic }

/// Written durably before the batch request and cleared only by a correlated OFF reply.
struct SyncRecord: Codable, Equatable {
    var id: UUID
    /// Nil only when an unreadable journal was replaced. Cleanup then needs a chosen Pendant.
    var peripheral: UUID?
    var window: SyncWindow?
    let started: Date
    var batchMayBeActive: Bool
    var origin: SyncOrigin?
    /// The Pendant acknowledged this batch's START write with a successful GATT write response. Until then, and for
    /// any cleanup connection of a batch that never got one (nil for records from earlier builds), nothing that
    /// arrives on the radio may be persisted.
    var startConfirmed: Bool?
    /// The unverified-batch hold (docs/keeper-downloads-on-recovery.md, "The unverified-batch hold"). Absent, and so
    /// held, from the durable `batchRequested` entry written before START. Set only in-process: in the same write as
    /// `startConfirmed` when nothing arrived before the START response, after every held message has been replayed
    /// and its archive results are durable with no anomaly, or when the START write threw and nothing was submitted.
    /// Never set by OFF, the gate clear, cleanup or retirement. Nil for records from earlier builds, which are held.
    var verified: Bool?
    /// The hold's storage-freeing lock was made durable (`SyncJournal.storageLockPending`), so finding the hold again
    /// does not lock again.
    var holdLocked: Bool?

    var held: Bool { verified != true }

    /// The key of every field any build has written. Each one this PR added is optional and fails toward holding when
    /// it is lost: no `startConfirmed` persists nothing, no `verified` is held and no `holdLocked` locks again.
    static let fieldKeys: Set<String> = [
        "id", "peripheral", "window", "started", "batchMayBeActive", "origin", "startConfirmed", "verified", "holdLocked",
    ]
}

struct SyncOutcome: Codable, Equatable, Identifiable {
    enum Result: String, Codable { case complete, incomplete, interrupted }
    let id: UUID
    let peripheral: UUID?
    let window: SyncWindow?
    let started: Date
    let finished: Date
    let result: Result
    var received = 0
    var newPages = 0
    var replayed = 0
    var conflicts = 0
    var unverified = 0
    var outsideWindow = 0
    var origin: SyncOrigin?
    var confirmedRecordingGrowth: Bool?
    /// Scheduling only. Older builds could finish capturing every page while an
    /// unverified START hold suppressed the storage check. A legacy "complete"
    /// must not postpone the first clean verification after an upgrade.
    var fullWindowStopSession: UInt32?
    /// Optional on older journals. Never used as storage evidence.
    var oldestPageReport: OldestPageReport?
    var missingRanges: [PageGap]?
    var needsCoverageReconciliation: Bool?
    var missing = 0
    var note = ""

    /// Saved outcomes are re-read under the current rules. Earlier builds could record a complete outcome for a
    /// status whose occupied-slot count contradicts its bounds; it never counts as verified coverage.
    var hasVerifiedCoverage: Bool {
        result == .complete && missing == 0 && conflicts == 0 && unverified == 0
            && window?.agreesWithOccupiedSlots != false
    }

    var isClean: Bool { hasVerifiedCoverage && outsideWindow == 0 }
}

struct JournalEvent: Codable, Equatable {
    enum Action: String, Codable {
        case rememberedPendant, batchRequested, correlatedStopStatus, correlatedFreshStatus
        case completed, interruptedAfterStop, unreadableJournalPreserved
        /// Preflight found downloads on with no Keeper batch journaled; Keeper sends its one STOP next.
        case foundDownloadsOn
        /// A correlated reply to the status sent after that STOP confirmed downloads OFF.
        case downloadsOnStopConfirmed
        /// That STOP was not confirmed OFF before the attempt ended.
        case downloadsOnStopUnconfirmed

        static let downloadsOnRecovery: Set<Action> = [.foundDownloadsOn, .downloadsOnStopConfirmed, .downloadsOnStopUnconfirmed]
    }
    let action: Action
    let sync: UUID?
    let peripheral: UUID?
    var requestID: UInt32?
    var detail: String?
    var date: Date
}

struct SyncJournal: Codable, Equatable {
    var version = 1
    var pendant: RememberedPendant?
    var active: SyncRecord?
    var history: [SyncOutcome] = []
    var events: [JournalEvent] = []
    var outstanding: [OutstandingWindow]?
    /// A storage-freeing lock not yet recorded by a coordinator. Written before the record that needed it is cleared
    /// or retired; the coordinator installed next records it, and only then is it removed.
    var storageLockPending: String?
    /// Identifies `storageLockPending`, so a coordinator that already recorded it writes nothing when it is reported
    /// again because removing it from the journal failed. Absent in journals written before it existed.
    var storageLockIncident: UUID?
    /// Unfinished downloads the owner set aside because that Bluetooth ID never answered, at most one for each ID, each
    /// record exactly as it was: still possibly active and never an outcome. Choosing that ID again makes it `active`
    /// first. Absent when there are none. A build without this field finds an unknown key and locks storage freeing.
    var setAside: [SyncRecord]?

    static let historyLimit = 200
    static let eventLimit = 2_000

    /// The key of every field any build has written (`main`'s are the first six). No field was ever renamed or removed,
    /// so no other key is tolerated.
    static let fieldKeys: Set<String> = [
        "version", "pendant", "active", "history", "events", "outstanding", "storageLockPending", "storageLockIncident",
        "setAside",
    ]

    /// The reason recorded for a lock whose incident survived without its reason.
    static let incompleteLockReason = "Recovered: the sync journal's storage-freeing lock record was incomplete."

    /// The reason when a set-aside download was damaged or contradicted another record.
    static let damagedSetAsideReason = "Recovered: a download set aside in the sync journal was damaged, so a storage-freeing safeguard may have been lost."

    /// Either lock field means a lock is pending: a damaged journal may keep only one of them.
    var storageLockIsPending: Bool { storageLockPending != nil || storageLockIncident != nil }

    func isSetAside(_ recorder: UUID?) -> Bool { recorder != nil && (setAside ?? []).contains { $0.peripheral == recorder } }

    /// Settles contradictions so that every ID stays blocked exactly once, and reports whether there were any. A possibly
    /// active batch already blocks its ID, and takes the pages from that ID's entry if its own are unknown. Of two
    /// entries for one ID, the first that names its pages stays. An entry that shares its sync's ID with another record
    /// gets a new one, because history is matched by it. A set-aside ID is not the current Pendant, so it has to be
    /// chosen, which starts its recovery.
    mutating func resolveSetAside() -> Bool {
        guard let saved = setAside else { return false }
        let current = active?.batchMayBeActive == true ? active?.peripheral : nil
        var kept: [SyncRecord] = []
        for record in saved where record.peripheral != current {
            if let i = kept.firstIndex(where: { $0.peripheral == record.peripheral }) {
                if kept[i].window == nil { kept[i] = record }
            } else { kept.append(record) }
        }
        if let current, active?.window == nil {
            active?.window = saved.first { $0.peripheral == current && $0.window != nil }?.window
        }
        // Missing pages outlive their history row, which is trimmed.
        var used = Set(history.map(\.id) + (outstanding ?? []).map(\.id) + [active].compactMap { $0?.id }), shared = false
        for i in kept.indices where !used.insert(kept[i].id).inserted {
            kept[i].id = UUID()
            shared = true
        }
        setAside = kept.isEmpty ? nil : kept
        let chosen = isSetAside(pendant?.id)
        if chosen { pendant = nil }
        return chosen || shared || kept.count != saved.count
    }

    var hasValidWindows: Bool {
        let windows = history.compactMap(\.window) + (active?.window.map { [$0] } ?? [])
        return version == 1 && windows.allSatisfy { $0.oldest <= $0.newest }
            && (outstanding ?? []).allSatisfy { saved in
                saved.window.oldest <= saved.window.newest && saved.gaps.allSatisfy {
                    $0.first <= $0.last && saved.window.contains($0.first) && saved.window.contains($0.last)
                }
            }
    }
}

enum JournalError: Error, Equatable {
    case batchAlreadyActive, gateNotPending, wrongRecorder, uncorrelated, wrongSync
}

/// The private journal at Library/Application Support/Pendant Keeper/sync-journal.json.
/// Every transition is a synced temporary file renamed into place, then a directory sync.
final class SyncJournalStore {
    let directory: URL
    let policy: any KeeperFilePolicy
    private let now: () -> Date
    private(set) var journal = SyncJournal()
    /// Damage found by any load in this process, also once it has been repaired.
    private(set) var foundDamage = false
    /// The last journal write failed. It may still have landed, so disk and `journal` may differ until one is read or
    /// written in full.
    private var uncertain = false

    var file: URL { directory.appending(path: "sync-journal.json") }

    init(directory: URL, policy: any KeeperFilePolicy, now: @escaping () -> Date = Date.init) {
        self.policy = policy
        self.directory = directory
        self.now = now
    }

    private var identityFile: URL { directory.appending(path: "batch-recorder.json") }

    private func savedRecorder() throws -> UUID? {
        do { return try JSONDecoder().decode(UUID.self, from: Data(contentsOf: identityFile)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        catch is DecodingError { return nil } // The operator must identify the original recorder.
    }

    /// The recorder file must agree with an active record on disk, or no later launch can load the journal. So a journal
    /// that may differ on disk is written again first.
    private func persistRecorder(_ id: UUID) throws {
        if uncertain { try commit(journal) }
        try Self.prepare(directory, policy: policy)
        try policy.writeSyncMetadata(JSONEncoder().encode(id), to: identityFile)
    }

    func identifyOriginal(_ pendant: RememberedPendant) throws {
        guard var record = journal.active, record.batchMayBeActive, record.peripheral == nil else {
            throw JournalError.wrongRecorder
        }
        if let saved = try savedRecorder(), saved != pendant.id { throw JournalError.wrongRecorder }
        try persistRecorder(pendant.id)
        record.peripheral = pendant.id
        var next = journal
        next.active = record
        next.pendant = pendant
        _ = next.resolveSetAside()
        next.events.append(.init(action: .rememberedPendant, sync: record.id, peripheral: pendant.id,
                                 detail: "Owner identified the original recorder", date: now()))
        try commit(next)
    }

    static func defaultDirectory() throws -> URL {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true)
        return support.resolvingSymlinksInPath().appending(path: "Pendant Keeper", directoryHint: .isDirectory)
    }

    /// A missing journal is empty. An undecodable journal is preserved byte-for-byte and replaced by
    /// a record that requires batch cleanup, because it might have described an active batch.
    /// A read failure (for example, before first unlock) throws and blocks syncing.
    @discardableResult
    func load() throws -> SyncJournal {
        let bytes: Data
        do { bytes = try Data(contentsOf: file) }
        catch let error as NSError where error.domain == NSCocoaErrorDomain &&
            [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) {
            journal = SyncJournal()
            let recorder = try savedRecorder()
            if recorder != nil || FileManager.default.fileExists(atPath: identityFile.path) {
                var next = journal
                next.active = SyncRecord(id: UUID(), peripheral: recorder, window: nil, started: now(), batchMayBeActive: true)
                try commit(next)
            }
            return journal
        }
        let aside = Self.readSetAside(bytes, now: now())
        if var decoded = try? JSONDecoder.keeper.decode(SyncJournal.self, from: aside.rest), decoded.hasValidWindows {
            // Damage that still decodes fails closed for storage freeing; capture goes on.
            let locked = decoded.storageLockPending
            Self.lockIfDamaged(&decoded, bytes)
            decoded.setAside = aside.records.isEmpty ? nil : aside.records
            let contradiction = decoded.resolveSetAside(), repaired = aside.damaged || contradiction
            if repaired || locked != decoded.storageLockPending || !Self.unrecognisedKeys(in: bytes).isEmpty { foundDamage = true }
            if repaired {
                decoded.storageLockPending = decoded.storageLockPending ?? SyncJournal.damagedSetAsideReason
                decoded.events.append(.init(action: .unreadableJournalPreserved, sync: nil, peripheral: nil,
                                            detail: try preserve(bytes), date: now()))
            }
            // Older history recorded counts only. Keep every uncertain index outstanding
            // until archive verification can replace the provisional ranges.
            var migrated = false
            for i in decoded.history.indices {
                let old = decoded.history[i]
                guard old.result != .complete, old.missingRanges == nil,
                      let window = old.window, let peripheral = old.peripheral else { continue }
                let gaps = window.stored.map { [$0] } ?? []
                decoded.history[i].missingRanges = gaps
                decoded.history[i].missing = window.count
                decoded.history[i].needsCoverageReconciliation = true
                if !gaps.isEmpty {
                    decoded.outstanding = (decoded.outstanding ?? []) + [.init(id: old.id, peripheral: peripheral, window: window, gaps: gaps)]
                }
                migrated = true
            }
            if migrated || repaired { try commit(decoded) }
            journal = decoded
            uncertain = false
            if var record = decoded.active, record.batchMayBeActive {
                let saved = try savedRecorder()
                if let id = record.peripheral {
                    if let saved, saved != id { throw JournalError.wrongRecorder }
                    if saved == nil { try persistRecorder(id) }
                } else if let saved {
                    record.peripheral = saved
                    var next = decoded
                    next.active = record
                    _ = next.resolveSetAside()
                    try commit(next)
                }
            }
            return journal
        }
        foundDamage = true
        let copy = try preserve(bytes)
        var replacement = SyncJournal()
        let record = SyncRecord(id: UUID(), peripheral: try savedRecorder(), window: nil, started: now(), batchMayBeActive: true)
        replacement.active = record
        replacement.setAside = aside.records
        _ = replacement.resolveSetAside()
        replacement.events.append(.init(action: .unreadableJournalPreserved, sync: record.id, peripheral: nil,
                                        detail: copy, date: now()))
        try commit(replacement)
        return journal
    }

    /// Keeps a damaged journal byte for byte beside the one that replaces it.
    private func preserve(_ bytes: Data) throws -> String {
        let copy = directory.appending(path: "sync-journal-unreadable-\(UUID().uuidString).json")
        try policy.writeSyncMetadata(bytes, to: copy)
        return copy.lastPathComponent
    }

    /// Reads the set-aside entries one by one, apart from the rest of the journal, so damage in one never costs another
    /// record. A damaged entry whose ID is readable still blocks that ID, as a possibly active batch with unknown pages.
    /// Only such a repaired entry has no window key, and it never has a start or verified flag.
    static func readSetAside(_ bytes: Data, now: Date) -> (rest: Data, records: [SyncRecord], damaged: Bool) {
        guard var top = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any],
              let saved = top.removeValue(forKey: "setAside"),
              let rest = try? JSONSerialization.data(withJSONObject: top) else { return (bytes, [], false) }
        let list = saved as? [Any], entries = list ?? [saved]
        var records: [SyncRecord] = [], damaged = list == nil
        for entry in entries {
            let fields = entry as? [String: Any] ?? [:]
            let record = (try? JSONSerialization.data(withJSONObject: fields)).flatMap { try? JSONDecoder.keeper.decode(SyncRecord.self, from: $0) }
            if fields.keys.contains(where: { !SyncRecord.fieldKeys.contains($0) }) { damaged = true }
            let pagesAreValid = record?.window.map { $0.oldest <= $0.newest }
                ?? (fields["window"] == nil && record?.startConfirmed == nil && record?.verified == nil)
            if let record, record.peripheral != nil, record.batchMayBeActive, pagesAreValid {
                records.append(record)
            } else {
                damaged = true
                guard let recorder = (fields["peripheral"] as? String).flatMap(UUID.init(uuidString:)) else { continue }
                records.append(SyncRecord(id: UUID(), peripheral: recorder, window: nil, started: now, batchMayBeActive: true))
            }
        }
        return (rest, records, damaged)
    }

    /// A journal that decodes can still be damaged, such as a bit flip in a key: the decoder skips a key it does not
    /// know, so the field it named reads as absent. A key no build wrote, at the top level or in the active record
    /// (where the lock and hold fields live), or a lock incident without its reason, makes a storage-freeing lock
    /// pending. It keeps any surviving incident, blocks trials, freeing and reconciliation, and is applied like any
    /// other lock (the permit revoked and a review record written); ordinary capture is unaffected. A wrong type or a
    /// lost required field does not decode at all, and the journal is preserved and replaced by a held record.
    static func lockIfDamaged(_ journal: inout SyncJournal, _ bytes: Data) {
        guard journal.storageLockPending == nil else { return }
        let unknown = unrecognisedKeys(in: bytes)
        if !unknown.isEmpty {
            journal.storageLockPending = boundedReason("Recovered: the sync journal had fields \(KeeperAppName.display) "
                + "does not recognise (\(unknown.joined(separator: ", "))), so a storage-freeing safeguard may have been lost.")
        } else if journal.storageLockIncident != nil {
            journal.storageLockPending = SyncJournal.incompleteLockReason
        }
    }

    /// Keys at the top level, or in the active or a set-aside record, that no build wrote.
    static func unrecognisedKeys(in bytes: Data) -> [String] {
        guard let top = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any] else { return ["(unreadable)"] }
        var unknown = top.keys.filter { !SyncJournal.fieldKeys.contains($0) }
        for (name, records) in [("active", [top["active"] as Any]), ("setAside", top["setAside"] as? [Any] ?? [])] {
            for case let record as [String: Any] in records {
                unknown += record.keys.filter { !SyncRecord.fieldKeys.contains($0) }.map { name + "." + $0 }
            }
        }
        return unknown.sorted()
    }

    /// The owner's decision: the unfinished download is kept as it is, no longer current, and a Pendant has to be chosen
    /// again. One write, so a process death leaves it either still waiting or set aside. Nothing is recorded as done.
    func setAside(_ id: UUID) throws {
        guard let record = journal.active, record.id == id, record.batchMayBeActive, record.peripheral != nil,
              record.window != nil, !journal.isSetAside(record.peripheral) else { throw JournalError.wrongSync }
        var next = journal
        next.active = nil
        next.pendant = nil
        next.setAside = (next.setAside ?? []) + [record]
        try commit(next)
    }

    /// The owner chose an ID whose download was set aside: it is current again, in one write, so its recovery comes
    /// before anything else with that ID.
    func takeUpSetAside(_ pendant: RememberedPendant) throws {
        guard journal.active == nil, let record = journal.setAside?.first(where: { $0.peripheral == pendant.id }) else {
            throw JournalError.batchAlreadyActive
        }
        try persistRecorder(pendant.id)
        var next = journal
        next.active = record
        next.pendant = pendant
        let others = (next.setAside ?? []).filter { $0.peripheral != pendant.id }
        next.setAside = others.isEmpty ? nil : others
        next.events.append(.init(action: .rememberedPendant, sync: record.id, peripheral: pendant.id,
                                 detail: "Chosen again with an unfinished download", date: now()))
        try commit(next)
    }

    func remember(_ pendant: RememberedPendant) throws {
        guard !journal.isSetAside(pendant.id) else { throw JournalError.batchAlreadyActive }
        var next = journal
        next.pendant = pendant
        next.events.append(.init(action: .rememberedPendant, sync: nil, peripheral: pendant.id, date: now()))
        try commit(next)
    }

    /// Persists the window before the batch request is written.
    func begin(_ record: SyncRecord) throws {
        guard journal.active == nil, record.batchMayBeActive, let recorder = record.peripheral, record.window != nil,
              !journal.isSetAside(recorder) else {
            throw JournalError.batchAlreadyActive
        }
        var next = journal
        try persistRecorder(recorder)
        next.active = record
        next.events.append(.init(action: .batchRequested, sync: record.id, peripheral: record.peripheral,
                                 detail: record.window.map { "\($0.oldest)-\($0.newest)" }, date: now()))
        try commit(next)
    }

    /// Records Keeper's recovery from downloads left on with no Keeper batch. Allowed only while no batch is
    /// journaled, so this stop can never clear, replace or stand in for a batch gate.
    func recordDownloadsOnRecovery(_ action: JournalEvent.Action, peripheral: UUID, requestID: UInt32?, detail: String) throws {
        guard JournalEvent.Action.downloadsOnRecovery.contains(action) else { throw JournalError.wrongSync }
        guard journal.active == nil else { throw JournalError.batchAlreadyActive }
        var next = journal
        next.events.append(.init(action: action, sync: nil, peripheral: peripheral, requestID: requestID, detail: detail, date: now()))
        try commit(next)
    }

    /// Records that the active batch's START write succeeded. Durable before any page of the batch is persisted.
    /// `verified` releases the hold in the same write, only when nothing arrived before the response.
    func confirmStart(_ id: UUID, verified: Bool) throws {
        guard var record = journal.active, record.id == id, record.batchMayBeActive else { throw JournalError.wrongSync }
        guard record.startConfirmed != true else { return }
        record.startConfirmed = true
        if verified { record.verified = true }
        var next = journal
        next.active = record
        try commit(next)
    }

    /// Releases the active batch's hold: every message held before START was confirmed has been replayed and its
    /// archive results are durable with no anomaly, or the START write threw and nothing was submitted.
    func releaseHold(_ id: UUID) throws {
        guard var record = journal.active, record.id == id, record.held else { return }
        record.verified = true
        var next = journal
        next.active = record
        try commit(next)
    }

    /// The hold found outside the process that set it, or not released: the deferred storage-freeing lock and the
    /// record's mark, in one write, before anything clears the gate or retires the record.
    func lockHold(_ id: UUID, reason: String) throws {
        guard var record = journal.active, record.id == id, record.held, record.holdLocked != true else { return }
        record.holdLocked = true
        var next = journal
        next.active = record
        if !journal.storageLockIsPending {
            next.storageLockPending = Self.boundedReason(reason)
            // The record names the incident, as when the same lock was kept only in memory before.
            next.storageLockIncident = id
        }
        try commit(next)
    }

    /// A storage-freeing lock that no coordinator could record yet.
    func deferStorageLock(_ reason: String, incident: UUID = UUID()) throws {
        guard !journal.storageLockIsPending else { return }
        var next = journal
        next.storageLockPending = Self.boundedReason(reason)
        next.storageLockIncident = incident
        try commit(next)
    }

    /// A lock's reason as saved: at most 4096 Unicode scalars, so the journal never keeps an unbounded one that every
    /// retry would publish again.
    static func boundedReason(_ reason: String) -> String {
        let limit = 4096
        guard reason.unicodeScalars.count > limit else { return reason }
        var kept = String.UnicodeScalarView()
        kept.append(contentsOf: reason.unicodeScalars.prefix(limit))
        return String(kept) + " … [reason truncated]"
    }

    /// The pending lock's incident. A lock an older build saved without one gets a new one, saved before it is
    /// reported, so a retry reports the same incident and two such locks never share one.
    /// An incident read from disk is first made durable: a rename can be visible before its directory sync, so one
    /// a power loss could still roll back is never reported. If that sync fails the lock stays pending.
    func storageLockIncidentForReport() throws -> UUID {
        if let incident = journal.storageLockIncident {
            if incident != durableIncident {
                try syncJournalDirectory()
                durableIncident = incident
            }
            return incident
        }
        var next = journal
        let incident = UUID()
        next.storageLockIncident = incident
        try commit(next)
        return incident
    }

    /// Only after a coordinator recorded the lock durably.
    func clearStorageLock() throws {
        guard journal.storageLockIsPending else { return }
        var next = journal
        next.storageLockPending = nil
        next.storageLockIncident = nil
        try commit(next)
    }

    /// Clears the batch gate. Requires a nonzero request ID that the same reassembled reply echoed with OFF.
    func clearGate(peripheral: UUID, requestID: UInt32, fresh: Bool) throws {
        guard var record = journal.active, record.batchMayBeActive else { throw JournalError.gateNotPending }
        guard requestID != 0 else { throw JournalError.uncorrelated }
        guard record.peripheral == peripheral else { throw JournalError.wrongRecorder }
        record.batchMayBeActive = false
        var next = journal
        next.active = record
        next.events.append(.init(action: fresh ? .correlatedFreshStatus : .correlatedStopStatus, sync: record.id,
                                 peripheral: peripheral, requestID: requestID, date: now()))
        try commit(next)
    }

    /// Moves a stopped sync into history. A record with a possibly active batch cannot complete.
    func complete(_ outcome: SyncOutcome, covered: [UInt32] = []) throws {
        guard let record = journal.active, record.id == outcome.id else { throw JournalError.wrongSync }
        guard !record.batchMayBeActive else { throw JournalError.gateNotPending }
        var next = journal
        next.active = nil
        next.history.append(outcome)
        if !covered.isEmpty, let saved = next.outstanding {
            next.outstanding = saved.compactMap { old in
                guard old.peripheral == outcome.peripheral, old.window.session == outcome.window?.session else { return old }
                var updated = old
                updated.gaps = old.window.clip(old.gaps).flatMap { $0.removing(covered) }
                return updated.gaps.isEmpty ? nil : updated
            }
        }
        if let window = outcome.window, let device = outcome.peripheral, let gaps = outcome.missingRanges, !gaps.isEmpty {
            next.outstanding = (next.outstanding ?? []) + [.init(id: outcome.id, peripheral: device, window: window, gaps: gaps)]
        }
        next.events.append(.init(action: outcome.result == .interrupted ? .interruptedAfterStop : .completed,
                                 sync: outcome.id, peripheral: outcome.peripheral, detail: outcome.result.rawValue, date: now()))
        try commit(next)
    }

    func reconcile(_ original: OutstandingWindow, remaining: [PageGap]) throws {
        guard var windows = journal.outstanding, let i = windows.firstIndex(of: original) else { return }
        var next = journal
        if let h = next.history.firstIndex(where: { $0.id == original.id && $0.needsCoverageReconciliation == true }) {
            next.history[h].missingRanges = remaining
            next.history[h].missing = remaining.reduce(0) { $0 + $1.count }
            next.history[h].received = original.window.count - next.history[h].missing
            next.history[h].needsCoverageReconciliation = false
        }
        if remaining.isEmpty { windows.remove(at: i) } else { windows[i].gaps = remaining }
        next.outstanding = windows
        try commit(next)
    }

    private func commit(_ next: SyncJournal) throws {
        var trimmed = next
        if trimmed.history.count > SyncJournal.historyLimit {
            trimmed.history.removeFirst(trimmed.history.count - SyncJournal.historyLimit)
        }
        if trimmed.events.count > SyncJournal.eventLimit {
            trimmed.events.removeFirst(trimmed.events.count - SyncJournal.eventLimit)
        }
        uncertain = true
        try Self.prepare(directory, policy: policy)
        // Until-first-unlock so a locked phone can still record a stop during a background sync.
        try policy.writeSyncMetadata(JSONEncoder.keeper.encode(trimmed), to: file)
        #if SWIFT_PACKAGE
        try directorySyncFault?()
        #endif
        journal = trimmed
        uncertain = false
        durableIncident = trimmed.storageLockIncident
        #if SWIFT_PACKAGE
        afterCommit?(trimmed)
        #endif
    }

    /// The lock incident this process saved with a completed directory sync.
    private var durableIncident: UUID?

    private func syncJournalDirectory() throws {
        #if SWIFT_PACKAGE
        try directorySyncFault?()
        #endif
        try DurableReplacement.syncDirectory(directory)
    }

    #if SWIFT_PACKAGE
    /// Tests only: runs after every durable journal write, where a process death leaves exactly what is on disk.
    var afterCommit: ((SyncJournal) -> Void)?
    /// Tests only: a directory sync that fails after the journal's rename has landed.
    var directorySyncFault: (() throws -> Void)?
    #endif

    static func prepare(_ path: URL, policy: any KeeperFilePolicy) throws {
        try ensureDirectory(path)
        try policy.excludeFromBackup(path)
    }

    private static func ensureDirectory(_ path: URL) throws {
        if !FileManager.default.fileExists(atPath: path.path) {
            let parent = path.deletingLastPathComponent()
            try ensureDirectory(parent)
            do { try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false) }
            catch let error as CocoaError where error.code == .fileWriteFileExists {
                guard try path.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { throw error }
            }
            try DurableReplacement.syncDirectory(parent)
        }
    }
}

extension JSONEncoder {
    static var keeper: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

extension JSONDecoder {
    static var keeper: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

/// A status reply Keeper refused before or after a batch, described by structure only.
struct StatusRejectionEvent: Codable, Equatable {
    enum Phase: String, Codable {
        /// The reply to the status request sent before a batch.
        case preflight
        /// The reply to the status request sent after STOP at the end of a batch.
        case stopConfirmation
        /// The reply after STOP on a reconnection that cleans up an interrupted batch.
        case cleanupStop
        /// The reply to a status request on a fresh connection that checks downloads are off.
        case freshStatus
    }
    let date: Date
    let phase: Phase
    /// The request ID Keeper sent and expected echoed, when one was outstanding.
    let requestID: UInt32?
    /// `BatchStopDiagnosis.code`, or "noOutstandingRequest" / "storageUnreadable".
    let code: String
    let diagnosis: String
    let payload: StatusPayloadDump

    var label: String { "\(phase.rawValue)" + (requestID.map { " · request \($0)" } ?? "") + " · \(diagnosis)" }
}

/// A storage-freeing notice Keeper recorded instead of presenting, because freeing is not in use.
struct StorageFreeingQuietNotice: Codable, Equatable {
    let first: Date
    var last: Date
    var repeats: Int
    let detail: String
}

/// A Bluetooth disconnect, connection failure or sync stall recorded for troubleshooting.
struct BluetoothDiagnosticEvent: Codable, Equatable {
    let date: Date
    let phase: String
    let received: Int?
    let total: Int?
    let detail: String
}

struct KeeperDiagnostics: Codable, Equatable {
    var version = 1
    var statusRejections: [StatusRejectionEvent] = []
    var storageFreeing: [StorageFreeingQuietNotice] = []
    var bluetoothEvents: [BluetoothDiagnosticEvent]?

    static let limit = 20
}

/// Library/Application Support/Pendant Keeper/Diagnostics/status-diagnostics.json, in its own folder beside the sync
/// journal, written the same durable way and excluded from backup. Holds at most `KeeperDiagnostics.limit` entries
/// of each kind. It records field numbers, wire types, varint values and lengths, never payload bytes. Diagnostics
/// never block a sync: a failed read starts empty and a failed write keeps the entry in memory.
///
/// Entries update `diagnostics` at once, on the main actor. Encoding and the durable write run on `work`, never on
/// the main actor, so recording a refused reply cannot delay the radio handling that follows it, such as a STOP.
/// Entries recorded before a queued write starts are coalesced into that one write. No background time is held for
/// it: a write still queued when iOS suspends Keeper may be lost, and the file, replaced atomically, keeps its
/// earlier contents.
///
/// The folder keeps the writer's `.pending-*` temporaries out of the support directory that the journal's backup
/// policy enumerates, and preparing it only flags the folder itself: the writer never runs that policy's scan of the
/// support directory or the archive. The folder must be a real directory, never a symbolic link; otherwise nothing is
/// read or written and `problem` says so. A file left at the earlier location, beside the journal, is read only
/// while the new file is missing or undecodable, and is never deleted: diagnostics are best effort.
@MainActor
final class KeeperDiagnosticsStore {
    let directory: URL
    let policy: any KeeperFilePolicy
    private let now: () -> Date
    private let work: any ArchiveWork
    private let pending = PendingDiagnosticsWrite()
    private(set) var diagnostics = KeeperDiagnostics()
    private(set) var problem: String? {
        didSet { if problem != oldValue { onProblemChange?(problem) } }
    }
    /// Called on the main actor whenever `problem` changes, including when a background write completes.
    var onProblemChange: ((String?) -> Void)?
    private var loaded = false
    /// Why the saved files were not read, such as a Diagnostics folder that is not a real directory.
    private var loadProblem: String?
    static let folderProblem = "Diagnostics are not saved: the Diagnostics folder is not a plain directory."

    var folder: URL { directory.appending(path: "Diagnostics") }
    var file: URL { folder.appending(path: "status-diagnostics.json") }
    /// Where builds before the Diagnostics folder kept the file.
    var legacyFile: URL { directory.appending(path: "status-diagnostics.json") }

    init(directory: URL, policy: any KeeperFilePolicy, now: @escaping () -> Date = Date.init,
         work: any ArchiveWork = SerialArchiveWork(label: "PendantKeeper.diagnostics", qos: .utility)) {
        self.directory = directory
        self.policy = policy
        self.now = now
        self.work = work
    }

    /// Reads the saved entries and appends any recorded before the read, keeping the newest
    /// `KeeperDiagnostics.limit` of each kind. A valid file in the Diagnostics folder is authoritative. Only when it
    /// is missing or undecodable is the legacy file beside the journal read; the first write then carries its
    /// entries into the new file. The legacy file is never deleted. A file that cannot be read yet (before first
    /// unlock) is retried on the next entry, and nothing is written until it has been read. A Diagnostics folder
    /// that is not a real directory is reported at once and nothing is read or written.
    func load() {
        guard !loaded else { return }
        do { try Self.checkFolder(folder) } catch {
            refuseLoad((error as? CoreError) == .unsafePath ? Self.folderProblem : Self.readProblem(error))
            return
        }
        var saved = KeeperDiagnostics()
        for candidate in [file, legacyFile] {
            let bytes: Data
            do { bytes = try Data(contentsOf: candidate) }
            catch let error where KeeperArchiveBackupPolicy.isNotFound(error) { continue }
            catch { refuseLoad(Self.readProblem(error)); return }
            if let decoded = try? JSONDecoder.keeper.decode(KeeperDiagnostics.self, from: bytes), decoded.version == 1 {
                saved = decoded
                break
            }
        }
        loaded = true
        loadProblem = nil
        saved.statusRejections += diagnostics.statusRejections
        saved.storageFreeing += diagnostics.storageFreeing
        let mergedBluetooth = (saved.bluetoothEvents ?? []) + (diagnostics.bluetoothEvents ?? [])
        saved.bluetoothEvents = mergedBluetooth.isEmpty ? nil : mergedBluetooth
        diagnostics = Self.bounded(saved)
    }

    /// Not loaded: published at once, and kept until a write succeeds.
    private func refuseLoad(_ text: String) {
        loadProblem = text
        problem = text
    }

    static func readProblem(_ error: Error) -> String {
        "Diagnostics could not be read: \(error.localizedDescription). New entries are kept in memory until it can be read."
    }

    /// Throws unless the Diagnostics folder is absent or a real directory. The lookup never follows a final symbolic
    /// link, so a folder replaced by a link is refused before any read, flag change or write.
    nonisolated static func checkFolder(_ folder: URL) throws {
        let attributes: [FileAttributeKey: Any]
        do { attributes = try FileManager.default.attributesOfItem(atPath: folder.path) }
        catch let error where KeeperArchiveBackupPolicy.isNotFound(error) { return }
        guard attributes[.type] as? FileAttributeType == .typeDirectory else { throw CoreError.unsafePath }
    }

    func recordStatusRejection(phase: StatusRejectionEvent.Phase, requestID: UInt32?, code: String, diagnosis: String, payload: Data) {
        recordStatusRejection(phase: phase, requestID: requestID, code: code, diagnosis: diagnosis, dump: StatusPayloadDump(payload: payload))
    }

    /// Records a refusal with an already structural dump, such as `StatusPayloadDump(fragment:)`.
    func recordStatusRejection(phase: StatusRejectionEvent.Phase, requestID: UInt32?, code: String, diagnosis: String,
                               dump: StatusPayloadDump) {
        var next = current()
        next.statusRejections.append(StatusRejectionEvent(date: now(), phase: phase, requestID: requestID, code: code,
                                                          diagnosis: diagnosis, payload: dump))
        commit(next)
    }

    /// Repeats of the latest notice update it in place, so a notice restored at every launch keeps one entry.
    /// The repeat count saturates at `Int.max`.
    func recordQuietStorageFreeing(_ detail: String) {
        var next = current()
        let date = now()
        if let last = next.storageFreeing.indices.last, next.storageFreeing[last].detail == detail {
            next.storageFreeing[last].last = date
            let (sum, overflow) = next.storageFreeing[last].repeats.addingReportingOverflow(1)
            next.storageFreeing[last].repeats = overflow ? Int.max : sum
        } else {
            next.storageFreeing.append(StorageFreeingQuietNotice(first: date, last: date, repeats: 1, detail: detail))
        }
        commit(next)
    }

    func recordBluetoothEvent(phase: String, received: Int?, total: Int?, detail: String) {
        var next = current()
        var events = next.bluetoothEvents ?? []
        events.append(BluetoothDiagnosticEvent(date: now(), phase: phase, received: received, total: total, detail: detail))
        next.bluetoothEvents = events
        commit(next)
    }

    private func current() -> KeeperDiagnostics {
        if !loaded { load() }
        return diagnostics
    }

    static func bounded(_ next: KeeperDiagnostics) -> KeeperDiagnostics {
        var trimmed = next
        if trimmed.statusRejections.count > KeeperDiagnostics.limit {
            trimmed.statusRejections.removeFirst(trimmed.statusRejections.count - KeeperDiagnostics.limit)
        }
        if trimmed.storageFreeing.count > KeeperDiagnostics.limit {
            trimmed.storageFreeing.removeFirst(trimmed.storageFreeing.count - KeeperDiagnostics.limit)
        }
        if var events = trimmed.bluetoothEvents, events.count > KeeperDiagnostics.limit {
            events.removeFirst(events.count - KeeperDiagnostics.limit)
            trimmed.bluetoothEvents = events
        }
        return trimmed
    }

    private func commit(_ next: KeeperDiagnostics) {
        let trimmed = Self.bounded(next)
        diagnostics = trimmed
        guard loaded else { problem = loadProblem; return }
        // Only the first entry since the last write started queues one; later ones replace its snapshot.
        guard pending.offer(trimmed) else { return }
        let pending = pending, folder = folder, policy = policy, file = file
        work.submit({ () throws -> Bool in
            guard let snapshot = pending.take() else { return false }
            let bytes = try JSONEncoder.keeper.encode(snapshot)
            // A real directory before any flag change and again before the write; never a symbolic link.
            try Self.checkFolder(folder)
            // Flags only the Diagnostics folder; never the support directory's scan.
            try SyncJournalStore.prepare(folder, policy: policy)
            try Self.checkFolder(folder)
            try policy.writeSyncMetadata(bytes, to: file)
            return true
        }) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(true): self.problem = nil
            case .success(false): break
            case let .failure(error as CoreError) where error == .unsafePath: self.problem = Self.folderProblem
            case let .failure(error): self.problem = "Diagnostics could not be saved: \(error.localizedDescription)"
            }
        }
    }
}

/// The newest diagnostics snapshot waiting for the background write. Shared between the main actor, which offers
/// snapshots, and the write queue, which takes the latest one when the write starts.
private final class PendingDiagnosticsWrite: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: KeeperDiagnostics?

    /// Stores the snapshot. Returns true when no write was waiting, so the caller must queue one.
    func offer(_ snapshot: KeeperDiagnostics) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let queue = latest == nil
        latest = snapshot
        return queue
    }

    func take() -> KeeperDiagnostics? {
        lock.lock()
        defer { lock.unlock() }
        let snapshot = latest
        latest = nil
        return snapshot
    }
}
