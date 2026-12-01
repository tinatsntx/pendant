import Foundation

public enum ArchiveFault: String, Codable, Sendable {
    case diskFull, conflictingReplay, integrity, io, legacyWriter
}

public enum ArchiveState: Equatable, Sendable {
    case ready, recovering, paused, faulted(ArchiveFault)
}

public enum AckTrialDisposition: Equatable, Sendable {
    case none, pending, confirmed, abandoned
}

public final class Archive {
    public let root: URL
    public let backupRoot: URL?
    private let protection: ArchiveProtection
    private let local: LocalFiles
    private let files: any DurableFiles
    private let decodeVerified: (LedgerEntry, FlashPage) -> Bool
    private let ackNow: () -> ContinuousClock.Instant
    private let lock = NSRecursiveLock()
    private var writer: ArchiveWriterLock?
    private var ledger: Ledger?
    private var closed = false
    private var dataAvailable: Bool
    private var currentState: ArchiveState = .recovering
    private var checkpoint: (scope: PageScope, oldest: UInt32, index: UInt32)?
    private var ackAuthorization: AckAuthorization?

    public convenience init(root: URL, backupRoot: URL?, protection: ArchiveProtection = .completeUntilFirstUserAuthentication,
                            protectedDataAvailable: Bool = true) throws {
        try self.init(root: root, backupRoot: backupRoot, local: LocalFiles(protection: protection),
                      protectedDataAvailable: protectedDataAvailable)
    }

    init(root: URL, backupRoot: URL?, local: LocalFiles = LocalFiles(), files: (any DurableFiles)? = nil,
         protectedDataAvailable: Bool = true, ackNow: @escaping () -> ContinuousClock.Instant = { .now },
         decodeVerified: @escaping (LedgerEntry, FlashPage) -> Bool = { _, _ in false }) throws {
        self.root = root.standardizedFileURL
        self.backupRoot = backupRoot?.standardizedFileURL
        protection = local.protection
        self.local = local
        self.files = files ?? local
        self.decodeVerified = decodeVerified
        self.ackNow = ackNow
        dataAvailable = protectedDataAvailable
        try LocalFiles.checkPath(self.root)
        if let backup = self.backupRoot {
            try LocalFiles.checkPath(backup)
            guard backup.path != self.root.path, !backup.path.hasPrefix(self.root.path + "/"),
                  !self.root.path.hasPrefix(backup.path + "/") else { throw CoreError.unsafePath }
        }
        try open()
    }

    deinit { close() }

    public var state: ArchiveState {
        lock.lock()
        defer { lock.unlock() }
        return currentState
    }

    private var faultURL: URL { root.appendingPathComponent(".fault") }
    private var quarantine: URL { root.appendingPathComponent("quarantine") }
    private var reserve: URL { root.appendingPathComponent(".fault-reserve") }

    private func open() throws {
        if !dataAvailable && protection == .completeUnlessOpen {
            currentState = .paused
            return
        }
        currentState = .recovering
        do {
            try LocalFiles.directory(root)
            if writer == nil { writer = try ArchiveWriterLock(root.appendingPathComponent(".archive-writer")) }
            if try LocalFiles.exists(faultURL) {
                let value = String(decoding: try local.read(faultURL), as: UTF8.self)
                currentState = .faulted(ArchiveFault(rawValue: value) ?? .integrity)
                return
            }
            // M0 used the same directory for a writer lock and a durable fault.
            // Its presence cannot distinguish a crash from lost conflict evidence.
            if try LocalFiles.exists(root.appendingPathComponent(".writer-lock")) {
                currentState = .faulted(.legacyWriter)
                return
            }
            if try LocalFiles.exists(quarantine),
               try !FileManager.default.contentsOfDirectory(atPath: quarantine.path).isEmpty {
                currentState = .faulted(.conflictingReplay)
                return
            }
            try recoverRawLayout()
            ledger = try Ledger(root: root, files: files, local: local)
            try prepareReserve()
            currentState = .ready
        } catch CoreError.archiveBusy {
            throw CoreError.archiveBusy
        } catch {
            handleFailure(error)
        }
    }

