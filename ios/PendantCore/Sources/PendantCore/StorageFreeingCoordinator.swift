import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Own exactly one coordinator per archive. The transport callbacks execute on the
/// same actor as the BLE delegate. Only the read/observe phases can suspend.
@_spi(KeeperStorageFreeing)
@MainActor
public final class StorageFreeingCoordinator {
    public typealias ReadStatus = @MainActor () async throws -> StorageFreeingStatus
    public typealias ObserveBatch = @MainActor (StorageFreeingStatus) async throws -> StorageFreeingBatch
    public typealias Write = @MainActor (AckBoundary.Token, StorageFreeingStatus) throws -> Void
    /// The caller's last refusal before a durable step. `perform` calls `eligible` with the fresh pre-write status
    /// before it saves any intent; `settle` calls `confirm` with the post-write status immediately before it records
    /// a confirmed write or a passed trial. Each runs in the same synchronous step as what it guards: nothing can
    /// arrive between the check and the commit. A refusal before the intent leaves nothing pending.
    public typealias Eligible = @MainActor (StorageFreeingStatus) throws -> Void

    public struct Plan {
        public let upTo: UInt32
        public let trial: Bool
        fileprivate let id: UUID
        fileprivate let status: StorageFreeingStatus
        fileprivate let hashes: [UInt32: String]
    }

    struct Intent: Codable, Equatable {
        let id: UUID
        let scope: PageScope
        let connection: UUID
        let statusRequestID: UInt32
        let time: Date
        let oldest: UInt32
        let newest: UInt32
        let upTo: UInt32
        let free: UInt64
        let total: UInt64
        let trial: Bool
        let suffix: [UInt32: String]
    }

    struct State: Codable {
        var qualified: PageScope?
        var ownerEnabled = true
        var pending: Intent?
        var confirmedThrough: [PageScope: UInt32] = [:]
        var inhibitedAttempt: UUID?
        var observingTrial: UUID?
        var message: String?
    }

    struct Outcome: Codable {
        let intent: Intent
        let confirmed: Bool
        let detail: String
        let time: Date
    }

    // Digest covers the exact bytes decoded. A damaged setting or intent fails closed.
    struct Record: Codable {
        let bytes: Data
        let digest: String
        init<T: Encodable>(_ value: T) throws {
            bytes = try JSONEncoder().encode(value)
            digest = SHA256.hex(bytes)
        }
        func read<T: Decodable>(_ type: T.Type) throws -> T {
            guard SHA256.hex(bytes) == digest else { throw StorageFreeingError.damagedJournal }
            return try JSONDecoder().decode(type, from: bytes)
        }
    }

    private let archive: Archive
    private let policy: PhoneStoragePolicy
    private let decode: (FlashPage) -> Bool
    private let prepareBackup: () throws -> Void
    private let notify: (String) -> Void
    private let directory: URL
    private let writer: ArchiveWriterLock
    private let date: () -> Date
    private let uptime: () -> TimeInterval
    private let local = LocalFiles(protection: .completeUnlessOpen)
    private var state: State
    private var offered: UUID?
    private var busy = false
    private var journalFault = false
    private var armed = false
    private static let armBytes = Data("owner-trial-v1".utf8)
    private nonisolated static let permitName = "owner-trial.permit"
    private var armFile: URL { directory.appending(path: Self.permitName) }

    // A normal recording-session change starts a new ledger scope. Qualification
    // belongs to this recorder and sequence epoch. Each individual write still
    // requires an exact session match from capture through confirmation.
    public func qualifiedDevice(in epoch: String) -> String? {
        guard !journalFault, armed, let scope = state.qualified, scope.epoch == epoch else { return nil }
        return scope.device
    }

    public func qualified(for scope: PageScope) -> Bool {
        qualifiedDevice(in: scope.epoch) == scope.device
    }

