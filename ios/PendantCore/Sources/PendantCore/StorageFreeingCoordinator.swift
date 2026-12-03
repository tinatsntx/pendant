import Foundation

/// Own exactly one coordinator per archive. The transport callbacks execute on the
/// same actor as the BLE delegate. Only the read/observe phases can suspend.
@_spi(KeeperStorageFreeing)
@MainActor
public final class StorageFreeingCoordinator {
    public typealias ReadStatus = @MainActor () async throws -> StorageFreeingStatus
    public typealias ObserveBatch = @MainActor (StorageFreeingStatus) async throws -> StorageFreeingBatch
    public typealias Write = @MainActor (AckBoundary.Token, StorageFreeingStatus) throws -> Void

    public struct Plan {
        public let upTo: UInt32
        public let trial: Bool
        fileprivate let id: UUID
        fileprivate let status: StorageFreeingStatus
        fileprivate let hashes: [UInt32: String]
        fileprivate let scopes: [UInt32: PageScope]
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
        /// Every recording session whose pages lie in oldest...upTo. Absent in older journals,
        /// whose windows held only `scope.session`.
        var sessions: [UInt32]? = nil
    }

    struct State: Codable, Equatable {
        var qualified: PageScope?
        var ownerEnabled = true
        var pending: Intent?
        var confirmedThrough: [PageScope: UInt32] = [:]
        var inhibitedAttempt: UUID?
        var observingTrial: UUID?
        var message: String?
        /// Oldest index of the latest complete, correlated window from each recorder.
        /// Lower indices are no longer on that Pendant. Optional for older journals.
        var pendantOldest: [PendantRecorder: UInt32]? = nil
        /// Unconfirmed outcomes settled by a later complete window from the same recorder.
        var reconciled: [UUID]? = nil
        /// Newest index and sessions of each `pendantOldest` window. Optional for older journals.
        var pendantBounds: [PendantRecorder: PendantWindowBounds]? = nil
        /// Deliveries that contradicted a confirmed boundary. Each holds raw-page offload.
        var redelivered: [RedeliveryHold]? = nil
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
    public var notice: String? { state.message }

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