    public func setProtectedDataAvailable(_ available: Bool) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { throw CoreError.storageFailure }
        dataAvailable = available
        if !available { ackAuthorization = nil }
        if case .faulted = currentState { return }
        if !available && protection == .completeUnlessOpen {
            checkpoint = nil
            currentState = .paused
        } else if ledger == nil {
            try open()
        } else {
            currentState = .ready
        }
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        ackAuthorization = nil
        if currentState == .ready {
            do { try ledger?.close() }
            catch { handleFailure(error) }
        }
        ledger = nil
        writer = nil
        closed = true
    }

    public func forEachEntry(_ body: (LedgerEntry) throws -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, let ledger else { throw CoreError.storageFailure }
        try ledger.forEachEntry(body)
    }

    // Explicit snapshot for existing M0 callers. Use forEachEntry for large archives.
    public var entries: [LedgerEntry] {
        var result: [LedgerEntry] = []
        do { try forEachEntry { result.append($0) }; return result }
        catch { return [] }
    }

    private func prepareReserve() throws {
        try local.writeOnce(Data(repeating: 0, count: 64 * 1024), to: reserve)
    }

    private func recordFault(_ fault: ArchiveFault) {
        currentState = .faulted(fault)
        checkpoint = nil
        let bytes = Data(fault.rawValue.utf8)
        do { try local.writeOnce(bytes, to: faultURL) }
        catch {
            // The reserve is disposable bookkeeping, never recording or recovery evidence.
            do {
                try FileManager.default.removeItem(at: reserve)
                try LocalFiles.syncDirectory(root)
                try local.writeOnce(bytes, to: faultURL)
            } catch { /* Keep the live archive faulted if the volume cannot record the marker. */ }
        }
    }

    private func handleFailure(_ error: Error) {
        if case .faulted = currentState { return }
        let failure = error as NSError
        let cause = failure.userInfo[NSUnderlyingErrorKey] as? NSError ?? failure
        if !dataAvailable && (failure.code == NSFileReadNoPermissionError || failure.code == NSFileWriteNoPermissionError ||
                             (cause.domain == NSPOSIXErrorDomain && [1, 13].contains(cause.code))) {
            checkpoint = nil
            currentState = .paused
        } else if (failure.domain == NSCocoaErrorDomain && failure.code == NSFileWriteOutOfSpaceError) ||
                  (cause.domain == NSPOSIXErrorDomain && cause.code == 28) {
            recordFault(.diskFull)
        } else if error as? CoreError == .conflict {
            recordFault(.conflictingReplay)
        } else if error is DecodingError || error as? CoreError == .corruptLedger {
            recordFault(.integrity)
        } else {
            recordFault(.io)
        }
    }

    public func retryAfterFreeingSpace() throws {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, dataAvailable, writer != nil, currentState == .faulted(.diskFull) else {
            throw CoreError.storageFailure
        }
        try prepareReserve()
        let marker = root.appendingPathComponent("recovery/faults/\(UUID().uuidString).fault")
        try LocalFiles.directory(marker.deletingLastPathComponent())
        if try LocalFiles.exists(faultURL) {
            try FileManager.default.moveItem(at: faultURL, to: marker)
            try LocalFiles.syncDirectory(marker.deletingLastPathComponent())
            try LocalFiles.syncDirectory(root)
        }
        ledger = nil
        try open()
    }

    private func recoverRawLayout() throws {
        // The first migration could miss orphans when Foundation returned a different
        // spelling of the archive root. Recheck those archives once under the writer lock.
        let layout = root.appendingPathComponent("ledger/.raw-layout-v2")
        let migrate = try !LocalFiles.exists(layout)
        let recovery = root.appendingPathComponent("recovery/pending")
        var traversalError: Error?
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey],
                                                              options: [], errorHandler: { _, error in
            traversalError = error
            return false
        }) else {
            throw CoreError.storageFailure
        }
        for case let item as URL in enumerator {
            if item.lastPathComponent == "recovery" && enumerator.level == 1 {
                enumerator.skipDescendants()
            } else if item.lastPathComponent.hasPrefix(".pending-") {
                try LocalFiles.checkPath(item)
                try LocalFiles.directory(recovery)
                try FileManager.default.moveItem(at: item, to: recovery.appendingPathComponent(UUID().uuidString + "-" + item.lastPathComponent))
                try LocalFiles.syncDirectory(recovery)
                try LocalFiles.syncDirectory(item.deletingLastPathComponent())
            } else if migrate && item.pathExtension == "page" {
                let components = Array(item.pathComponents.suffix(enumerator.level))
                guard components.first == "raw" else { continue }
                guard components.count == 4, Self.validDay(components[1]),
                      let index = UInt32(item.deletingPathExtension().lastPathComponent),
                      components[3] == "\(index).page" else { throw CoreError.corruptLedger }
                try LocalFiles.checkPath(item)
                let route = root.appendingPathComponent("ledger/locations/\(components[2])/\(index).path")
                let relative = components.joined(separator: "/")
                try files.writeOnce(Data(relative.utf8), to: route)
            }
        }
        if let traversalError { throw traversalError }
        if migrate { try files.writeOnce(Data("2".utf8), to: layout) }
    }

    private func rawLocation(for scope: PageScope, index: UInt32, day: String) throws -> String {
        let route = root.appendingPathComponent("ledger/locations/\(scope.directoryName)/\(index).path")
        if try LocalFiles.exists(route) {
            return String(decoding: try files.read(route), as: UTF8.self)
        }
        let path = "raw/\(day)/\(scope.directoryName)/\(index).page"
        try files.writeOnce(Data(path.utf8), to: route)
        return path
    }

    @discardableResult
    public func capture(storageBuffer: Data, scope: PageScope, index: UInt32, day: String) throws -> FlashPage {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, let ledger, currentState == .ready ||
            (currentState == .paused && protection == .completeUnlessOpen) else { throw CoreError.storageFailure }
        _ = try PageScope(device: scope.device, session: scope.session, epoch: scope.epoch)
        guard Self.validDay(day), storageBuffer.count <= 4 * 1024 * 1024 else { throw CoreError.invalidScope }
        do {
            let previous = try ledger.entry(scope, index)
            let hash = SHA256.hex(storageBuffer)
            if let previous, previous.sha256 != hash {
                throw CoreError.conflict
            }
            let path = try previous?.rawPath ?? rawLocation(for: scope, index: index, day: day)
            let primary = try rawURL(path, in: root, scope: scope, index: index)
            try files.writeOnce(storageBuffer, to: primary)
            let page = FlashPage(storageBuffer: storageBuffer)
            var backupVerified = false
            if let backupRoot {
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: backupRoot.path, isDirectory: &isDirectory),
                      isDirectory.boolValue else { throw CoreError.storageFailure }
                let backup = try rawURL(path, in: backupRoot, scope: scope, index: index)
                try files.writeOnce(storageBuffer, to: backup)
                backupVerified = true
            }
            if previous == nil {
                let classification = page.index == index && page.session == scope.session ? page.classification : .unverified
                let entry = LedgerEntry(scope: scope, index: index, rawPath: path, sha256: hash,
                                        classification: classification, verified: true, backupVerified: backupVerified,
                                        ackable: classification == .audio)
                try ledger.append(entry)
            }
            return page
        } catch CoreError.conflict {
            recordFault(.conflictingReplay)
            try files.writeOnce(storageBuffer, to: quarantine.appendingPathComponent("\(UUID().uuidString).page"))
            throw CoreError.conflict
        } catch {
            handleFailure(error)
            throw error
        }
    }

    public func boundary(scope: PageScope, oldest: UInt32, newest: UInt32) -> AckBoundary {
        evaluate(scope: scope, oldest: oldest, newest: newest, full: false)
    }

    public func reverifyBoundary(scope: PageScope, oldest: UInt32, newest: UInt32) -> AckBoundary {
        evaluate(scope: scope, oldest: oldest, newest: newest, full: true)
    }

    // The one-shot M4 rehearsal journal uses the same writer lock and protection as the raw ledger.
    private var pendingAckTrial: URL { root.appendingPathComponent("ledger/ack-trial.pending.json") }
    private var confirmedAckTrial: URL { root.appendingPathComponent("ledger/ack-trial.confirmed.json") }
    private var abandonedAckTrial: URL { root.appendingPathComponent("ledger/ack-trial.abandoned.json") }

    final class AckAuthorization {
        let intent: AckPlanner.Intent
        fileprivate let before: AckPlanner.Status

        fileprivate init(intent: AckPlanner.Intent, before: AckPlanner.Status) {
            self.intent = intent
            self.before = before
        }
    }

    struct AckWrite: ~Copyable {
        let boundary: AckBoundary.Token
        let connectionID: UUID

        fileprivate init(boundary: AckBoundary.Token, connectionID: UUID) {
            self.boundary = boundary
            self.connectionID = connectionID
        }
    }

    func ackTrialState() throws -> AckPlanner.TrialState {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, currentState == .ready else { throw CoreError.storageFailure }
        let confirmed = try LocalFiles.exists(confirmedAckTrial)
        let abandoned = try LocalFiles.exists(abandonedAckTrial)
        guard try LocalFiles.exists(pendingAckTrial) else {
            guard !confirmed, !abandoned else { throw CoreError.corruptLedger }
            return .none
        }
        let bytes = try files.read(pendingAckTrial)
        let intent = try JSONDecoder().decode(AckPlanner.Intent.self, from: bytes)
        guard intent.isValid, !(confirmed && abandoned) else { throw CoreError.corruptLedger }
        guard confirmed || abandoned else { return .pending(intent) }
        guard try files.read(confirmed ? confirmedAckTrial : abandonedAckTrial) == bytes else {
            throw CoreError.corruptLedger
        }
        return confirmed ? .confirmed(intent) : .abandoned(intent)
    }

    public func ackTrialDisposition() throws -> AckTrialDisposition {
        switch try ackTrialState() {
        case .none: .none
        case .pending: .pending
        case .confirmed: .confirmed
        case .abandoned: .abandoned
        }
    }

    /// Permanently closes a pending trial and retains its intent and archived pages.
    public func abandonPendingAckTrial() throws {
        lock.lock()
        defer { lock.unlock() }
        guard case .pending = try ackTrialState() else { throw AckPlanner.Refusal.noPendingTrial }
        ackAuthorization = nil
        try writeAckTrialRecord(files.read(pendingAckTrial), to: abandonedAckTrial)
    }

    func prepareAckTrial(before: AckPlanner.Status, syntheticWindow: ClosedRange<UInt32>,
                         through: UInt32) throws -> AckAuthorization {
        lock.lock()
        defer { lock.unlock() }
        guard try ackTrialState() == .none else { throw AckPlanner.Refusal.trialAlreadyRecorded }
        try AckPlanner.validate(before, through: through, now: ackNow())
        let state = before.state
        let scope = before.scope
        _ = try AckPlanner.reverify(scope: scope, oldest: state.oldest, through: through, in: self)
        guard syntheticWindow == state.oldest...state.newest else { throw AckPlanner.Refusal.windowMismatch }
        let suffix = try ackSuffixHashes(scope: scope, indices: (through + 1)...state.newest)
        let intent = AckPlanner.Intent(scope: scope, oldest: state.oldest, newest: state.newest, upTo: through,
                                      freePages: state.freePages, totalPages: state.totalPages,
                                      proof: .init(connectionID: before.connectionID, statusRequestID: before.requestID,
                                                   suffixHashes: suffix))
        try AckPlanner.checkFreshness(before, now: ackNow())
        try writeAckTrialRecord(JSONEncoder().encode(intent), to: pendingAckTrial)
        let authorization = AckAuthorization(intent: intent, before: before)
        ackAuthorization = authorization
        return authorization
    }

    /// The trusted runner serializes status and the write on the specified connection.
    func performAckTrialWrite(_ authorization: AckAuthorization,
                              readStatus: (UUID) throws -> AckPlanner.Status,
                              write: (consuming AckWrite) throws -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        guard ackAuthorization === authorization else { throw AckPlanner.Refusal.authorizationUnavailable }
        ackAuthorization = nil
        let intent = authorization.intent
        let before = authorization.before
        try checkAckAuthorizationAge(authorization)
        guard try ackTrialState() == .pending(intent) else { throw AckPlanner.Refusal.noPendingTrial }
        let latest = try freshAckStatus(readStatus)
        guard latest.requestID != before.requestID else { throw AckPlanner.Refusal.statusCorrelationMismatch }
        guard latest.connectionID == before.connectionID, latest.scope == intent.scope,
              latest.state == before.state else { throw AckPlanner.Refusal.statusChanged }
        let token = try AckPlanner.reverify(scope: intent.scope, oldest: intent.oldest, through: intent.upTo, in: self)
        let suffix = try ackSuffixHashes(scope: intent.scope, indices: (intent.upTo + 1)...intent.newest)
        guard suffix == intent.proof?.suffixHashes else { throw AckPlanner.Refusal.unexpectedObservation }
        guard try ackTrialState() == .pending(intent) else { throw AckPlanner.Refusal.noPendingTrial }
        try AckPlanner.checkFreshness(latest, now: ackNow())
        try checkAckAuthorizationAge(authorization)
        try write(AckWrite(boundary: token, connectionID: latest.connectionID))
    }

    private func checkAckAuthorizationAge(_ authorization: AckAuthorization) throws {
        guard authorization.before.receivedAt.duration(to: ackNow()) <= AckPlanner.authorizationLifetime else {
            throw AckPlanner.Refusal.authorizationExpired
        }
    }

    private func freshAckStatus(_ readStatus: (UUID) throws -> AckPlanner.Status) throws -> AckPlanner.Status {
        let requestedAt = ackNow()
        let request = UUID()
        let status = try readStatus(request)
        guard status.requestID == request, status.receivedAt >= requestedAt else {
            throw AckPlanner.Refusal.statusCorrelationMismatch
        }
        try AckPlanner.checkFreshness(status, now: ackNow())
        return status
    }

    func confirmAckTrial(readStatus: (UUID) throws -> AckPlanner.Status,
                         download: (_ connection: UUID, _ request: UUID) throws -> AckPlanner.UnfilteredDownload) throws {
        lock.lock()
        defer { lock.unlock() }
        guard case .pending(let intent) = try ackTrialState() else { throw AckPlanner.Refusal.noPendingTrial }
        let after = try freshAckStatus(readStatus)
        try AckPlanner.checkAfterStatus(after, against: intent)
        let request = UUID()
        let requestedAt = ackNow()
        let batch = try download(after.connectionID, request)
        guard batch.connectionID == after.connectionID, batch.requestID == request,
              batch.startedAt >= requestedAt, batch.stoppedAt >= batch.startedAt, batch.stoppedAt <= ackNow() else {
            throw AckPlanner.Refusal.unexpectedObservation
        }
        try AckPlanner.checkRedelivery(batch.pages, against: intent)
        _ = try AckPlanner.reverify(scope: intent.scope, oldest: intent.oldest, through: intent.upTo, in: self)
        guard try ackTrialState() == .pending(intent) else { throw AckPlanner.Refusal.noPendingTrial }
        ackAuthorization = nil
        try writeAckTrialRecord(files.read(pendingAckTrial), to: confirmedAckTrial)
    }

    private func ackSuffixHashes(scope: PageScope, indices: ClosedRange<UInt32>) throws -> [UInt32: String] {
        guard let ledger else { throw CoreError.storageFailure }
        var hashes: [UInt32: String] = [:]
        for index in indices {
            guard let entry = try ledger.entry(scope, index) else { throw AckPlanner.Refusal.missingSuffix(index) }
            do {
                let page = FlashPage(storageBuffer: try readVerified(entry, in: root))
                guard page.index == index, page.session == scope.session else { throw CoreError.corruptLedger }
                hashes[index] = entry.sha256
            } catch {
                handleFailure(error)
                throw error
            }
        }
        return hashes
    }

    private func writeAckTrialRecord(_ bytes: Data, to url: URL) throws {
        do { try files.writeOnce(bytes, to: url) }
        catch {
            handleFailure(error)
            throw error
        }
    }

    private func evaluate(scope: PageScope, oldest: UInt32, newest: UInt32, full: Bool) -> AckBoundary {
        lock.lock()
        defer { lock.unlock() }
        if currentState == .paused { return .blocked(.protectedData) }
        guard !closed, currentState == .ready, let ledger else { return .blocked(.storageFailure) }
        do {
            _ = try PageScope(device: scope.device, session: scope.session, epoch: scope.epoch)
            try ledger.validateSegmentLengths()
            let start = checkpoint.flatMap { $0.scope == scope && $0.oldest == oldest && !full ? $0.index : nil }
            let result = try AckBoundary.evaluate(scope: scope, oldest: oldest, newest: newest, checkpoint: start,
                                                  issueToken: full) { index in
                guard let entry = try ledger.entry(scope, index) else { return .missing(index) }
                let raw = try readVerified(entry, in: root)
                let page = FlashPage(storageBuffer: raw)
                guard page.index == index, page.session == scope.session, page.classification == entry.classification,
                      entry.classification == .audio || AckBoundary.approvedNonAudioClasses.contains(entry.classification) else {
                    return .unsafePage(index, entry.classification)
                }
                guard try secondCopyVerified(entry) else { return .backupUnavailable(index) }
                guard entry.classification != .audio || decodeVerified(entry, page) else { return .decodeUnverified(index) }
                return nil
            }
            checkpoint = result.verifiedThrough.map { (scope, oldest, $0) }
            return result
        } catch {
            handleFailure(error)
            return .blocked(currentState == .paused ? .protectedData : .storageFailure)
        }
    }

    private func readVerified(_ entry: LedgerEntry, in directory: URL) throws -> Data {
        let bytes = try files.read(rawURL(entry.rawPath, in: directory, scope: entry.scope, index: entry.index))
        guard SHA256.hex(bytes) == entry.sha256 else { throw CoreError.corruptLedger }
        return bytes
    }

    private func independentCopyHash(_ entry: LedgerEntry) throws -> String? {
        guard let backupRoot else { return nil }
        let path = try rawURL(entry.rawPath, in: backupRoot, scope: entry.scope, index: entry.index)
        guard try LocalFiles.exists(path) else { return nil }
        let primary = try rawURL(entry.rawPath, in: root, scope: entry.scope, index: entry.index)
        let source = try FileManager.default.attributesOfItem(atPath: primary.path)
        let copy = try FileManager.default.attributesOfItem(atPath: path.path)
        guard copy[.type] as? FileAttributeType == .typeRegular,
              let sourceDevice = source[.systemNumber] as? NSNumber, let sourceInode = source[.systemFileNumber] as? NSNumber,
              let copyDevice = copy[.systemNumber] as? NSNumber, let copyInode = copy[.systemFileNumber] as? NSNumber,
              sourceDevice != copyDevice || sourceInode != copyInode else { return nil }
        return SHA256.hex(try files.read(path))
    }

    private func secondCopyVerified(_ entry: LedgerEntry) throws -> Bool {
        guard let digest = try independentCopyHash(entry) else { return false }
        guard digest == entry.sha256 else { throw CoreError.corruptLedger }
        return true
    }

    public func importReceipt(_ receipt: ExportReceipt) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, currentState == .ready, let ledger else { throw CoreError.storageFailure }
        _ = try PageScope(device: receipt.scope.device, session: receipt.scope.session, epoch: receipt.scope.epoch)
        guard receipt.version == 2, let destination = receipt.destination, let backupRoot,
              receipt.firstIndex <= receipt.lastIndex,
              UInt64(destination.pageHashes.count) == UInt64(receipt.lastIndex) - UInt64(receipt.firstIndex) + 1 else {
            throw CoreError.malformed
        }
        let age = Date().timeIntervalSince1970 - Double(destination.verifiedAt)
        guard (0...300).contains(age) else { throw CoreError.malformed }
        let marker = backupRoot.appendingPathComponent(".pendant-destination-id")
        guard try LocalFiles.exists(marker),
              UUID(uuidString: String(decoding: try files.read(marker), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)) == destination.id else { throw CoreError.malformed }
        let indices = receipt.firstIndex...receipt.lastIndex
        do {
            var digest = ExportReceipt.start(receipt.scope, first: receipt.firstIndex, last: receipt.lastIndex)
            for index in indices {
                guard let entry = try ledger.entry(receipt.scope, index) else { throw CoreError.malformed }
                _ = try readVerified(entry, in: root)
                guard let hash = destination.pageHashes[String(index)], hash == entry.sha256,
                      try independentCopyHash(entry) == hash else { throw CoreError.malformed }
                digest = ExportReceipt.extend(digest, index: index, sha256: hash)
            }
            guard digest == receipt.rangeHash else { throw CoreError.malformed }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let bytes = try encoder.encode(receipt)
            let receiptURL = root.appendingPathComponent("receipts/\(SHA256.hex(bytes)).json")
            try files.writeOnce(bytes, to: receiptURL)
        } catch CoreError.malformed {
            // A gap or mismatched range digest means the incoming receipt is invalid.
            throw CoreError.malformed
        } catch {
            handleFailure(error)
            throw error
        }
    }

    public func writeAudio(frames: [Data], scope: PageScope, day: String,
                           time: String, firstIndex: UInt32, lastIndex: UInt32) throws -> URL {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, currentState == .ready, Self.validDay(day), time.count == 6,
              time.utf8.allSatisfy({ (48...57).contains($0) }), firstIndex <= lastIndex else { throw CoreError.invalidScope }
        _ = try PageScope(device: scope.device, session: scope.session, epoch: scope.epoch)
        let path = "audio/\(day)/\(time)-\(scope.directoryName)-\(firstIndex)-\(lastIndex).ogg"
        let url = root.appendingPathComponent(path)
        do { try files.writeOnce(OggOpus.mux(frames: frames), to: url) }
        catch { handleFailure(error); throw error }
        return url
    }

    private static func validDay(_ day: String) -> Bool {
        let b = Array(day.utf8)
        guard b.count == 10, b[4] == 45, b[7] == 45,
              b.enumerated().allSatisfy({ $0.offset == 4 || $0.offset == 7 || (48...57).contains($0.element) }) else { return false }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.isLenient = false
        guard let date = formatter.date(from: day) else { return false }
        return formatter.string(from: date) == day
    }

    private func rawURL(_ path: String, in root: URL, scope: PageScope, index: UInt32) throws -> URL {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "raw", Self.validDay(String(parts[1])),
              parts[2] == Substring(scope.directoryName), parts[3] == Substring("\(index).page") else { throw CoreError.unsafePath }
        let url = root.appendingPathComponent(path).standardizedFileURL
        guard url.path.hasPrefix(root.path + "/") else { throw CoreError.unsafePath }
        try LocalFiles.checkPath(url)
        return url
    }
}