    public var ownerWantsAutomatic: Bool { state.ownerEnabled }
    public func automaticEnabled(for scope: PageScope) -> Bool {
        qualified(for: scope) && state.ownerEnabled && state.pending == nil
    }
    public var pendingScope: PageScope? { state.pending?.scope }
    public var needsReconciliation: Bool { state.pending != nil }
    /// The recorder confirmed at least one earlier storage-free request. Presentation only.
    public var hasConfirmedFrees: Bool { !state.confirmedThrough.isEmpty }
    public var notice: String? { state.message }
    /// A state save failed in this instance, so its memory may not match what is on disk. It refuses every check and
    /// write until a fresh launch opens the coordinator again, as on `main`.
    public var faulted: Bool { journalFault }

    public convenience init(archive: Archive, policy: PhoneStoragePolicy = .init(),
                            verifyAudio: @escaping (FlashPage) -> Bool, prepareBackup: @escaping () throws -> Void,
                            notify: @escaping (String) -> Void) throws {
        try self.init(archive: archive, policy: policy, verifyAudio: verifyAudio, prepareBackup: prepareBackup,
                      notify: notify, date: Date.init, uptime: PhoneAge.bootElapsed)
    }

    init(archive: Archive, policy: PhoneStoragePolicy, verifyAudio: @escaping (FlashPage) -> Bool,
         prepareBackup: @escaping () throws -> Void, notify: @escaping (String) -> Void,
         date: @escaping () -> Date, uptime: @escaping () -> TimeInterval) throws {
        self.archive = archive
        self.policy = policy
        self.decode = verifyAudio
        self.prepareBackup = prepareBackup
        self.notify = notify
        self.date = date
        self.uptime = uptime
        directory = archive.root.appending(path: "storage-freeing")
        try LocalFiles.checkPath(directory)
        try LocalFiles.directory(directory)
        writer = try ArchiveWriterLock(directory.appending(path: ".lock"))
        let path = directory.appending(path: "state.json")
        state = try LocalFiles.exists(path)
            ? JSONDecoder().decode(Record.self, from: local.read(path)).read(State.self) : State()
        armed = try LocalFiles.exists(armFile) && local.read(armFile) == Self.armBytes
        if !armed, state.qualified != nil {
            state.qualified = nil
            state.message = "Storage freeing is locked. Run the first storage-free trial again."
        }
    }

    /// Unlinking the previously synced permit needs no new data blocks. Even if
    /// replacing state.json fails, an older enabled setting cannot revive a write.
    private func revokePermit() throws {
        armed = false
        try Self.removePermit(in: directory)
    }

    /// Fails closed for a caller that has an anomaly but no coordinator yet: unlinks the owner permit, so the next
    /// coordinator opens unarmed and needs a new trial. It writes no review record; that evidence still needs a
    /// coordinator. Nothing to do when storage freeing was never set up in this archive.
    public nonisolated static func revokePermit(of archive: Archive) throws {
        try revokePermit(in: archive.root)
    }

    /// The same, from the archive's root directory, so a caller can fail closed before the archive has opened (a cold
    /// launch). A regular file is unlinked; any other entry under the permit's name is renamed aside, never deleted.
    public nonisolated static func revokePermit(in archiveRoot: URL) throws {
        let directory = archiveRoot.appending(path: "storage-freeing")
        try LocalFiles.checkPath(directory)
        guard try LocalFiles.exists(directory) else { return }
        try removePermit(in: directory)
    }