    private nonisolated static func removePermit(in directory: URL) throws {
        let permit = directory.appending(path: permitName)
        if try LocalFiles.exists(permit) {
            try LocalFiles.checkPath(permit)
            guard try FileManager.default.attributesOfItem(atPath: permit.path)[.type] as? FileAttributeType == .typeRegular
            else { throw StorageFreeingError.damagedJournal }
            try FileManager.default.removeItem(at: permit)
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
            try archive.verifyPhoneCopiesForEnabling(confirmedThrough: state.confirmedThrough,
                                                     pendantOldest: state.pendantOldest ?? [:],
                                                     pendantBounds: state.pendantBounds ?? [:],
                                                     enabling: PendantRecorder(device: device, epoch: epoch))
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
            let scopes = try batch.pageScopes()
            // Each session scope keeps its own confirmed boundary. None may be redelivered.
            // A redelivery also means that boundary no longer proves the Pendant released those
            // pages: hold raw-page offload durably before reporting it.
            var contradicted: [RedeliveryHold] = []
            for scope in Set(scopes.values).union([status.scope]) {
                guard let prior = state.confirmedThrough[scope] else { continue }
                let lowest = scopes.filter { $0.value == scope && $0.key <= prior }.keys.min()
                if status.state.oldest <= prior || lowest != nil {
                    contradicted.append(RedeliveryHold(scope: scope, through: prior,
                                                       lowest: min(lowest ?? status.state.oldest, status.state.oldest)))
                }
            }
            if let first = contradicted.first {
                try holdRedelivery(contradicted)
                throw StorageFreeingError.priorBoundary(first.through)
            }
            try prepareBackup()
            let window = status.state
            guard UInt64(batch.hashes.count) == UInt64(window.newest - window.oldest) + 1,
                  batch.hashes.keys.allSatisfy({ (window.oldest...window.newest).contains($0) }) else {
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
                let young = try archive.verifyPhoneSlice(cursor...end, scopes: scopes, hashes: batch.hashes,
                                                         policy: policy, date: date, uptime: uptime, decode: decode)
                firstYoung = firstYoung ?? young
                if end == window.newest { break }
                cursor = end + 1
            }
            // Publish what this window proves only after every page in it verified on the phone.
            guard offered == ticket else { throw CancellationError() }
            try recordWindow(status, floorSession: scopes[window.oldest]?.session ?? status.scope.session)
            guard firstYoung != window.oldest, window.newest - window.oldest >= policy.margin,
                  trial || automaticEnabled(for: status.scope) else { return nil }
            let matureThrough = firstYoung.map { $0 - 1 } ?? window.newest
            let through = min(matureThrough, window.newest - policy.margin, window.oldest + (trial ? 31 : 127))
            let plan = Plan(upTo: through, trial: trial, id: ticket, status: status, hashes: batch.hashes, scopes: scopes)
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

    /// A complete, gap-free window ended by a correlated OFF status, with every page verified on the
    /// phone, is the recorder's current storage. Record its oldest index with its sessions, and settle
    /// earlier unconfirmed outcomes for that recorder: whatever their write did, this window now shows
    /// what the Pendant holds. Settling an outcome releases only its iCloud offload hold. Freeing stays
    /// locked until another supervised trial. The window passed the confirmed-boundary check, so no
    /// page any confirmed deletion of this recorder covered remains: its redelivery holds clear too.
    private func recordWindow(_ status: StorageFreeingStatus, floorSession: UInt32) throws {
        let recorder = PendantRecorder(status.scope)
        var next = state
        var oldest = next.pendantOldest ?? [:]
        oldest[recorder] = status.state.oldest
        next.pendantOldest = oldest
        var bounds = next.pendantBounds ?? [:]
        bounds[recorder] = PendantWindowBounds(newest: status.state.newest, session: status.scope.session,
                                               floorSession: floorSession)
        next.pendantBounds = bounds
        settle(recorder, in: &next)
        guard next != state else { return }
        try save(next)
    }

    /// Settle unconfirmed outcomes and redelivery holds for a recorder whose current storage is known.
    private func settle(_ recorder: PendantRecorder, in next: inout State) {
        var reconciled = next.reconciled ?? []
        // A damaged or unreadable outcome stays held. Maintenance reports it.
        if let journal = try? StorageFreeingJournalSnapshot(root: archive.root) {
            for intent in journal.unconfirmed where PendantRecorder(intent.scope) == recorder && !reconciled.contains(intent.id) {
                reconciled.append(intent.id)
            }
        }
        next.reconciled = reconciled.isEmpty ? next.reconciled : reconciled
        if let holds = next.redelivered {
            let kept = holds.filter { PendantRecorder($0.scope) != recorder }
            next.redelivered = kept.isEmpty ? nil : kept
        }
    }

    private func holdRedelivery(_ holds: [RedeliveryHold]) throws {
        var next = state
        var all = next.redelivered ?? []
        for hold in holds {
            if let at = all.firstIndex(where: { $0.scope == hold.scope && $0.through == hold.through }) {
                all[at] = RedeliveryHold(scope: hold.scope, through: hold.through, lowest: min(all[at].lowest, hold.lowest))
            } else {
                all.append(hold)
            }
        }
        next.redelivered = all.isEmpty ? next.redelivered : all
        guard next != state else { return }
        try save(next)
    }

    /// Call with the correlated OFF status that starts every sync, before any page of that sync is
    /// archived. It has no write capability. A status that contradicts the recorder's recorded window
    /// (an index reset or regression) invalidates that window. A status still reaching a confirmed
    /// deletion holds raw-page offload. A verified empty status with every slot free settles the
    /// recorder's unconfirmed outcomes and redelivery holds, but records no window: no page of a
    /// later session can fall under it.
    public func observeSyncStatus(_ payload: Data, scope: PageScope, requestID: UInt32) throws {
        guard (try? TrialStorageSnapshot.confirmsBatchStopped(payload, requestID: requestID)) == true,
              let snapshot = try? TrialStorageSnapshot(payload: payload), snapshot.session == scope.session else {
            throw StorageFreeingError.unexpectedStatus
        }
        let recorder = PendantRecorder(scope)
        var next = state
        let regressed = StorageFreeingJournalSnapshot.contradicts(
            oldest: snapshot.oldest, newest: snapshot.newest, session: snapshot.session,
            floor: state.pendantOldest?[recorder], bounds: state.pendantBounds?[recorder])
        if regressed {
            next.pendantOldest?[recorder] = nil
            next.pendantBounds?[recorder] = nil
        }
        if !snapshot.isEmpty {
            for (confirmed, prior) in state.confirmedThrough where PendantRecorder(confirmed) == recorder && snapshot.oldest <= prior {
                let hold = RedeliveryHold(scope: confirmed, through: prior, lowest: snapshot.oldest)
                if !(next.redelivered ?? []).contains(where: { $0.scope == confirmed && $0.through == prior }) {
                    next.redelivered = (next.redelivered ?? []) + [hold]
                }
            }
        } else if !regressed, Int64(snapshot.oldest) == snapshot.newest + 1,
                  snapshot.totalPages > 0, snapshot.totalPages <= UInt64(UInt32.max),
                  snapshot.freePages == snapshot.totalPages {
            settle(recorder, in: &next)
        }
        guard next != state else { return }
        guard !busy, !journalFault else { throw StorageFreeingError.busy }
        try save(next)
    }

    /// Call with every sync's witness after its STOP, complete or not, except the trial's own follow-up
    /// observation. A delivered page at or below a confirmed deletion of its own scope holds raw-page
    /// offload, even when the batch is otherwise rejected and never reaches `planAfterSync`.
    public func observeDeliveries(_ batch: StorageFreeingBatch) throws {
        var holds: [RedeliveryHold] = []
        for (index, session) in batch.sessions where session <= batch.scope.session {
            let scope = session == batch.scope.session ? batch.scope
                : try PageScope(device: batch.scope.device, session: session, epoch: batch.scope.epoch)
            if let prior = state.confirmedThrough[scope], index <= prior {
                holds.append(RedeliveryHold(scope: scope, through: prior, lowest: index))
            }
        }
        guard !holds.isEmpty else { return }
        guard !busy, !journalFault else { throw StorageFreeingError.busy }
        try holdRedelivery(holds)
    }

    private func lockForReview(_ error: Error) throws {
        offered = nil
        try revokePermit()
        var next = state
        next.qualified = nil
        next.inhibitedAttempt = state.pending?.id
        next.message = "Storage freeing locked. Run the first storage-free trial again. \(error)"
        try save(next)
        if let detail = next.message {
            notify(detail)
            try local.writeOnce(JSONEncoder().encode(detail), to: directory.appending(path: "review-\(UUID().uuidString).json"))
        }
    }

    public func perform(_ plan: Plan, readStatus: ReadStatus, write: Write, observeBatch: ObserveBatch) async throws {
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
            let before = latest.state
            let freed = Set(plan.scopes.filter { $0.key <= plan.upTo }.map(\.value.session)).sorted()
            let intent = Intent(id: plan.id, scope: latest.scope, connection: latest.connection,
                                statusRequestID: latest.requestID, time: date(), oldest: before.oldest,
                                newest: before.newest, upTo: plan.upTo, free: before.freePages, total: before.totalPages,
                                trial: plan.trial, suffix: plan.trial ? plan.hashes.filter { $0.key > plan.upTo } : [:],
                                sessions: freed)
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
            try archive.reverifyBoundary(status: latest, scopes: plan.scopes, hashes: plan.hashes, through: plan.upTo,
                                         expires: expires, policy: policy, date: date, uptime: uptime) { token in
                try write(token, latest)
            }
        } catch {
            // Even a throwing transport may have submitted. Preserve pending and require
            // read-only reconciliation. A failed attempt can never enable automatic writes.
            try lockForReview(error)
            throw error
        }
        try await settle(readStatus: readStatus, observeBatch: observeBatch, reconnectAllowed: false)
    }

    /// The relaunch path deliberately has no write capability.
    public func reconcile(readStatus: ReadStatus, observeBatch: ObserveBatch) async throws {
        guard !busy, !journalFault else { throw StorageFreeingError.busy }
        guard state.pending != nil else { return }
        busy = true
        defer { busy = false }
        try await settle(readStatus: readStatus, observeBatch: observeBatch, reconnectAllowed: true)
    }

    private func settle(readStatus: ReadStatus, observeBatch: ObserveBatch, reconnectAllowed: Bool) async throws {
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
            // One ACK frees the whole index prefix, including pages of earlier sessions.
            let intent = outcome.intent
            for session in intent.sessions ?? [] where session != intent.scope.session {
                let freed = try PageScope(device: intent.scope.device, session: session, epoch: intent.scope.epoch)
                next.confirmedThrough[freed] = intent.upTo
            }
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
