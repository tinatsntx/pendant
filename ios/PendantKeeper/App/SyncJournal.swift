import Foundation
import PendantCore

/// The page range a correlated status reply reported before a batch was requested.
struct SyncWindow: Codable, Equatable {
    let oldest: UInt32
    let newest: UInt32
    let session: UInt32
    let freePages: UInt64
    let totalPages: UInt64

    var count: Int { Int(newest) - Int(oldest) + 1 }
    func contains(_ index: UInt32) -> Bool { index >= oldest && index <= newest }
}

struct RememberedPendant: Codable, Equatable {
    let id: UUID
    var name: String
}

/// Written durably before the batch request and cleared only by a correlated OFF reply.
struct SyncRecord: Codable, Equatable {
    let id: UUID
    /// Nil only when an unreadable journal was replaced. Cleanup then needs a chosen Pendant.
    var peripheral: UUID?
    let window: SyncWindow?
    let started: Date
    var batchMayBeActive: Bool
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
    var missing = 0
    var note = ""
}

struct JournalEvent: Codable, Equatable {
    enum Action: String, Codable {
        case rememberedPendant, batchRequested, correlatedStopStatus, correlatedFreshStatus
        case completed, interruptedAfterStop, unreadableJournalPreserved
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

    static let historyLimit = 200
    static let eventLimit = 2_000
}

enum JournalError: Error, Equatable {
    case batchAlreadyActive, gateNotPending, wrongRecorder, uncorrelated, wrongSync
}

/// The private journal at Library/Application Support/Pendant Keeper/sync-journal.json.
/// Every transition is a synced temporary file renamed into place, then a directory sync.
final class SyncJournalStore {
    let directory: URL
    private let now: () -> Date
    private(set) var journal = SyncJournal()

    var file: URL { directory.appending(path: "sync-journal.json") }

    init(directory: URL, now: @escaping () -> Date = Date.init) {
        self.directory = directory
        self.now = now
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
            return journal
        }
        if let decoded = try? JSONDecoder.keeper.decode(SyncJournal.self, from: bytes) {
            journal = decoded
            return journal
        }
        let copy = directory.appending(path: "sync-journal-unreadable-\(UUID().uuidString).json")
        try DurableReplacement.write(bytes, to: copy, protection: .completeFileProtectionUntilFirstUserAuthentication)
        var replacement = SyncJournal()
        let record = SyncRecord(id: UUID(), peripheral: nil, window: nil, started: now(), batchMayBeActive: true)
        replacement.active = record
        replacement.events.append(.init(action: .unreadableJournalPreserved, sync: record.id, peripheral: nil,
                                        detail: copy.lastPathComponent, date: now()))
        try commit(replacement)
        return journal
    }

    func remember(_ pendant: RememberedPendant) throws {
        var next = journal
        next.pendant = pendant
        next.events.append(.init(action: .rememberedPendant, sync: nil, peripheral: pendant.id, date: now()))
        try commit(next)
    }

    /// Persists the window before the batch request is written.
    func begin(_ record: SyncRecord) throws {
        guard journal.active == nil, record.batchMayBeActive, record.peripheral != nil, record.window != nil else {
            throw JournalError.batchAlreadyActive
        }
        var next = journal
        next.active = record
        next.events.append(.init(action: .batchRequested, sync: record.id, peripheral: record.peripheral,
                                 detail: record.window.map { "\($0.oldest)-\($0.newest)" }, date: now()))
        try commit(next)
    }

    /// Clears the batch gate. Requires a nonzero request ID that the same reassembled reply echoed with OFF.
    func clearGate(peripheral: UUID, requestID: UInt32, fresh: Bool) throws {
        guard var record = journal.active, record.batchMayBeActive else { throw JournalError.gateNotPending }
        guard requestID != 0 else { throw JournalError.uncorrelated }
        guard record.peripheral == nil || record.peripheral == peripheral else { throw JournalError.wrongRecorder }
        record.peripheral = peripheral
        record.batchMayBeActive = false
        var next = journal
        next.active = record
        next.events.append(.init(action: fresh ? .correlatedFreshStatus : .correlatedStopStatus, sync: record.id,
                                 peripheral: peripheral, requestID: requestID, date: now()))
        try commit(next)
    }

    /// Moves a stopped sync into history. A record with a possibly active batch cannot complete.
    func complete(_ outcome: SyncOutcome) throws {
        guard let record = journal.active, record.id == outcome.id else { throw JournalError.wrongSync }
        guard !record.batchMayBeActive else { throw JournalError.gateNotPending }
        var next = journal
        next.active = nil
        next.history.append(outcome)
        next.events.append(.init(action: outcome.result == .interrupted ? .interruptedAfterStop : .completed,
                                 sync: outcome.id, peripheral: outcome.peripheral, detail: outcome.result.rawValue, date: now()))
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
        try Self.prepare(directory)
        // Until-first-unlock so a locked phone can still record a stop during a background sync.
        try DurableReplacement.write(JSONEncoder.keeper.encode(trimmed), to: file,
                                     protection: .completeFileProtectionUntilFirstUserAuthentication)
        journal = trimmed
    }

    static func prepare(_ directory: URL) throws {
        var path = directory
        if !FileManager.default.fileExists(atPath: path.path) {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
            try DurableReplacement.syncDirectory(path.deletingLastPathComponent())
        }
        // Owner decision pending (plan section 9): keep recordings out of iPhone backups by default.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try path.setResourceValues(values)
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