    private nonisolated static func removePermit(in directory: URL) throws {
        let permit = directory.appending(path: permitName)
        try LocalFiles.checkPath(directory)
        // One `lstat`: it does not follow a final symbolic link, and an entry already gone is the outcome wanted.
        var info = stat()
        if lstat(permit.path, &info) == 0 {
            if info.st_mode & S_IFMT == S_IFREG {
                // `unlink` removes only that one name: a directory swapped in after the check fails instead of being
                // removed recursively, and a symlink is removed itself, never its target.
                guard unlink(permit.path) == 0 || errno == ENOENT else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
            } else {
                // Not a permit this app wrote (a directory, a symbolic link or anything else): set aside under a
                // name no reader uses, in the same directory, so nothing in it is deleted and the name is free.
                let aside = directory.appending(path: "\(permitName).quarantine-\(UUID().uuidString)")
                guard rename(permit.path, aside.path) == 0 || errno == ENOENT else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
            }
        } else if errno != ENOENT {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        try LocalFiles.syncDirectory(directory)
    }

    /// State, permit, outcome and review writes share anonymous temporaries. Keep
    /// committed intents for reconciliation and require a new trial to re-arm.
    nonisolated static func recoverInterruptedWrite(_ item: URL) throws {
        try LocalFiles.checkPath(item)
        let directory = item.deletingLastPathComponent()
        let writer = try ArchiveWriterLock(directory.appending(path: ".lock"))
        try withExtendedLifetime(writer) {
            try removePermit(in: directory)
            try FileManager.default.removeItem(at: item)
            try LocalFiles.syncDirectory(directory)
        }
    }

    private func save(_ next: State) throws {
        do {
            let path = directory.appending(path: "state.json")
            try LocalFiles.checkPath(path)
            try DurableReplacement.write(JSONEncoder().encode(Record(next)), to: path, protection: .completeFileProtection)
            state = next
        } catch {
            journalFault = true
            offered = nil
            notify("Storage freeing locked. Its journal could not be saved.")
            try revokePermit()
            throw error
        }
    }

    /// Call on an unsolicited page, session discontinuity or malformed notification
    /// on the reserved connection. Keep the reason after a restart.
    public func reportAnomaly(_ reason: String) throws {
        try lockForReview(StorageFreeingObservation(detail: reason))
    }

    /// The same for one durable incident that a caller may report again (a retry after its own journal write failed):
    /// its review record is named by the incident, and a repeat report of an incident already recorded writes nothing.
    /// Only while the lock is in force on disk: no state save has failed, no permit is on disk (the in-memory flag
    /// alone is not enough, as a failed removal clears it), nothing is qualified, and any pending trial is inhibited.
    /// Otherwise the lock is applied again in full.
    public func reportAnomaly(_ reason: String, incident: UUID) throws {
        let review = directory.appending(path: "review-\(incident.uuidString).json")
        if !journalFault, !armed, try !LocalFiles.exists(armFile), state.qualified == nil,
           state.pending == nil || state.inhibitedAttempt == state.pending?.id, case .valid(let record) = try receiptEntry(review) {
            offered = nil
            try syncReceipt(record)
            return
        }
        try lockForReview(StorageFreeingObservation(detail: reason), review: review)
    }

    private struct StorageFreeingObservation: Error, CustomStringConvertible {
        let detail: String
        var description: String { detail }
    }

    public func setAutomatic(_ enabled: Bool, for device: String?, epoch: String) throws {
        offered = nil
        if enabled {
            guard let device, qualifiedDevice(in: epoch) == device, state.pending == nil else {
                throw StorageFreeingError.needsTrial
            }
            try prepareBackup()
            try archive.verifyPhoneCopiesForEnabling(confirmedThrough: state.confirmedThrough)
        }
        var next = state
        next.ownerEnabled = enabled
        try save(next)
    }

    /// Pass the complete unfiltered batch from a successful sync. Calling this
    /// while locked still establishes on-phone verification ages for the first trial.
    public func planAfterSync(_ batch: StorageFreeingBatch, supervisedTrial trial: Bool = false) async throws -> Plan? {
        guard !busy, !journalFault, state.pending == nil else { throw StorageFreeingError.busy }
        let ticket = UUID()
        offered = ticket
        busy = true
        defer { busy = false }
        do {
            guard !batch.rejected, let status = batch.stopped else { throw StorageFreeingError.unexpectedBatch }
            if let prior = state.confirmedThrough[status.scope],
               status.state.oldest <= prior || batch.hashes.keys.contains(where: { $0 <= prior }) {
                throw StorageFreeingError.priorBoundary(prior)
            }
            try prepareBackup()
            let window = status.state
            guard UInt64(batch.hashes.count) == UInt64(window.newest - window.oldest) + 1 else {
                throw StorageFreeingError.unexpectedBatch
            }
            var firstYoung: UInt32?
            var cursor = window.oldest
            while true {
                // Preserve a responsive kill switch during archive migration and long downloads.
                await Task.yield()
                try Task.checkCancellation()
                guard offered == ticket else { throw CancellationError() }
                let end = cursor + min(3, window.newest - cursor)
                let young = try archive.verifyPhoneSlice(cursor...end, status: status, hashes: batch.hashes,
                                                         policy: policy, date: date, uptime: uptime, decode: decode)
                firstYoung = firstYoung ?? young
                if end == window.newest { break }
                cursor = end + 1
            }
            guard firstYoung != window.oldest, window.newest - window.oldest >= policy.margin,
                  trial || automaticEnabled(for: status.scope) else { return nil }
            let matureThrough = firstYoung.map { $0 - 1 } ?? window.newest
            let through = min(matureThrough, window.newest - policy.margin, window.oldest + (trial ? 31 : 127))
            let plan = Plan(upTo: through, trial: trial, id: ticket, status: status, hashes: batch.hashes)
            offered = plan.id
            return plan
        } catch is CancellationError {
            offered = nil
            throw CancellationError()
        } catch {
            try lockForReview(error)
            throw error
        }
    }

    private func lockForReview(_ error: Error, review: URL? = nil) throws {
        offered = nil
        try revokePermit()
        var next = state
        next.qualified = nil
        next.inhibitedAttempt = state.pending?.id
        next.message = "Storage freeing locked. Run the first storage-free trial again. \(Self.bounded(String(describing: error)))"
        try save(next)
        if let detail = next.message {
            notify(detail)
            try writeReview(JSONEncoder().encode(detail), to: review ?? directory.appending(path: "review-\(UUID().uuidString).json"))
        }
    }

    /// A review record. Any other entry under its name (a directory, a FIFO, a symbolic link, dangling or not, or a
    /// regular file whose bytes were read and are not a valid record, such as one truncated by a crash or one larger
    /// than any record) is set aside first, keeping its contents. A valid record already there is this incident's from
    /// an earlier attempt: it is kept and acknowledged once durable, after this attempt's revoke and save succeeded. A
    /// record that cannot be read is never replaced: the error is thrown. The record is published here rather than
    /// through the shared `writeOnce`, which reads an existing file by path: an entry that appears under its name meanwhile
    /// is checked again, never opened by a blocking read. Recording bytes keep `writeOnce` unchanged.
    private func writeReview(_ bytes: Data, to review: URL) throws {
        // Fail closed: a record its own check would refuse is never published.
        guard bytes.count <= Self.receiptLimit else { throw CoreError.limit }
        for _ in 0..<2 {
            switch try receiptEntry(review) {
            case .valid(let record):
                try syncReceipt(record)
                return
            case .invalid: try Self.setAside(review, in: directory)
            case .absent: break
            }
            if try publishReceipt(bytes, to: review) { return }
        }
        throw CoreError.conflict
    }

    /// Creates the record exclusively, without following a link, then syncs it and its directory. False when an entry
    /// appeared under its name first; that entry is never opened here.
    private func publishReceipt(_ bytes: Data, to review: URL) throws -> Bool {
        beforeReceiptPublish?(review)
        let handle: FileHandle
        do { handle = try local.create(review) }
        catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(EEXIST) { return false }
        defer { try? handle.close() }
        try handle.write(contentsOf: bytes)
        try LocalFiles.sync(handle)
        try handle.close()
        try LocalFiles.syncDirectory(directory)
        return true
    }

    /// Tests only: runs just before a review record is created, where another entry can appear under its name.
    var beforeReceiptPublish: ((URL) -> Void)?

    private enum ReceiptEntry { case absent, valid(FileHandle), invalid }

    /// Far above any record, which holds one short notice.
    private nonisolated static let receiptLimit = 64 * 1024

    /// A lock's detail is kept to this many Unicode scalars, so its encoded record (at most 6 bytes a scalar, for an
    /// escaped control character) stays well within `receiptLimit`.
    private static let detailLimit = 4096

    private static func bounded(_ detail: String) -> String {
        guard detail.unicodeScalars.count > detailLimit else { return detail }
        var kept = String.UnicodeScalarView()
        kept.append(contentsOf: detail.unicodeScalars.prefix(detailLimit))
        return String(kept) + " … [detail truncated]"
    }

    /// What is under a review record's name. Only a regular file is read, without blocking or following a link, and at
    /// most `receiptLimit` bytes of it; a valid record keeps the descriptor it was read through. A read error is
    /// thrown, so an unreadable record is never taken for an invalid one.
    private func receiptEntry(_ review: URL) throws -> ReceiptEntry {
        try LocalFiles.checkPath(directory)
        var info = stat()
        guard lstat(review.path, &info) == 0 else {
            guard errno == ENOENT else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            return .absent
        }
        // A file larger than any record is set aside by its size alone, unopened, so an unreadable one cannot block.
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size <= Self.receiptLimit,
              case let (record, read)? = try Self.openRegularFile(review), let bytes = read,
              let recorded = try? JSONDecoder().decode(String.self, from: bytes), !recorded.isEmpty else { return .invalid }
        return .valid(record)
    }

    /// The file's descriptor and its bytes (nil when it is larger than `receiptLimit`), or nil when the entry is no
    /// longer a regular file.
    private nonisolated static func openRegularFile(_ url: URL) throws -> (FileHandle, Data?)? {
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ELOOP { return nil }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        guard info.st_mode & S_IFMT == S_IFREG else { return nil }
        guard info.st_size <= receiptLimit else { return (handle, nil) }
        let bytes = try handle.read(upToCount: receiptLimit + 1) ?? Data()
        return (handle, bytes.count > receiptLimit ? nil : bytes)
    }

    /// The earlier writer may have failed before syncing the record or its directory. The record is synced through the
    /// descriptor it was validated through, never reopened by path.
    private func syncReceipt(_ record: FileHandle) throws {
        try LocalFiles.sync(record)
        try LocalFiles.syncDirectory(directory)
    }

    /// Renames any entry aside in the same directory, keeping its contents, and syncs the directory. No entry is left
    /// as it is.
    private nonisolated static func setAside(_ entry: URL, in directory: URL) throws {
        try LocalFiles.checkPath(directory)
        var info = stat()
        if lstat(entry.path, &info) == 0 {
            let aside = directory.appending(path: "\(entry.lastPathComponent).quarantine-\(UUID().uuidString)")
            guard rename(entry.path, aside.path) == 0 || errno == ENOENT else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            try LocalFiles.syncDirectory(directory)
        } else if errno != ENOENT {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    public func perform(_ plan: Plan, readStatus: ReadStatus, eligible: Eligible = { _ in }, write: Write,
                        observeBatch: ObserveBatch, confirm: Eligible = { _ in }) async throws {
        guard !busy, !journalFault, state.pending == nil, offered == plan.id else { throw StorageFreeingError.unavailable }
        busy = true
        defer { offered = nil; busy = false }
        let start = ContinuousClock.now
        let latest: StorageFreeingStatus
        do { latest = try await readStatus() }
        catch let anomaly as StorageFreeingError {
            try lockForReview(anomaly)
            throw anomaly
        }
        guard offered == plan.id else { throw StorageFreeingError.unavailable } // owner cancelled while awaiting RX
        let expires = plan.status.received.advanced(by: AckPlanner.authorizationLifetime)
        do {
            try latest.requireFresh(since: start)
            guard ContinuousClock.now < expires else { throw StorageFreeingError.staleStatus }
            guard latest.scope == plan.status.scope, latest.connection == plan.status.connection,
                  latest.requestID != plan.status.requestID,
                  latest.state.oldest <= plan.upTo, plan.upTo < latest.state.newest else {
                throw StorageFreeingError.changedWindow
            }
        } catch {
            try lockForReview(error)
            throw error
        }
        // No intent or token exists yet. Take a new batch on the next sync.
        if latest.state.isRecordingGrowth(since: plan.status.state) { throw StorageFreeingError.recordingGrew }
        do {
            guard latest.state == plan.status.state else { throw StorageFreeingError.changedWindow }
            guard plan.trial || automaticEnabled(for: latest.scope) else {
                throw StorageFreeingError.needsTrial
            }
            try prepareBackup()
            try archive.requirePhoneArchiveHealthy()
            // Before the intent: a refusal here submits nothing, so it must leave nothing to reconcile.
            try eligible(latest)
            let before = latest.state
            let intent = Intent(id: plan.id, scope: latest.scope, connection: latest.connection,
                                statusRequestID: latest.requestID, time: date(), oldest: before.oldest,
                                newest: before.newest, upTo: plan.upTo, free: before.freePages, total: before.totalPages,
                                trial: plan.trial, suffix: plan.trial ? plan.hashes.filter { $0.key > plan.upTo } : [:])
            var next = state
            next.pending = intent
            if plan.trial { next.qualified = nil }
            try save(next)
            // Only a newly supervised intent may create the permit. The pending
            // state is durable first, so a kill here cannot revive an earlier pass.
            if plan.trial {
                try local.writeOnce(Self.armBytes, to: armFile)
                armed = true
            }
            guard armed, try local.read(armFile) == Self.armBytes else { throw StorageFreeingError.needsTrial }
            try archive.reverifyBoundary(status: latest, hashes: plan.hashes, through: plan.upTo,
                                         expires: expires, policy: policy, date: date, uptime: uptime) { token in
                try write(token, latest)
            }
        } catch {
            // Even a throwing transport may have submitted. Preserve pending and require
            // read-only reconciliation. A failed attempt can never enable automatic writes.
            try lockForReview(error)
            throw error
        }
        try await settle(readStatus: readStatus, observeBatch: observeBatch, confirm: confirm, reconnectAllowed: false)
    }

    /// The relaunch path deliberately has no write capability.
    public func reconcile(readStatus: ReadStatus, observeBatch: ObserveBatch, confirm: Eligible = { _ in }) async throws {
        guard !busy, !journalFault else { throw StorageFreeingError.busy }
        guard state.pending != nil else { return }
        busy = true
        defer { busy = false }
        try await settle(readStatus: readStatus, observeBatch: observeBatch, confirm: confirm, reconnectAllowed: true)
    }

    private func settle(readStatus: ReadStatus, observeBatch: ObserveBatch, confirm: Eligible,
                        reconnectAllowed: Bool) async throws {
        guard let intent = state.pending else { throw StorageFreeingError.damagedJournal }
        let final = directory.appending(path: "\(intent.id.uuidString).json")
        if try LocalFiles.exists(final) {
            let outcome = try JSONDecoder().decode(Record.self, from: local.read(final)).read(Outcome.self)
            guard outcome.intent == intent else { throw StorageFreeingError.damagedJournal }
            try apply(outcome)
            return
        }
        // If status is unavailable (e.g. disconnect), keep the pending intent for a later read.
        let start = ContinuousClock.now
        let after: StorageFreeingStatus
        do { after = try await readStatus() }
        catch let anomaly as StorageFreeingError {
            let detail = "Storage freeing locked. Invalid post-write status for request \(intent.statusRequestID): \(anomaly)"
            try finish(Outcome(intent: intent, confirmed: false, detail: detail, time: date()), at: final)
            throw anomaly
        } catch {
            notify("Storage freeing is waiting for recorder status to reconcile a pending write.")
            throw error
        }
        let outcome: Outcome
        do {
            try after.requireFresh(since: start)
            let s = after.state
            guard after.scope == intent.scope, reconnectAllowed || after.connection == intent.connection,
                  after.connection != intent.connection || after.requestID != intent.statusRequestID,
                  s.totalPages == intent.total, s.oldest == intent.upTo + 1, s.newest >= intent.newest,
                  s.freePages + UInt64(s.newest - intent.newest) == intent.free + UInt64(intent.upTo - intent.oldest) + 1
            else { throw StorageFreeingError.unexpectedStatus }
            try prepareBackup()
            try archive.requirePhoneArchiveHealthy()
            if intent.trial {
                // If killed after an anomalous delivery but before the STOP result is
                // persisted, a later clean batch cannot certify the interrupted one.
                guard state.observingTrial != intent.id else { throw StorageFreeingError.interruptedObservation }
                var observing = state
                observing.observingTrial = intent.id
                try save(observing)
                let started = ContinuousClock.now
                let batch = try await observeBatch(after)
                if let redelivered = batch.hashes.keys.filter({ $0 <= intent.upTo }).min() {
                    throw StorageFreeingError.priorBoundary(redelivered)
                }
                if let missing = intent.suffix.keys.filter({ batch.hashes[$0] == nil }).min() {
                    throw StorageFreeingError.missingPage(missing)
                }
                guard batch.started >= started, !batch.rejected, batch.connection == after.connection,
                      batch.scope == intent.scope, let stop = batch.stopped, stop.requestID != after.requestID,
                      stop.state == after.state, UInt64(batch.hashes.count) == UInt64(s.newest) - UInt64(s.oldest) + 1,
                      batch.hashes.keys.allSatisfy({ (s.oldest...s.newest).contains($0) }),
                      intent.suffix.allSatisfy({ batch.hashes[$0.key] == $0.value }) else {
                    throw StorageFreeingError.unexpectedBatch
                }
                try archive.requirePhoneArchiveHealthy()
            }
            // No suspension point from here to `finish`: the caller's refusal and the commit are one step.
            try confirm(after)
            outcome = Outcome(intent: intent, confirmed: true, detail: "Confirmed at oldest \(s.oldest), free \(s.freePages).", time: date())
        } catch {
            let detail = "Storage freeing locked. Expected oldest \(intent.upTo + 1); observed \(after.state.oldest), free \(after.state.freePages), request \(after.requestID). \(error)"
            try finish(Outcome(intent: intent, confirmed: false, detail: detail, time: date()), at: final)
            throw error
        }
        try finish(outcome, at: final)
    }

    private func finish(_ outcome: Outcome, at final: URL) throws {
        if !outcome.confirmed { try revokePermit() }
        do { try local.writeOnce(JSONEncoder().encode(Record(outcome)), to: final) }
        catch {
            try lockForReview(error)
            throw error
        }
        try apply(outcome)
    }

    private func apply(_ outcome: Outcome) throws {
        var next = state
        next.pending = nil
        if outcome.confirmed {
            next.confirmedThrough[outcome.intent.scope] = outcome.intent.upTo
            if outcome.intent.trial && next.inhibitedAttempt != outcome.intent.id && armed {
                next.qualified = outcome.intent.scope
            }
            next.message = armed ? outcome.detail : outcome.detail + " Automatic freeing remains locked until another trial."

        } else {
            next.qualified = nil
            next.message = outcome.detail
        }
        next.inhibitedAttempt = nil
        next.observingTrial = nil
        try save(next)
        notify(next.message ?? outcome.detail)
    }
}
