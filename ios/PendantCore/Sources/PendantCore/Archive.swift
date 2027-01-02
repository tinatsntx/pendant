import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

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
    let local: LocalFiles
    private let files: any DurableFiles
    private let decodeVerified: (LedgerEntry, FlashPage) -> Bool
    private let ackNow: () -> ContinuousClock.Instant
    private let receiptKeyStore: (any ReceiptKeyStore)?
    private let trialConfiguration: AckPlanner.TrialConfiguration
    private let volumeIdentity: (URL) throws -> String
    // Storage offload shares capture's writer lock, path validation and durable file policy.
    let lock = NSRecursiveLock()
    var offloadStore: (any ArchiveCloudStore)?
    private var writer: ArchiveWriterLock?
    private var ledger: Ledger?
    private var closed = false
    private let protectionStateLock = NSLock()
    private var protectedDataFlag: Bool
    private var dataAvailable: Bool
    private var isProtectedDataAvailable: Bool {
        protectionStateLock.withLock { protectedDataFlag }
    }
    private var currentState: ArchiveState = .recovering
    private var checkpoint: (scope: PageScope, oldest: UInt32, index: UInt32)?
    private var ackAuthorization: AckAuthorization?
    private var ackReceiptChallenge: AckReceiptChallenge?
    private var ackReceipt: (receipt: ExportReceipt, hash: String, readBackRoot: URL?)?

    public convenience init(root: URL, backupRoot: URL?, protection: ArchiveProtection = .completeUntilFirstUserAuthentication,
                            protectedDataAvailable: Bool = true) throws {
        try self.init(root: root, backupRoot: backupRoot, local: LocalFiles(protection: protection),
                      protectedDataAvailable: protectedDataAvailable)
    }

    /// `onRecoveredEntry` visits committed entries during recovery. Use the collected entries only if the archive
    /// finishes opening in `.ready`, since recovery can fail after visiting an entry.
    public convenience init(root: URL, backupRoot: URL?, protection: ArchiveProtection = .completeUntilFirstUserAuthentication,
                            protectedDataAvailable: Bool = true,
                            onRecoveredEntry: (LedgerEntry) -> Void) throws {
        try self.init(root: root, backupRoot: backupRoot, local: LocalFiles(protection: protection),
                      protectedDataAvailable: protectedDataAvailable, onRecoveredEntry: onRecoveredEntry)
    }

    init(root: URL, backupRoot: URL?, local: LocalFiles = LocalFiles(), files: (any DurableFiles)? = nil,
         protectedDataAvailable: Bool = true, ackNow: @escaping () -> ContinuousClock.Instant = { .now },
         receiptKeyStore: (any ReceiptKeyStore)? = nil,
         trialConfiguration: AckPlanner.TrialConfiguration = .init(),
         volumeIdentity: @escaping (URL) throws -> String = Archive.localVolumeIdentity,
         onRecoveredEntry: (LedgerEntry) -> Void = { _ in },
         decodeVerified: @escaping (LedgerEntry, FlashPage) -> Bool = { _, _ in false }) throws {
        self.root = root.standardizedFileURL
        self.backupRoot = backupRoot?.standardizedFileURL
        protection = local.protection
        self.local = local
        self.files = files ?? local
        self.decodeVerified = decodeVerified
        self.ackNow = ackNow
        self.receiptKeyStore = receiptKeyStore
        self.trialConfiguration = trialConfiguration
        self.volumeIdentity = volumeIdentity
        dataAvailable = protectedDataAvailable
        protectedDataFlag = protectedDataAvailable
        try LocalFiles.checkPath(self.root)
        if let backup = self.backupRoot {
            try LocalFiles.checkPath(backup)
            guard backup.path != self.root.path, !backup.path.hasPrefix(self.root.path + "/"),
                  !self.root.path.hasPrefix(backup.path + "/") else { throw CoreError.unsafePath }
        }
        try open(onRecoveredEntry: onRecoveredEntry)
    }

    deinit { close() }

    public var state: ArchiveState {
        lock.lock()
        defer { lock.unlock() }
        return currentState
    }

    private var faultURL: URL { root.appendingPathComponent(".fault") }
    private var lastFaultURL: URL { root.appendingPathComponent(".last-fault.txt") }
    private var quarantine: URL { root.appendingPathComponent("quarantine") }
    private var conflicts: URL { root.appendingPathComponent("conflicts") }
    private var unverified: URL { root.appendingPathComponent("unverified") }
    private var reserve: URL { root.appendingPathComponent(".fault-reserve") }
    private var rawLayoutMarker: URL { root.appendingPathComponent("ledger/.raw-layout-v2") }
    private static let rawLayoutVersion = Data("2".utf8)
    private static let rawLayoutFaultPrefix = "rawLayoutMarker:"

    private func open(onRecoveredEntry: (LedgerEntry) -> Void = { _ in }) throws {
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
            let marker: RawLayoutMarker
            do { marker = try readRawLayoutMarker() }
            catch where Self.isAccessError(error as NSError) {
                writeLastFaultNote(kind: "paused-access", error: error)
                currentState = .paused
                return
            }
            if marker == .invalid {
                recordFault(.integrity, detail: Self.rawLayoutFaultPrefix + UUID().uuidString)
                return
            }
            try recoverPendingFiles()
            let recovered = try Ledger(root: root, files: files, local: local, onRecoveredEntry: onRecoveredEntry)
            if marker == .missing {
                try recoverRawRoutes(using: recovered)
                try files.writeOnce(Self.rawLayoutVersion, to: rawLayoutMarker)
            }
            prepareRecordingTimes(using: recovered)
            ledger = recovered
            try prepareReserve()
            currentState = .ready
        } catch CoreError.archiveBusy {
            throw CoreError.archiveBusy
        } catch where protection == .completeUnlessOpen && Self.isAccessError(error as NSError) {
            writeLastFaultNote(kind: "paused-access", error: error)
            checkpoint = nil
            currentState = .paused
        } catch {
            handleFailure(error)
        }
    }

    /// Marks protected data unavailable immediately without blocking on the archive writer lock,
    /// so in-flight or queued operations on a background queue never mistake a lock-time EPERM for an I/O fault.
    public func markProtectedDataUnavailable() {
        protectionStateLock.withLock { protectedDataFlag = false }
    }

    public func setProtectedDataAvailable(_ available: Bool) throws {
        if !available { markProtectedDataUnavailable() }
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { throw CoreError.storageFailure }
        dataAvailable = available
        protectionStateLock.withLock { protectedDataFlag = available }
        if !available {
            ackAuthorization = nil
            ackReceiptChallenge = nil
            ackReceipt = nil
        }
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
        ackReceiptChallenge = nil
        ackReceipt = nil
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

    public var lastFaultDetail: String? {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: lastFaultURL), !data.isEmpty else { return nil }
        let bounded = data.prefix(4096)
        return String(decoding: bounded, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func writeLastFaultNote(kind: String, error: Error) {
        let note = "kind=\(kind) dataAvailable=\(dataAvailable) protectedDataFlag=\(isProtectedDataAvailable) error=\(String(describing: error))\n"
        try? Data(note.utf8).write(to: lastFaultURL, options: [.atomic])
    }

    private func recordFault(_ fault: ArchiveFault, detail: String? = nil, error: Error? = nil) {
        currentState = .faulted(fault)
        checkpoint = nil
        // A fault revokes any live ACK authorization; recovery never revives it.
        ackAuthorization = nil
        ackReceiptChallenge = nil
        ackReceipt = nil
        if let error {
            writeLastFaultNote(kind: "fault:\(fault.rawValue)", error: error)
        }
        let bytes = Data((detail ?? fault.rawValue).utf8)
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

    private static func isAccessError(_ error: NSError) -> Bool {
        if error.domain == NSCocoaErrorDomain &&
            [NSFileReadNoPermissionError, NSFileWriteNoPermissionError].contains(error.code) { return true }
        if error.domain == NSPOSIXErrorDomain && [1, 13].contains(error.code) { return true }
        guard let cause = error.userInfo[NSUnderlyingErrorKey] as? NSError else { return false }
        return isAccessError(cause)
    }

    private func handleFailure(_ error: Error) {
        if case .faulted = currentState { return }
        // An intentionally offloaded page is ineligible as a phone copy. The archive remains usable.
        if error is ArchiveOffloadError { return }
        let failure = error as NSError
        let cause = failure.userInfo[NSUnderlyingErrorKey] as? NSError ?? failure
        if (!dataAvailable || !isProtectedDataAvailable || protection == .completeUnlessOpen) && Self.isAccessError(failure) {
            writeLastFaultNote(kind: "paused-access", error: error)
            checkpoint = nil
            currentState = .paused
        } else if (failure.domain == NSCocoaErrorDomain && failure.code == NSFileWriteOutOfSpaceError) ||
                  (cause.domain == NSPOSIXErrorDomain && cause.code == 28) {
            recordFault(.diskFull, error: error)
        } else if error as? CoreError == .conflict {
            recordFault(.conflictingReplay, error: error)
        } else if error is DecodingError || error as? CoreError == .corruptLedger {
            recordFault(.integrity, error: error)
        } else {
            recordFault(.io, error: error)
        }
    }

    public func retryAfterFreeingSpace() throws {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, dataAvailable, writer != nil, currentState == .faulted(.diskFull) else {
            throw CoreError.storageFailure
        }
        try prepareReserve()
        try preserveFaultMarker()
        ledger = nil
        try open()
    }

    /// Re-opens an archive left in `.faulted(.io)` after preserving its fault marker under `recovery/faults/`.
    /// Runs the full recovery and ledger verification on open, so real corruption or conflicts still fail closed.
    public func retryAfterIOFault() throws {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, dataAvailable, writer != nil, currentState == .faulted(.io) else {
            throw CoreError.storageFailure
        }
        try preserveFaultMarker()
        ledger = nil
        try open()
    }

    private func preserveFaultMarker() throws {
        let marker = root.appendingPathComponent("recovery/faults/\(UUID().uuidString).fault")
        if try LocalFiles.exists(faultURL) {
            try LocalFiles.checkPath(marker.deletingLastPathComponent())
            try LocalFiles.directory(marker.deletingLastPathComponent())
            try FileManager.default.moveItem(at: faultURL, to: marker)
            try LocalFiles.syncDirectory(marker.deletingLastPathComponent())
            try LocalFiles.syncDirectory(root)
        }
    }

    private enum RawLayoutMarker { case missing, invalid, current }

    private func readRawLayoutMarker() throws -> RawLayoutMarker {
        let marker = rawLayoutMarker
        try LocalFiles.checkPath(marker.deletingLastPathComponent())
        guard try LocalFiles.exists(marker) else { return .missing }
        let attributes = try marker.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard attributes.isRegularFile == true, attributes.isSymbolicLink == false,
              attributes.fileSize == Self.rawLayoutVersion.count else { return .invalid }
        return try files.read(marker) == Self.rawLayoutVersion ? .current : .invalid
    }

    /// Reverify the archive under the writer lock before replacing a damaged layout marker.
    public func recoverRawLayoutMarker() throws {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, dataAvailable, writer != nil, currentState == .faulted(.integrity) else {
            throw CoreError.storageFailure
        }
        // A legacy lock or quarantine still blocks opening the archive after marker recovery.
        guard try !LocalFiles.exists(root.appendingPathComponent(".writer-lock")),
              try !LocalFiles.exists(quarantine) || FileManager.default.contentsOfDirectory(atPath: quarantine.path).isEmpty else {
            throw CoreError.storageFailure
        }
        let status = try readRawLayoutMarker()
        let fault = try LocalFiles.exists(faultURL) ? String(decoding: local.read(faultURL), as: UTF8.self) : nil
        let priorID = fault.flatMap { value in
            value.hasPrefix(Self.rawLayoutFaultPrefix)
                ? UUID(uuidString: String(value.dropFirst(Self.rawLayoutFaultPrefix.count))) : nil
        }
        guard priorID != nil || (status == .invalid && (fault == nil || fault == ArchiveFault.integrity.rawValue)) else {
            throw CoreError.storageFailure
        }
        let id = priorID ?? UUID()
        let evidence = root.appendingPathComponent("recovery/raw-layout-v2/\(id.uuidString)")
        try LocalFiles.checkPath(evidence)
        let damaged = evidence.appendingPathComponent("marker")
        let preserved = try LocalFiles.exists(damaged)
        // A resumed replacement must have the damaged marker in this incident's evidence.
        guard preserved == (status != .invalid) else { throw CoreError.storageFailure }

        if priorID == nil {
            // If interrupted before the new fault is durable, the still-invalid marker blocks reopening.
            try preserveFaultMarker()
            try local.writeOnce(Data((Self.rawLayoutFaultPrefix + id.uuidString).utf8), to: faultURL)
        }
        if !preserved {
            try LocalFiles.directory(evidence)
            try FileManager.default.moveItem(at: rawLayoutMarker, to: damaged)
        }
        try LocalFiles.syncDirectory(evidence)
        try LocalFiles.syncDirectory(rawLayoutMarker.deletingLastPathComponent())

        try recoverPendingFiles()
        let recovered = try Ledger(root: root, files: files, local: local, verifyAllLookups: true)
        try recoverRawRoutes(using: recovered, verifySecondCopies: true)
        prepareRecordingTimes(using: recovered)
        try prepareReserve()
        try files.writeOnce(Self.rawLayoutVersion, to: rawLayoutMarker)
        try preserveFaultMarker()
        ledger = recovered
        currentState = .ready
    }

    // The cursor belongs to this recovered ledger only. After relaunch the durable
    // receipts themselves are the checkpoints, independent of segment order.
    private var dateCursor = 0
    private var dateScopes = Set<URL>()
    private var directoriesToSync: [URL] = []
    private var lastDateReceipt: URL?
    private var datesComplete = false

    private func prepareRecordingTimes(using recovered: Ledger) {
        dateCursor = 0
        dateScopes.removeAll()
        directoriesToSync.removeAll()
        lastDateReceipt = nil
        datesComplete = false
        do {
            if try !RecordingTime.backfillComplete(in: root) {
                // An empty archive has no legacy pages. Seal it before live capture
                // so a subsequently lost live receipt can never be reconstructed.
                guard recovered.entryCount == 0 else { return }
                try local.writeBackfillMarker(in: root)
            }
            datesComplete = true
        } catch {
            // Surface marker errors on the first slice, never as an archive fault.
        }
    }

    public var recordingTimeProgress: (done: Int, total: Int, complete: Bool) {
        lock.withLock {
            let total = ledger?.entryCount ?? 0
            return (datesComplete ? total : dateCursor, total, datesComplete)
        }
    }

    /// Run one bounded slice on the serial archive queue. A single page or
    /// durability barrier can exceed the time budget. Never fault capture here.
    public func updateRecordingTimes(shouldYield: () -> Bool = { false }) throws {
        #if canImport(Darwin)
        try autoreleasepool { try updateDateSlice(shouldYield: shouldYield) }
        #else
        try updateDateSlice(shouldYield: shouldYield)
        #endif
    }

    private func updateDateSlice(shouldYield: () -> Bool) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, currentState == .ready, let ledger else { throw CoreError.storageFailure }
        guard !datesComplete else { return }
        let deadline = ContinuousClock.now + .milliseconds(40)
        if dateCursor == 0, try RecordingTime.backfillComplete(in: root) {
            datesComplete = true
            return
        }
        for step in 0..<32 {
            guard !shouldYield(), step == 0 || ContinuousClock.now < deadline else { return }
            guard dataAvailable, isProtectedDataAvailable else { throw POSIXError(.EPERM) }
            if dateCursor < ledger.entryCount {
                try updateDate(ledger.entry(at: dateCursor), ledger: ledger)
                dateCursor += 1
            } else if let scope = directoriesToSync.last {
                // Include directories of receipts found on resume. Bound this
                // stage too, even for archives with thousands of sessions.
                try LocalFiles.checkPath(scope)
                try LocalFiles.syncDirectory(scope)
                directoriesToSync.removeLast()
                dateScopes.remove(scope)
            } else {
                if let lastDateReceipt {
                    try LocalFiles.checkPath(lastDateReceipt)
                    try LocalFiles.finishBackfill(lastReceipt: lastDateReceipt)
                }
                try local.writeBackfillMarker(in: root)
                datesComplete = true
                return
            }
        }
    }

    private func updateDate(_ entry: LedgerEntry, ledger: Ledger) throws {
        let receipt = try RecordingTime.hold(in: root, scope: entry.scope, index: entry.index)
        let directory = receipt.deletingLastPathComponent()
        if !dateScopes.contains(directory) {
            try LocalFiles.checkPath(directory)
            try LocalFiles.directory(directory)
            dateScopes.insert(directory)
            directoriesToSync.append(directory)
        }
        lastDateReceipt = receipt
        if try LocalFiles.exists(receipt) {
            guard try fileType(receipt) == .typeRegular else { throw CoreError.unsafePath }
            let bytes = try local.read(receipt)
            guard bytes != Data([1]), RecordingTime.date(fromReceipt: bytes) == nil else { return }
            // Never infer a positive decision from a torn receipt on resume.
            try local.publishBackfill(Data([1]), to: receipt, replacingTorn: true)
            return
        }
        let decision = try ledger.legacyReceiptTime(entry).map { received in
            RecordingTime.receipt(try legacyPageTimestamp(entry), receivedAt: received)
        } ?? Data([1])
        try local.publishBackfill(decision, to: receipt, replacingTorn: false)
    }

    /// Only page evidence is optional. Unsafe paths, ledger recovery and
    /// decision publication must still stop the migration on failure.
    private func legacyPageTimestamp(_ entry: LedgerEntry) throws -> UInt64? {
        do {
            do {
                let page = FlashPage.trialPage(storageBuffer: try readVerified(entry, in: root))
                guard page.classification != .malformed, page.index == entry.index,
                      page.session == entry.scope.session else { return nil }
                return page.timestampMilliseconds
            } catch ArchiveOffloadError.phoneCopyRequired {
                // Only a verified, entry-matched upload can stand in for local bytes.
                guard let record = try uploadedReceipt(entry), record.classification != .malformed else { return nil }
                return record.timestampMilliseconds
            }
        } catch CoreError.unsafePath {
            throw CoreError.unsafePath
        } catch where Self.isAccessError(error as NSError) {
            throw error
        } catch {
            // readVerified also reports a page hash mismatch as corruptLedger.
            return nil
        }
    }

    private func recoverPendingFiles() throws {
        let recovery = root.appendingPathComponent("recovery/pending")
        var interruptedAges: [URL: [URL]] = [:]
        try LocalFiles.checkPath(root)
        try traversePending(root, relativeParts: []) { item, parts in
            let isTemporary = UUID(uuidString: String(item.lastPathComponent.dropFirst(".pending-".count))) != nil
            if isTemporary, try fileType(item) == .typeRegular {
                let parent = item.deletingLastPathComponent()
                if parts.starts(with: ["offload-index", "raw"]), parts.count == 5 {
                    // An interrupted metadata receipt never authorized removal. Preserve it away from live routes.
                    try preserveRecoveryFile(item, in: root.appendingPathComponent("offload-index/interrupted"))
                    return
                }
                if parts.starts(with: ["storage-freeing", "ages"]), parts.count == 4,
                   PageScope.isDirectoryName(parent.lastPathComponent) {
                    interruptedAges[parent, default: []].append(item)
                    return
                }
                if parts.first == "storage-freeing", parts.count == 2 {
                    try StorageFreeingCoordinator.recoverInterruptedWrite(item)
                    return
                }
                // Unpublished clock receipts are safe to regenerate. The marker
                // is always last, so a partial migration will run again.
                if parts.first == "clock-holds",
                   parts.count == 2 || (parts.count == 3 && PageScope.isDirectoryName(parent.lastPathComponent)) {
                    try LocalFiles.checkPath(item)
                    try FileManager.default.removeItem(at: item)
                    try LocalFiles.syncDirectory(parent)
                    return
                }
                // A missing PC receipt requires a fresh import. A missing mixed-session
                // window witness requires replay before Keeper can count that page.
                if (parts.first == "receipts" && parts.count == 2) ||
                    (parts.first == "windows" && parts.count == 3 && UUID(uuidString: parent.lastPathComponent) != nil) {
                    try LocalFiles.checkPath(item)
                    try FileManager.default.removeItem(at: item)
                    try LocalFiles.syncDirectory(parent)
                    return
                }
            }
            if parts.starts(with: ["ledger", "locations"]) {
                // Only a route write's temporary file belongs in pending recovery.
                guard parts.count == 4, PageScope.isDirectoryName(item.deletingLastPathComponent().lastPathComponent),
                      isTemporary, try fileType(item) == .typeRegular else { throw CoreError.corruptLedger }
            }
            try preserveRecoveryFile(item, in: recovery)
        }
        for (scope, pending) in interruptedAges {
            // The temporary name has no page index. Re-verify this scope's pages from
            // their raw copies and ledger on the next sync, starting their delay there.
            try LocalFiles.checkPath(scope)
            for stamp in try FileManager.default.contentsOfDirectory(at: scope, includingPropertiesForKeys: nil) {
                guard let index = UInt32(stamp.deletingPathExtension().lastPathComponent),
                      stamp.lastPathComponent == "\(index).json" else { continue }
                guard try fileType(stamp) == .typeRegular else { throw CoreError.unsafePath }
                try FileManager.default.removeItem(at: stamp)
            }
            // Keep a retry marker until invalidation is durable, including across a second crash.
            try LocalFiles.syncDirectory(scope)
            for item in pending { try FileManager.default.removeItem(at: item) }
            try LocalFiles.syncDirectory(scope)
        }
    }

    /// Fast POSIX directory scan for `.pending-*` temporaries that skips ObjC `URL` allocation for ordinary files.
    private func traversePending(_ directory: URL, relativeParts: [String],
                                 visitPending: (URL, [String]) throws -> Void) throws {
        var pendingNames: [String] = []
        var subdirs: [String] = []
        do {
            let stream = try LocalFiles.openDirectoryStream(directory)
            defer { closedir(stream) }
            while true {
                errno = 0
                guard let entry = readdir(stream) else {
                    if errno != 0 { throw LocalFiles.posixError() }
                    break
                }
                let cStr = LocalFiles.direntNamePointer(entry)
                if cStr[0] == 46 {
                    if cStr[1] == 0 || (cStr[1] == 46 && cStr[2] == 0) { continue }
                    if strncmp(cStr, ".pending-", 9) == 0 {
                        pendingNames.append(String(cString: cStr))
                        continue
                    }
                }
                let dType = entry.pointee.d_type
                let isDir: Bool
                if dType == UInt8(DT_DIR) {
                    isDir = true
                } else if dType == UInt8(DT_UNKNOWN) {
                    var st = stat()
                    if fstatat(dirfd(stream), cStr, &st, AT_SYMLINK_NOFOLLOW) == 0 {
                        isDir = (st.st_mode & S_IFMT) == S_IFDIR
                    } else {
                        isDir = false
                    }
                } else {
                    isDir = false
                }
                if isDir {
                    let name = String(cString: cStr)
                    if relativeParts.isEmpty && name == "recovery" { continue }
                    subdirs.append(name)
                }
            }
        }
        for name in pendingNames {
            try visitPending(directory.appendingPathComponent(name), relativeParts + [name])
        }
        for name in subdirs {
            try traversePending(directory.appendingPathComponent(name), relativeParts: relativeParts + [name], visitPending: visitPending)
        }
    }

    private func preserveRecoveryFile(_ item: URL, in recovery: URL) throws {
        try LocalFiles.checkPath(item)
        try LocalFiles.checkPath(recovery)
        try LocalFiles.directory(recovery)
        let destination = recovery.appendingPathComponent(UUID().uuidString + "-" + item.lastPathComponent)
        try FileManager.default.moveItem(at: item, to: destination)
        try LocalFiles.syncDirectory(recovery)
        try LocalFiles.syncDirectory(item.deletingLastPathComponent())
    }

    private func traverse(_ directory: URL, visit: (URL, FileManager.DirectoryEnumerator) throws -> Void) throws {
        try LocalFiles.checkPath(directory)
        var traversalError: Error?
        guard let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil,
                                                              options: [], errorHandler: { _, error in
            traversalError = error
            return false
        }) else { throw CoreError.storageFailure }
        for case let item as URL in enumerator { try visit(item, enumerator) }
        if let traversalError { throw traversalError }
    }

    private var rawRoutes: URL { root.appendingPathComponent("ledger/locations") }

    private func routeURL(scopeDirectory: String, index: UInt32) -> URL {
        rawRoutes.appendingPathComponent("\(scopeDirectory)/\(index).path")
    }

    private func recoverRawRoutes(using ledger: Ledger, verifySecondCopies: Bool = false) throws {
        // The M0 migration could miss orphans when Foundation spelled the root differently.
        // Its committed ledger is authoritative even if an orphan is encountered first.
        try verifyExistingRawRoutes(using: ledger)
        let raw = root.appendingPathComponent("raw")
        if try LocalFiles.exists(raw) {
            try LocalFiles.checkPath(raw)
            let days = try FileManager.default.contentsOfDirectory(at: raw, includingPropertiesForKeys: nil)
            // With no existing route, prefer the earliest day for identical copies.
            for day in days.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                guard day.pathExtension != "page" else { throw CoreError.corruptLedger }
                if try fileType(day) == .typeDirectory { try recoverRawPages(in: day, using: ledger) }
            }
        }
        try ledger.forEachEntry { entry in
            if try verifySecondCopies || self.offloadedPage(entry) == nil {
                _ = try self.readVerified(entry, in: self.root)
            }
            if verifySecondCopies {
                _ = try self.secondCopyVerified(entry)
                // M3 persisted these per-page hashes. Check their integrity during repair only.
                let proof = self.root.appendingPathComponent("receipts/pages/\(entry.scope.directoryName)/\(entry.index).hash")
                if try LocalFiles.exists(proof) {
                    guard try self.fileType(proof) == .typeRegular,
                          try self.files.read(proof) == Data(entry.sha256.utf8) else { throw CoreError.corruptLedger }
                }
            }
            let route = self.routeURL(scopeDirectory: entry.scope.directoryName, index: entry.index)
            if try !LocalFiles.exists(route) { try self.files.writeOnce(Data(entry.rawPath.utf8), to: route) }
        }
    }

    private func recoverRawPages(in day: URL, using ledger: Ledger) throws {
        try traverse(day) { item, enumerator in
            guard item.pathExtension == "page" else { return }
            let scope = item.deletingLastPathComponent().lastPathComponent
            guard enumerator.level == 2, PageScope.isDirectoryName(scope),
                  let index = UInt32(item.deletingPathExtension().lastPathComponent) else {
                throw CoreError.corruptLedger
            }
            let relative = "raw/\(day.lastPathComponent)/\(scope)/\(item.lastPathComponent)"
            guard let candidate = try recoveryRawPage(relative, scopeDirectory: scope, index: index) else {
                throw CoreError.corruptLedger
            }
            if let entry = try ledger.entry(scopeDirectory: scope, index: index) {
                if relative != entry.rawPath, try SHA256.hex(files.read(candidate)) != entry.sha256 {
                    throw CoreError.conflict
                }
                return
            }
            let route = routeURL(scopeDirectory: scope, index: index)
            let routeBytes: Data
            if try LocalFiles.exists(route) {
                routeBytes = try files.read(route)
                let routedPath = String(decoding: routeBytes, as: UTF8.self)
                if routedPath != relative {
                    guard let routedPage = try recoveryRawPage(routedPath, scopeDirectory: scope, index: index) else {
                        throw CoreError.corruptLedger
                    }
                    guard try files.read(routedPage) == files.read(candidate) else { throw CoreError.conflict }
                }
            } else {
                routeBytes = Data(relative.utf8)
            }
            // Sync the selected route before publishing the layout marker.
            try files.writeOnce(routeBytes, to: route)
        }
    }

    private func verifyExistingRawRoutes(using ledger: Ledger) throws {
        // Validate the tree before trying to read or write individual routes.
        guard try LocalFiles.exists(rawRoutes) else { return }
        guard try fileType(rawRoutes) == .typeDirectory else { throw CoreError.corruptLedger }
        try traverse(rawRoutes) { item, enumerator in
            if enumerator.level == 1 {
                guard PageScope.isDirectoryName(item.lastPathComponent), try fileType(item) == .typeDirectory else {
                    throw CoreError.corruptLedger
                }
                return
            }
            guard enumerator.level == 2, let index = UInt32(item.deletingPathExtension().lastPathComponent),
                  item.lastPathComponent == "\(index).path", try fileType(item) == .typeRegular else {
                throw CoreError.corruptLedger
            }
            let scope = item.deletingLastPathComponent().lastPathComponent
            let relative = String(decoding: try files.read(item), as: UTF8.self)
            let entry = try ledger.entry(scopeDirectory: scope, index: index)
            guard let candidate = try recoveryRawPage(relative, scopeDirectory: scope, index: index) else {
                if let entry, relative == entry.rawPath, try uploadedReceipt(entry) != nil { return }
                guard entry == nil else { throw CoreError.corruptLedger }
                // Capture publishes the route before the page and commits the ledger last.
                try preserveRecoveryFile(item, in: root.appendingPathComponent("recovery/interrupted-routes"))
                return
            }
            if let entry, relative != entry.rawPath {
                guard try SHA256.hex(files.read(candidate)) == entry.sha256 else { throw CoreError.conflict }
            }
        }
    }

    private func recoveryRawPage(_ path: String, scopeDirectory: String, index: UInt32) throws -> URL? {
        do {
            let page = try rawURL(path, in: root, scopeDirectory: scopeDirectory, index: index)
            if try LocalFiles.exists(page) {
                guard try fileType(page) == .typeRegular else { throw CoreError.corruptLedger }
                return page
            }
            // A dangling symlink in a parent also gives ENOENT for the page.
            var parent = page.deletingLastPathComponent()
            for _ in 0..<3 { // scope, day, and raw directories
                if try LocalFiles.exists(parent), try fileType(parent) != .typeDirectory {
                    throw CoreError.corruptLedger
                }
                parent.deleteLastPathComponent()
            }
            return nil
        } catch CoreError.unsafePath {
            throw CoreError.corruptLedger
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain &&
            error.code == Int(POSIXErrorCode.ENOTDIR.rawValue) {
            throw CoreError.corruptLedger
        }
    }

    private func fileType(_ url: URL) throws -> FileAttributeType? {
        try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
    }

    private func rawLocation(for scope: PageScope, index: UInt32, day: String) throws -> String {
        let route = routeURL(scopeDirectory: scope.directoryName, index: index)
        if try LocalFiles.exists(route) {
            return String(decoding: try files.read(route), as: UTF8.self)
        }
        let path = "raw/\(day)/\(scope.directoryName)/\(index).page"
        try files.writeOnce(Data(path.utf8), to: route)
        return path
    }

    @discardableResult
    public func capture(storageBuffer: Data, scope: PageScope, index: UInt32, day: String) throws -> FlashPage {
        try captureEntry(storageBuffer: storageBuffer, scope: scope, index: index, day: day).page
    }

    @discardableResult
    public func captureEntry(storageBuffer: Data, scope: PageScope, index: UInt32, day: String,
                             receivedAt: Date = Date()) throws -> (page: FlashPage, entry: LedgerEntry) {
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
            let committed: LedgerEntry
            if let previous {
                committed = previous
            } else {
                let classification = page.index == index && page.session == scope.session ? page.classification : .unverified
                let entry = LedgerEntry(scope: scope, index: index, rawPath: path, sha256: hash,
                                        classification: classification, verified: true, backupVerified: backupVerified,
                                        ackable: classification == .audio)
                // Persist the first receipt decision before publishing the entry.
                // A replay, even after a restore, never grants new trust.
                let stamp = FlashPage.trialPage(storageBuffer: storageBuffer).timestampMilliseconds
                let receipt = try RecordingTime.hold(in: root, scope: scope, index: index)
                if try !LocalFiles.exists(receipt) {
                    try local.writeOnce(RecordingTime.receipt(stamp, receivedAt: receivedAt), to: receipt)
                }
                try ledger.append(entry)
                committed = entry
            }
            return (page, committed)
        } catch CoreError.conflict {
            recordFault(.conflictingReplay)
            try files.writeOnce(storageBuffer, to: quarantine.appendingPathComponent("\(UUID().uuidString).page"))
            throw CoreError.conflict
        } catch {
            handleFailure(error)
            throw error
        }
    }

    /// Keeps bytes that cannot enter the verified ledger. A conflict does not prevent
    /// this caller from preserving other envelopes in the current notification.
    public func preserveUnverifiedCapture(_ bytes: Data, index: UInt32, conflictingReplay: Bool) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, writer != nil, bytes.count <= 4 * 1024 * 1024 else { throw CoreError.storageFailure }
        let folder = conflictingReplay ? conflicts : unverified
        let path = "\(index)-\(SHA256.hex(bytes)).page"
        let target = folder.appendingPathComponent(path)
        do {
            try files.writeOnce(bytes, to: target)
        } catch where protection == .completeUnlessOpen && Self.isAccessError(error as NSError) {
            guard try LocalFiles.exists(target),
                  try fileType(target) == .typeRegular,
                  (try FileManager.default.attributesOfItem(atPath: target.path)[.size] as? NSNumber)?.intValue == bytes.count else {
                throw error
            }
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

    private struct AckReceiptChallenge {
        let id = UUID()
        let scope: PageScope
        let indices: ClosedRange<UInt32>
        let issuedAt: ContinuousClock.Instant
    }

    final class AckAuthorization {
        let intent: AckPlanner.Intent
        fileprivate let before: AckPlanner.Status

        fileprivate init(intent: AckPlanner.Intent, before: AckPlanner.Status) {
            self.intent = intent
            self.before = before
        }
    }

    func ackTrialState(readingWith reader: (any DurableFiles)? = nil) throws -> AckPlanner.TrialState {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, currentState == .ready else { throw CoreError.storageFailure }
        let confirmed = try LocalFiles.exists(confirmedAckTrial)
        let abandoned = try LocalFiles.exists(abandonedAckTrial)
        guard try LocalFiles.exists(pendingAckTrial) else {
            guard !confirmed, !abandoned else { throw CoreError.corruptLedger }
            return .none
        }
        let reader = reader ?? files
        let bytes = try reader.read(pendingAckTrial)
        let intent = try JSONDecoder().decode(AckPlanner.Intent.self, from: bytes)
        guard intent.isValid, !(confirmed && abandoned) else { throw CoreError.corruptLedger }
        guard confirmed || abandoned else { return .pending(intent) }
        guard try reader.read(confirmed ? confirmedAckTrial : abandonedAckTrial) == bytes else {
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

    /// Start the receipt exchange before the PC reads the independent raw copy.
    func beginAckTrialReceipt(scope: PageScope, indices: ClosedRange<UInt32>) throws -> UUID {
        lock.lock()
        defer { lock.unlock() }
        guard try ackTrialState() == .none else { throw AckPlanner.Refusal.trialAlreadyRecorded }
        guard try receiptKeyStore?.loadKey()?.count == 32 else { throw AckPlanner.Refusal.receiptUnavailable }
        _ = try PageScope(device: scope.device, session: scope.session, epoch: scope.epoch)
        let challenge = AckReceiptChallenge(scope: scope, indices: indices, issuedAt: ackNow())
        ackReceiptChallenge = challenge
        ackReceipt = nil
        return challenge.id
    }

    func prepareAckTrial(before: AckPlanner.Status, syntheticWindow: ClosedRange<UInt32>,
                         through: UInt32, attestOfflineCopy: Bool = false,
                         download: AckPlanner.Download) throws -> AckAuthorization {
        lock.lock()
        defer { lock.unlock() }
        guard try ackTrialState() == .none else { throw AckPlanner.Refusal.trialAlreadyRecorded }
        try AckPlanner.validate(before, through: through, now: ackNow())
        let state = before.state
        let scope = before.scope
        let indices = state.oldest...through
        let mounted = try reverifyAckPrefix(scope: scope, indices: indices, receipt: ackReceipt?.receipt,
                                            requiredReadBack: ackReceipt?.readBackRoot)
        guard syntheticWindow == state.oldest...state.newest else { throw AckPlanner.Refusal.windowMismatch }
        let suffix = try ackSuffixHashes(scope: scope, indices: (through + 1)...state.newest)
        guard let proof = ackReceipt, hasFreshChallenge(for: proof.receipt),
              proof.receipt.scope == scope, proof.receipt.firstIndex == indices.lowerBound,
              proof.receipt.lastIndex == indices.upperBound else { throw AckPlanner.Refusal.receiptUnavailable }
        var attestation: AckPlanner.Intent.OfflineBackupAttestation?
        if mounted == nil {
            guard attestOfflineCopy, let destination = proof.receipt.destination else {
                throw AckPlanner.Refusal.ownerBackupAttestationRequired
            }
            attestation = .init(destinationID: destination.id, attestedAt: Date())
        }
        let captureID = try verifyAckCapture(connection: before.connectionID, receipt: proof.receipt,
                                             suffix: suffix, download: download)
        let intent = AckPlanner.Intent(scope: scope, oldest: state.oldest, newest: state.newest, upTo: through,
                                      freePages: state.freePages, totalPages: state.totalPages,
                                      proof: .init(connectionID: before.connectionID, statusRequestID: before.requestID,
                                                   suffixHashes: suffix, receiptHash: proof.hash,
                                                   captureRequestID: captureID, readBackPath: mounted?.root.path,
                                                   offlineBackupAttestation: attestation))
        guard try ackTrialState() == .none else { throw AckPlanner.Refusal.trialAlreadyRecorded }
        guard ackReceipt?.hash == proof.hash, hasFreshChallenge(for: proof.receipt) else {
            throw AckPlanner.Refusal.receiptUnavailable
        }
        try AckPlanner.checkFreshness(before, now: ackNow())
        try requireNoRecoveryEvidence()
        try writeAckTrialRecord(JSONEncoder().encode(intent), to: pendingAckTrial)
        let authorization = AckAuthorization(intent: intent, before: before)
        ackAuthorization = authorization
        return authorization
    }

    /// The trusted transport owns the quiescent connection and submits synchronously on it.
    /// It checks the expected connection before encoding and submitting in the same call.
    func performAckTrialWrite(_ authorization: AckAuthorization,
                              download: AckPlanner.Download,
                              readStatus: (UUID) throws -> AckPlanner.Status,
                              activeConnection: () -> UUID?,
                              submit: (_ through: UInt32, _ expectedConnection: UUID) throws -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        guard ackAuthorization === authorization else { throw AckPlanner.Refusal.authorizationUnavailable }
        ackAuthorization = nil
        guard trialConfiguration.firmwareWindowStabilityVerified else {
            throw AckPlanner.Refusal.firmwareWindowStabilityUnverified
        }
        let intent = authorization.intent
        let before = authorization.before
        try checkAckAuthorizationAge(authorization, now: ackNow())
        guard try ackTrialState() == .pending(intent) else { throw AckPlanner.Refusal.noPendingTrial }
        guard let proof = intent.proof, let imported = ackReceipt, proof.receiptHash == imported.hash,
              hasFreshChallenge(for: imported.receipt) else { throw AckPlanner.Refusal.receiptUnavailable }
        let captureID = try verifyAckCapture(connection: before.connectionID, receipt: imported.receipt,
                                             suffix: proof.suffixHashes, download: download)
        guard captureID != proof.captureRequestID else { throw AckPlanner.Refusal.captureMismatch }
        let latest = try freshAckStatus(readStatus)
        guard latest.requestID != before.requestID else { throw AckPlanner.Refusal.statusCorrelationMismatch }
        guard latest.connectionID == before.connectionID, latest.scope == intent.scope,
              latest.state == before.state else { throw AckPlanner.Refusal.statusChanged }
        guard activeConnection() == latest.connectionID else { throw AckPlanner.Refusal.statusChanged }
        guard !closed, dataAvailable else { throw AckPlanner.Refusal.authorizationUnavailable }
        guard try ackTrialState() == .pending(intent) else { throw AckPlanner.Refusal.noPendingTrial }
        let requiredReadBack = proof.readBackPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
        let mounted = try reverifyAckPrefix(scope: intent.scope, indices: intent.oldest...intent.upTo,
                                            receipt: imported.receipt, requiredReadBack: requiredReadBack)
        try requireBackupEvidence(mounted, receipt: imported.receipt, proof: proof)
        let suffix = try ackSuffixHashes(scope: intent.scope, indices: (intent.upTo + 1)...intent.newest)
        guard suffix == proof.suffixHashes else { throw AckPlanner.Refusal.unexpectedObservation }
        let started = ContinuousClock.Instant.now
        let now = ackNow()
        let records = try ackReadBackRecords(intent, receipt: imported.receipt)
        guard try imported.receipt.isAuthenticated(with: receiptKeyStore?.loadKey()), ackReceipt?.hash == imported.hash else {
            throw AckPlanner.Refusal.receiptUnavailable
        }
        // From here to submit, use local reads and the monotonic clock directly.
        guard !closed, currentState == .ready else { throw AckPlanner.Refusal.authorizationUnavailable }
        guard try ackTrialState(readingWith: local) == .pending(intent) else { throw AckPlanner.Refusal.noPendingTrial }
        guard SHA256.hex(try local.read(receiptURL(hash: imported.hash))) == imported.hash else {
            throw AckPlanner.Refusal.receiptUnavailable
        }
        try verifyAckReadBack(records, destination: imported.receipt.destination, mounted: mounted)
        try requireNoRecoveryEvidence()
        let checkedAt = now.advanced(by: started.duration(to: .now))
        try checkAckAuthorizationAge(authorization, now: checkedAt)
        try AckPlanner.checkFreshness(latest, now: checkedAt)
        guard hasFreshChallenge(for: imported.receipt, now: checkedAt) else { throw AckPlanner.Refusal.receiptUnavailable }
        try submit(intent.upTo, latest.connectionID)
    }

    private func checkAckAuthorizationAge(_ authorization: AckAuthorization, now: ContinuousClock.Instant) throws {
        let age = authorization.before.receivedAt.duration(to: now)
        guard age >= .zero, age <= AckPlanner.authorizationLifetime else {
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
                         download: AckPlanner.Download) throws {
        lock.lock()
        defer { lock.unlock() }
        guard case .pending(let intent) = try ackTrialState() else { throw AckPlanner.Refusal.noPendingTrial }
        let after = try freshAckStatus(readStatus)
        try AckPlanner.checkAfterStatus(after, against: intent)
        guard let batch = try correlatedAckDownload(connection: after.connectionID, download: download) else {
            throw AckPlanner.Refusal.unexpectedObservation
        }
        try AckPlanner.checkRedelivery(batch.pages, against: intent)
        let receipt = try intent.proof?.receiptHash.map { try readAckReceipt(hash: $0, intent: intent) }
        let requiredReadBack = intent.proof?.readBackPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
        let mounted = try reverifyAckPrefix(scope: intent.scope, indices: intent.oldest...intent.upTo,
                                            receipt: receipt, requiredReadBack: requiredReadBack)
        if let receipt, let proof = intent.proof { try requireBackupEvidence(mounted, receipt: receipt, proof: proof) }
        guard try ackTrialState() == .pending(intent) else { throw AckPlanner.Refusal.noPendingTrial }
        ackAuthorization = nil
        let pending = try files.read(pendingAckTrial)
        try requireNoRecoveryEvidence()
        try writeAckTrialRecord(pending, to: confirmedAckTrial)
    }

    private func correlatedAckDownload(connection: UUID, download: AckPlanner.Download) throws -> AckPlanner.UnfilteredDownload? {
        let request = UUID()
        let requestedAt = ackNow()
        let batch = try download(connection, request)
        guard batch.connectionID == connection, batch.requestID == request, batch.startedAt >= requestedAt,
              batch.stoppedAt >= batch.startedAt, batch.stoppedAt <= ackNow() else { return nil }
        return batch
    }

    private func verifyAckCapture(connection: UUID, receipt: ExportReceipt, suffix: [UInt32: String],
                                  download: AckPlanner.Download) throws -> UUID {
        guard let prefix = receipt.destination?.pageHashes,
              let batch = try correlatedAckDownload(connection: connection, download: download),
              AckPlanner.matchesDownload(batch.pages, session: receipt.scope.session, count: prefix.count + suffix.count,
                                         hash: { prefix[String($0)] ?? suffix[$0] }) else {
            throw AckPlanner.Refusal.captureMismatch
        }
        return batch.requestID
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

    private func requireNoRecoveryEvidence() throws {
        if try LocalFiles.exists(conflicts) || LocalFiles.exists(unverified) {
            throw AckPlanner.Refusal.boundary(.storageFailure)
        }
    }

    private func evaluate(scope: PageScope, oldest: UInt32, newest: UInt32, full: Bool,
                          verifyCopy: ((LedgerEntry) throws -> Bool)? = nil) -> AckBoundary {
        lock.lock()
        defer { lock.unlock() }
        if currentState == .paused { return .blocked(.protectedData) }
        guard !closed, currentState == .ready, let ledger else { return .blocked(.storageFailure) }
        do {
            try requireNoRecoveryEvidence()
            _ = try PageScope(device: scope.device, session: scope.session, epoch: scope.epoch)
            try ledger.validateSegmentLengths()
            let start = checkpoint.flatMap { $0.scope == scope && $0.oldest == oldest && !full ? $0.index : nil }
            let result = try AckBoundary.evaluate(scope: scope, oldest: oldest, newest: newest, checkpoint: start,
                                                  issueToken: full) { index in
                guard let entry = try ledger.entry(scope, index) else { return .missing(index) }
                // Coverage can reuse historical verification. Issuing a token still runs every live check below.
                if let page = try offloadedPage(entry) {
                    guard !full else { return .missing(index) }
                    guard page.strictClassification == entry.classification, entry.classification == .audio else {
                        return .unsafePage(index, entry.classification)
                    }
                    guard let backupRoot else { return .backupUnavailable(index) }
                    let path = try rawURL(entry.rawPath, in: backupRoot, scope: entry.scope, index: index)
                    guard try LocalFiles.exists(path) else { return .backupUnavailable(index) }
                    _ = try readVerified(entry, in: backupRoot)
                    return page.decodeVerified ? nil : .decodeUnverified(index)
                }
                let raw = try readVerified(entry, in: root)
                let page = FlashPage(storageBuffer: raw)
                guard page.index == index, page.session == scope.session, page.classification == entry.classification,
                      entry.classification == .audio || AckBoundary.approvedNonAudioClasses.contains(entry.classification) else {
                    return .unsafePage(index, entry.classification)
                }
                let copyVerified = try verifyCopy?(entry) ?? secondCopyVerified(entry)
                guard copyVerified else { return .backupUnavailable(index) }
                guard entry.classification != .audio || decodeVerified(entry, page) else { return .decodeUnverified(index) }
                return nil
            }
            // Verification callbacks can preserve additional evidence under the recursive writer lock.
            try requireNoRecoveryEvidence()
            if verifyCopy == nil { checkpoint = result.verifiedThrough.map { (scope, oldest, $0) } }
            return result
        } catch AckPlanner.Refusal.boundary(let block) {
            return .blocked(block)
        } catch is ArchiveOffloadError {
            return .blocked(.storageFailure)
        } catch {
            handleFailure(error)
            return .blocked(currentState == .paused ? .protectedData : .storageFailure)
        }
    }

    public func committedEntry(scope: PageScope, index: UInt32) throws -> LedgerEntry? {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, let ledger else { throw CoreError.storageFailure }
        return try ledger.entry(scope, index)
    }

    /// Verifies an already-committed primary copy on disk, or durably restores it if missing.
    public func verifyOrRestorePrimary(_ bytes: Data, for entry: LedgerEntry) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, writer != nil, let ledger,
              currentState == .ready || (currentState == .paused && protection == .completeUnlessOpen),
              bytes.count <= 4 * 1024 * 1024, SHA256.hex(bytes) == entry.sha256 else { throw CoreError.storageFailure }
        var lockedUnlessOpen = (!dataAvailable || !isProtectedDataAvailable || currentState == .paused)
            && protection == .completeUnlessOpen
        do {
            if lockedUnlessOpen {
                guard try ledger.hasLookup(entry.scope, entry.index) else { throw CoreError.corruptLedger }
            } else {
                do {
                    guard try ledger.entry(entry.scope, entry.index) == entry else { throw CoreError.corruptLedger }
                } catch where protection == .completeUnlessOpen && Self.isAccessError(error as NSError) {
                    // iOS can enforce Class B protection before protectedDataWillBecomeUnavailable updates our flags.
                    // The incoming bytes already matched entry.sha256 above; fall back to locked metadata verification.
                    lockedUnlessOpen = true
                    guard try ledger.hasLookup(entry.scope, entry.index) else { throw CoreError.corruptLedger }
                }
            }
            let primary = try rawURL(entry.rawPath, in: root, scope: entry.scope, index: entry.index)
            if try LocalFiles.exists(primary) {
                let attributes = try FileManager.default.attributesOfItem(atPath: primary.path)
                guard attributes[.type] as? FileAttributeType == .typeRegular,
                      (attributes[.size] as? NSNumber)?.intValue == bytes.count else { throw CoreError.conflict }
                if !lockedUnlessOpen {
                    do {
                        guard try files.read(primary) == bytes else { throw CoreError.conflict }
                    } catch where protection == .completeUnlessOpen && Self.isAccessError(error as NSError) {
                        // Class B key evicted between lookup read and raw read; regular file + exact size + SHA-256
                        // match are already verified above.
                    }
                }
            } else {
                try files.writeOnce(bytes, to: primary)
            }
        } catch let fault as CoreError where fault == .conflict || fault == .corruptLedger {
            recordFault(.integrity)
            try files.writeOnce(bytes, to: quarantine.appendingPathComponent("\(entry.index)-\(entry.sha256).page"))
            throw CoreError.corruptLedger
        } catch {
            handleFailure(error)
            throw error
        }
    }

    /// Read the committed route under the archive lock, including path and digest checks.
    public func verifiedPrimary(_ entry: LedgerEntry) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, let ledger, try ledger.entry(entry.scope, entry.index) == entry else {
            throw CoreError.storageFailure
        }
        do {
            if try offloadedPage(entry) != nil { return try resolveCloudPage(entry) }
            return try readVerified(entry, in: root)
        }
        catch CoreError.corruptLedger { recordFault(.integrity); throw CoreError.corruptLedger }
    }

    /// Verify a local primary for early inspection without recording a fault or requesting an offloaded copy.
    /// Confirmed ingestion handles either failure in arrival order.
    public func inspectLocalPrimary(_ entry: LedgerEntry) throws -> Data {
        try lock.withLock {
            guard !closed, let ledger, try ledger.entry(entry.scope, entry.index) == entry else {
                throw CoreError.storageFailure
            }
            return try readVerified(entry, in: root)
        }
    }

    private func readVerified(_ entry: LedgerEntry, in directory: URL, using reader: (any DurableFiles)? = nil) throws -> Data {
        let url = try rawURL(entry.rawPath, in: directory, scope: entry.scope, index: entry.index)
        if directory == root, try !LocalFiles.exists(url), try uploadedReceipt(entry) != nil {
            throw ArchiveOffloadError.phoneCopyRequired(entry.index)
        }
        let bytes = try (reader ?? files).read(url)
        guard SHA256.hex(bytes) == entry.sha256 else { throw CoreError.corruptLedger }
        return bytes
    }

    private func independentCopyHash(_ entry: LedgerEntry, in mounted: AckReadBack? = nil, final: Bool = false) throws -> String? {
        guard let directory = mounted?.root ?? backupRoot else { return nil }
        let path = try rawURL(entry.rawPath, in: directory, scope: entry.scope, index: entry.index)
        guard try LocalFiles.exists(path) else { return nil }
        let primary = try rawURL(entry.rawPath, in: root, scope: entry.scope, index: entry.index)
        let source = try FileManager.default.attributesOfItem(atPath: primary.path)
        let copy = try FileManager.default.attributesOfItem(atPath: path.path)
        guard copy[.type] as? FileAttributeType == .typeRegular,
              let sourceDevice = source[.systemNumber] as? NSNumber, let sourceInode = source[.systemFileNumber] as? NSNumber,
              let copyDevice = copy[.systemNumber] as? NSNumber, let copyInode = copy[.systemFileNumber] as? NSNumber,
              sourceDevice != copyDevice || sourceInode != copyInode else { return nil }
        if let mounted {
            let identify = final ? Self.localVolumeIdentity : volumeIdentity
            if try identify(path) != mounted.volume { return nil }
        }
        return SHA256.hex(try (final ? local : files).read(path))
    }

    private func secondCopyVerified(_ entry: LedgerEntry, in mounted: AckReadBack? = nil, final: Bool = false) throws -> Bool {
        guard let digest = try independentCopyHash(entry, in: mounted, final: final) else { return false }
        guard digest == entry.sha256 else { throw CoreError.corruptLedger }
        return true
    }

    @discardableResult
    private func reverifyAckPrefix(scope: PageScope, indices: ClosedRange<UInt32>, receipt: ExportReceipt?,
                                   requiredReadBack: URL? = nil) throws -> AckReadBack? {
        let destination = receipt?.destination
        let mounted = try destination.flatMap { try checkAckDestination($0, requiredReadBack: requiredReadBack) }
        let boundary = evaluate(scope: scope, oldest: indices.lowerBound, newest: indices.upperBound, full: true) { entry in
            if let destination {
                guard destination.pageHashes[String(entry.index)] == entry.sha256 else { return false }
                return try mounted == nil || self.secondCopyVerified(entry, in: mounted)
            }
            return try self.secondCopyVerified(entry)
        }
        if let block = boundary.blockedBy { throw AckPlanner.Refusal.boundary(block) }
        guard boundary.token?.upTo == indices.upperBound else { throw AckPlanner.Refusal.incompleteBoundary }
        return mounted
    }

    private func requireBackupEvidence(_ mounted: AckReadBack?, receipt: ExportReceipt, proof: AckPlanner.Intent.Proof) throws {
        guard mounted != nil || proof.offlineBackupAttestation?.destinationID == receipt.destination?.id,
              receipt.destination != nil else { throw AckPlanner.Refusal.ownerBackupAttestationRequired }
    }

    private func ackReadBackRecords(_ intent: AckPlanner.Intent, receipt: ExportReceipt) throws -> [LedgerEntry] {
        guard !closed, currentState == .ready, let ledger, let proof = intent.proof else {
            throw AckPlanner.Refusal.authorizationUnavailable
        }
        return try (intent.oldest...intent.newest).map { index in
            let expected = index <= intent.upTo ? receipt.destination?.pageHashes[String(index)] : proof.suffixHashes[index]
            guard let expected, let entry = try ledger.entry(intent.scope, index), entry.sha256 == expected else {
                throw CoreError.corruptLedger
            }
            return entry
        }
    }

    private func verifyAckReadBack(_ records: [LedgerEntry], destination: ExportReceipt.Destination?,
                                   mounted: AckReadBack?) throws {
        let finalMount: AckReadBack?
        if let mounted, let destination {
            let volume = try Self.localVolumeIdentity(mounted.root)
            guard volume == mounted.localVolume else { throw CoreError.storageFailure }
            try checkDestinationMarker(destination.id, in: mounted.root, onVolume: volume, final: true)
            finalMount = .init(root: mounted.root, volume: volume, localVolume: volume)
        } else {
            // A destination which appeared since the earlier checks requires a fresh preflight.
            guard try visibleAckDestination(destination) == nil else { throw CoreError.storageFailure }
            finalMount = nil
        }
        for entry in records {
            _ = try readVerified(entry, in: root, using: local)
            if let finalMount, destination?.pageHashes[String(entry.index)] != nil,
               try !secondCopyVerified(entry, in: finalMount, final: true) {
                throw AckPlanner.Refusal.boundary(.backupUnavailable(entry.index))
            }
        }
    }

    static func localVolumeIdentity(_ directory: URL) throws -> String {
        guard let device = try FileManager.default.attributesOfItem(atPath: directory.path)[.systemNumber] as? NSNumber else {
            throw CoreError.storageFailure
        }
        return "posix:\(device.uint64Value)"
    }

    private struct AckReadBack {
        let root: URL
        let volume: String
        let localVolume: String
    }

    private func visibleAckDestination(_ destination: ExportReceipt.Destination?) throws -> URL? {
        guard let path = destination?.path, path.hasPrefix("/") else { return nil }
        let directory = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        return try LocalFiles.exists(directory) ? directory : nil
    }

    private func checkAckDestination(_ destination: ExportReceipt.Destination, requiredReadBack: URL? = nil) throws -> AckReadBack? {
        guard let volume = destination.volumeIdentity, let path = destination.path else { throw CoreError.malformed }
        if path.hasPrefix("/") {
            let observed = URL(fileURLWithPath: path).standardizedFileURL.path
            guard volume.hasPrefix("posix:"), UInt64(volume.dropFirst("posix:".count)) != nil,
                  observed != "/", observed != root.path, !observed.hasPrefix(root.path + "/"),
                  !root.path.hasPrefix(observed + "/") else { throw CoreError.malformed }
        } else {
            let absoluteWindowsPath = path.range(of: #"^[A-Za-z]:[\\/]"#, options: .regularExpression) != nil
            guard absoluteWindowsPath, volume.hasPrefix("windows:"),
                  UUID(uuidString: String(volume.dropFirst("windows:".count))) != nil else { throw CoreError.malformed }
        }
        let phoneVolume = try volumeIdentity(root)
        let visible = try requiredReadBack ?? backupRoot ?? visibleAckDestination(destination)
        // A "posix:" identity is a raw st_dev that means something only on the host that
        // measured it, so a Mac's number can equal the phone's by chance. Compare it with the
        // phone's own volume only when the phone can see the destination, or when the identity
        // is a volume UUID that is unique across hosts.
        if visible != nil || volume.hasPrefix("windows:") {
            guard volume != phoneVolume else { throw CoreError.malformed }
        }
        guard let directory = visible else { return nil }
        try LocalFiles.checkPath(directory)
        let mountedVolume = try volumeIdentity(directory)
        guard mountedVolume != phoneVolume else { throw CoreError.malformed }
        try checkDestinationMarker(destination.id, in: directory, onVolume: mountedVolume)
        return .init(root: directory, volume: mountedVolume, localVolume: try Self.localVolumeIdentity(directory))
    }

    private func checkDestinationMarker(_ id: UUID, in directory: URL, onVolume volume: String? = nil, final: Bool = false) throws {
        let marker = directory.appendingPathComponent(".pendant-destination-id")
        guard try LocalFiles.exists(marker),
              UUID(uuidString: String(decoding: try (final ? local : files).read(marker), as: UTF8.self)
                  .trimmingCharacters(in: .whitespacesAndNewlines)) == id else { throw CoreError.malformed }
        let identify = final ? Self.localVolumeIdentity : volumeIdentity
        if let volume, try identify(marker) != volume { throw CoreError.malformed }
    }

    private func hasFreshChallenge(for receipt: ExportReceipt, now: ContinuousClock.Instant? = nil) -> Bool {
        guard let challenge = ackReceiptChallenge, receipt.version == ExportReceipt.durableVersion, receipt.challenge == challenge.id,
              receipt.scope == challenge.scope, receipt.firstIndex == challenge.indices.lowerBound,
              receipt.lastIndex == challenge.indices.upperBound else { return false }
        let age = challenge.issuedAt.duration(to: now ?? ackNow())
        return age >= .zero && age <= AckPlanner.receiptLifetime
    }

    private func receiptURL(hash: String) -> URL { root.appendingPathComponent("receipts/\(hash).json") }

    private func readAckReceipt(hash: String, intent: AckPlanner.Intent) throws -> ExportReceipt {
        let bytes = try files.read(receiptURL(hash: hash))
        let receipt = try JSONDecoder().decode(ExportReceipt.self, from: bytes)
        guard SHA256.hex(bytes) == hash, receipt.challenge != nil,
              try receipt.isAuthenticated(with: receiptKeyStore?.loadKey()), receipt.scope == intent.scope,
              receipt.firstIndex == intent.oldest, receipt.lastIndex == intent.upTo else { throw CoreError.corruptLedger }
        return receipt
    }

    public func importReceipt(_ receipt: ExportReceipt) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, currentState == .ready, let ledger else { throw CoreError.storageFailure }
        _ = try PageScope(device: receipt.scope.device, session: receipt.scope.session, epoch: receipt.scope.epoch)
        guard let destination = receipt.destination,
              receipt.firstIndex <= receipt.lastIndex,
              UInt64(destination.pageHashes.count) == UInt64(receipt.lastIndex) - UInt64(receipt.firstIndex) + 1 else {
            throw CoreError.malformed
        }
        let age = Date().timeIntervalSince1970 - Double(destination.verifiedAt)
        guard (0...300).contains(age) else { throw CoreError.malformed }
        let checkReadableCopy: Bool
        let mounted: AckReadBack?
        switch receipt.version {
        case 2:
            guard let backupRoot else { throw CoreError.malformed }
            try checkDestinationMarker(destination.id, in: backupRoot)
            checkReadableCopy = true
            mounted = nil
        case ExportReceipt.durableVersion:
            guard hasFreshChallenge(for: receipt), try receipt.isAuthenticated(with: receiptKeyStore?.loadKey()) else {
                throw CoreError.malformed
            }
            let previousReadBack = ackReceipt?.receipt == receipt ? ackReceipt?.readBackRoot : nil
            mounted = try checkAckDestination(destination, requiredReadBack: previousReadBack)
            checkReadableCopy = mounted != nil
        default:
            throw CoreError.malformed
        }
        let indices = receipt.firstIndex...receipt.lastIndex
        do {
            var digest = ExportReceipt.start(receipt.scope, first: receipt.firstIndex, last: receipt.lastIndex)
            for index in indices {
                guard let entry = try ledger.entry(receipt.scope, index) else { throw CoreError.malformed }
                _ = try readVerified(entry, in: root)
                guard let hash = destination.pageHashes[String(index)], hash == entry.sha256,
                      try !checkReadableCopy || independentCopyHash(entry, in: mounted) == hash else {
                    throw CoreError.malformed
                }
                digest = ExportReceipt.extend(digest, index: index, sha256: hash)
            }
            guard digest == receipt.rangeHash else { throw CoreError.malformed }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let bytes = try encoder.encode(receipt)
            let hash = SHA256.hex(bytes)
            try files.writeOnce(bytes, to: receiptURL(hash: hash))
            if receipt.version == ExportReceipt.durableVersion { ackReceipt = (receipt, hash, mounted?.root) }
        } catch CoreError.malformed {
            // A gap or mismatched range digest means the incoming receipt is invalid.
            throw CoreError.malformed
        } catch let error as ArchiveOffloadError {
            throw error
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

    /// Only the exact bytes of the last valid calendar day can be reused.
    /// No URL, file attribute, page or integrity decision is cached. The lock
    /// covers both the formatter and the last day across archive readers.
    private final class DayValidator: @unchecked Sendable {
        private let lock = NSLock()
        private let formatter = DateFormatter()
        private var last: String?

        init() {
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "yyyy-MM-dd"
            formatter.isLenient = false
        }

        func accepts(_ day: String) -> Bool {
            guard day.utf8.count == 10 else { return false }
            return lock.withLock {
                if let last, last.utf8.elementsEqual(day.utf8) { return true }
                let b = Array(day.utf8)
                guard b[4] == 45, b[7] == 45,
                      b.enumerated().allSatisfy({ $0.offset == 4 || $0.offset == 7 || (48...57).contains($0.element) }),
                      let date = formatter.date(from: day), formatter.string(from: date) == day else { return false }
                last = day
                return true
            }
        }
    }

    private static let dayValidator = DayValidator()
    private static func validDay(_ day: String) -> Bool { dayValidator.accepts(day) }

    func rawURL(_ path: String, in root: URL, scope: PageScope, index: UInt32) throws -> URL {
        try rawURL(path, in: root, scopeDirectory: scope.directoryName, index: index)
    }

    func verifiedDecodeBeforeOffload(_ entry: LedgerEntry, page: FlashPage) -> Bool {
        entry.classification == .audio && page.index == entry.index && page.session == entry.scope.session
            && page.classification == .audio && decodeVerified(entry, page)
    }

    private func rawURL(_ path: String, in root: URL, scopeDirectory: String, index: UInt32) throws -> URL {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "raw", Self.validDay(String(parts[1])),
              !scopeDirectory.isEmpty, scopeDirectory.utf8.allSatisfy({
                  (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45
              }), parts[2] == Substring(scopeDirectory), parts[3] == Substring("\(index).page") else { throw CoreError.unsafePath }
        let url = root.appendingPathComponent(path).standardizedFileURL
        guard url.path.hasPrefix(root.path + "/") else { throw CoreError.unsafePath }
        try LocalFiles.checkPath(url)
        return url
    }

    /// Cold-launch read for a short, local transcript excerpt. No archive
    /// writer, recovery, route repair, cloud access or raw audio is exposed.
    /// Construct and use this reader on one worker only. Never use its result
    /// to establish archive health, background work or storage eligibility.
    public final class TranscriptPageReader {
        private let root: URL
        private typealias Folder = ArchiveReadDirectory
        private let dates: RecordingTime.ReceiptReader
        private let ledger: Folder
        private let raw: Folder
        private var active: (scope: PageScope, lookup: Folder, route: Folder)?
        private var audioDay: (scope: PageScope, day: String, folder: Folder)?
        private var budget = 32 * 1024 * 1024

        public init(in root: URL) throws {
            try LocalFiles.checkPath(root)
            guard try RecordingTime.backfillComplete(in: root),
                  let base = Folder(root.path), let ledger = Folder("ledger", in: base),
                  let raw = Folder("raw", in: base), let dates = RecordingTime.ReceiptReader(in: root)
            else { throw CoreError.storageFailure }
            self.root = root
            self.dates = dates
            self.ledger = ledger
            self.raw = raw
            try checkMarkers()
        }

        public func checkMarkers() throws {
            guard try !LocalFiles.exists(root.appendingPathComponent(".fault")),
                  try !LocalFiles.exists(root.appendingPathComponent(".writer-lock")),
                  try RecordingTime.backfillComplete(in: root),
                  try ledger.contents(".raw-layout-v2", maximum: 16) == Archive.rawLayoutVersion
                  else { throw CoreError.storageFailure }
            let quarantine = root.appendingPathComponent("quarantine")
            if try LocalFiles.exists(quarantine) {
                try LocalFiles.checkPath(quarantine)
                guard try FileManager.default.contentsOfDirectory(atPath: quarantine.path).isEmpty else {
                    throw CoreError.storageFailure
                }
            }
        }

        public func audio(scope: PageScope, index: UInt32) throws -> (entry: LedgerEntry, milliseconds: UInt64, packets: Int) {
            try Task.checkCancellation()
            if active?.scope != scope {
                guard try PageScope(device: scope.device, session: scope.session, epoch: scope.epoch) == scope,
                      let entries = Folder("index", in: ledger), let locations = Folder("locations", in: ledger),
                      let lookup = Folder(scope.directoryName, in: entries),
                      let route = Folder(scope.directoryName, in: locations) else { throw CoreError.unsafePath }
                active = (scope, lookup, route)
            }
            guard let active else { throw CoreError.storageFailure }
            let lookup = "\(index).json", route = "\(index).path"
            let pointer = try active.lookup.contents(lookup, maximum: Ledger.maximumRecordSize)
            let entry = try Ledger.previewEntry(pointer, in: ledger, scope: scope, index: index)
            let routeBytes = Data(entry.rawPath.utf8)
            guard try active.route.contents(route, maximum: 512) == routeBytes else { throw CoreError.corruptLedger }

            // Use only independently validated path components. Validate each
            // different day once and compare the complete path for every page.
            let parts = entry.rawPath.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 4 else { throw CoreError.unsafePath }
            let day = String(parts[1])
            if audioDay?.scope != scope || audioDay?.day != day {
                guard Archive.validDay(day), let dated = Folder(day, in: raw),
                      let folder = Folder(scope.directoryName, in: dated) else { throw CoreError.unsafePath }
                audioDay = (scope, day, folder)
            }
            guard let audioDay, routeBytes.elementsEqual("raw/\(audioDay.day)/\(scope.directoryName)/\(index).page".utf8)
            else { throw CoreError.unsafePath }
            let bytes = try audioDay.folder.contents("\(index).page", maximum: min(budget, 4 * 1024 * 1024))
            budget -= bytes.count
            guard SHA256.hex(bytes) == entry.sha256 else { throw CoreError.corruptLedger }
            let page = index == 0 ? FlashPage.trialPage(storageBuffer: bytes) : FlashPage(storageBuffer: bytes)
            guard page.index == index, page.session == scope.session, page.classification == .audio,
                  !page.frames.isEmpty, let stamp = page.timestampMilliseconds,
                  dates.trustedDate(scope: scope, index: index) == Date(timeIntervalSince1970: Double(stamp) / 1000),
                  try active.lookup.contents(lookup, maximum: Ledger.maximumRecordSize) == pointer,
                  try active.route.contents(route, maximum: 512) == routeBytes else { throw CoreError.corruptLedger }
            return (entry, stamp, page.frames.count)
        }
    }
}

// MARK: Keeper phone-copy authorization

extension Archive {
    func requirePhoneArchiveHealthy() throws {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, dataAvailable, currentState == .ready, writer != nil, let ledger,
              try !LocalFiles.exists(faultURL), try ackTrialDisposition() != .pending else {
            throw StorageFreeingError.unavailable
        }
        if try LocalFiles.exists(conflicts) || LocalFiles.exists(unverified) || LocalFiles.exists(root.appending(path: "recovery/pending")) {
            throw StorageFreeingError.evidence
        }
        for folder in ["quarantine", "recovery/ledger",
                       "evidence-inventory/conflicts", "evidence-inventory/unverified"] {
            let path = root.appending(path: folder)
            if try LocalFiles.exists(path) {
                try LocalFiles.checkPath(path)
                guard try fileType(path) == .typeDirectory,
                      try FileManager.default.contentsOfDirectory(atPath: path.path).isEmpty else {
                    throw StorageFreeingError.evidence
                }
            }
        }
        try ledger.validateSegmentLengths()
    }

    func verifyPhoneCopiesForEnabling(confirmedThrough: [PageScope: UInt32]) throws {
        lock.lock()
        defer { lock.unlock() }
        try requirePhoneArchiveHealthy()
        do {
            try forEachEntry { entry in
                // Pages already confirmed removed on this exact recorder/session/epoch
                // cannot enter another ACK. A valid Drive receipt explains their missing phone file.
                if let prior = confirmedThrough[entry.scope], entry.index <= prior,
                   try offloadedPage(entry) != nil { return }
                _ = try readVerified(entry, in: root, using: local)
                if backupRoot != nil, try !secondCopyVerified(entry, final: true) { throw CoreError.corruptLedger }
            }
        } catch { handleFailure(error); throw error }
        try requirePhoneArchiveHealthy()
    }

    /// Establishes age only on the first verified observation of these file incarnations.
    /// A restore/replacement starts a new delay, including on legacy captures without a stamp.
    func verifyPhoneSlice(_ indices: ClosedRange<UInt32>, status: StorageFreeingStatus, hashes: [UInt32: String],
                          policy: PhoneStoragePolicy, date: () -> Date, uptime: () -> TimeInterval,
                          decode: (FlashPage) -> Bool) throws -> UInt32? {
        lock.lock()
        defer { lock.unlock() }
        try requirePhoneArchiveHealthy()
        var firstYoung: UInt32?
        do {
            for index in indices {
                let mature = try checkPhoneIndex(index, scope: status.scope, hashes: hashes, policy: policy,
                                                 establishAge: true, date: date, uptime: uptime, decode: decode)
                if !mature, firstYoung == nil { firstYoung = index }
            }
        } catch let error as StorageFreeingError { throw error }
        catch { handleFailure(error); throw error }
        try requirePhoneArchiveHealthy()
        return firstYoung
    }

    private func checkPhoneIndex(_ index: UInt32, scope: PageScope, hashes: [UInt32: String],
                                 policy: PhoneStoragePolicy, establishAge: Bool, date: () -> Date,
                                 uptime: () -> TimeInterval, decode: (FlashPage) -> Bool) throws -> Bool {
        guard let entry = try ledger?.entry(scope, index) else { throw StorageFreeingError.missingPage(index) }
        guard hashes[index] == entry.sha256 else { throw StorageFreeingError.unexpectedBatch }
        return try verifyPhonePage(entry, policy: policy, establishAge: establishAge,
                                   date: date, uptime: uptime, decode: decode)
    }

    private func verifyPhonePage(_ entry: LedgerEntry, policy: PhoneStoragePolicy, establishAge: Bool,
                                 date: () -> Date, uptime: () -> TimeInterval,
                                 decode: (FlashPage) -> Bool) throws -> Bool {
        let file = try rawURL(entry.rawPath, in: root, scope: entry.scope, index: entry.index)
        if try offloadedPage(entry) != nil { throw StorageFreeingError.missingPage(entry.index) }
        let primary = try PhoneAge.FileIdentity(file)
        let backup = try backupRoot.map { directory in
            try PhoneAge.FileIdentity(rawURL(entry.rawPath, in: directory, scope: entry.scope, index: entry.index))
        }
        let bytes = try readVerified(entry, in: root, using: local)
        let page = FlashPage(storageBuffer: bytes)
        guard entry.verified, entry.ackable, entry.classification == .audio, page.classification == .audio,
              page.index == entry.index, page.session == entry.scope.session else {
            throw StorageFreeingError.unsafePage(entry.index)
        }
        if backupRoot != nil, try !secondCopyVerified(entry, final: true) {
            throw StorageFreeingError.unsafePage(entry.index)
        }
        let stamp = root.appending(path: "storage-freeing/ages/\(entry.scope.directoryName)/\(entry.index).json")
        if try LocalFiles.exists(stamp) {
            let age = try JSONDecoder().decode(PhoneAge.self, from: local.read(stamp))
            if age.primary == primary, age.backup == backup, age.hash == entry.sha256 {
                return age.isOldEnough(at: date(), uptime: uptime(), minimum: policy.minimumAge)
            }
        }
        guard establishAge else { throw StorageFreeingError.noLongerEligible }
        guard decode(page) else { throw StorageFreeingError.unsafePage(entry.index) }
        // Prove durability on upgrade even for files written by an older Keeper.
        try local.writeOnce(bytes, to: file)
        if let backupRoot {
            let copy = try rawURL(entry.rawPath, in: backupRoot, scope: entry.scope, index: entry.index)
            try local.writeOnce(bytes, to: copy)
        }
        let age = PhoneAge(primary: primary, backup: backup, hash: entry.sha256, verified: date(), uptime: uptime())
        try LocalFiles.directory(stamp.deletingLastPathComponent())
        try DurableReplacement.write(JSONEncoder().encode(age), to: stamp, protection: .completeFileProtection)
        return false
    }

    /// Re-read the deletion prefix and retained margin under the capture writer lock. The callback
    /// must synchronously submit on its still-quiescent connection before it returns.
    func reverifyBoundary(status: StorageFreeingStatus, hashes: [UInt32: String], through: UInt32,
                          expires: ContinuousClock.Instant,
                          policy: PhoneStoragePolicy, date: () -> Date, uptime: () -> TimeInterval,
                          write: (AckBoundary.Token) throws -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        guard through >= status.state.oldest, through < status.state.newest else {
            throw StorageFreeingError.changedWindow
        }
        try requirePhoneArchiveHealthy()
        guard status.state.newest - through >= policy.margin,
              UInt64(hashes.count) == UInt64(status.state.newest - status.state.oldest) + 1 else {
            throw StorageFreeingError.changedWindow
        }
        let grant = AckBoundary.Grant(connection: status.connection, expires: min(expires, status.received.advanced(by: AckPlanner.statusLifetime)))
        let boundary: AckBoundary
        do {
            func recheck(_ index: UInt32) throws -> Bool {
                try status.requireFresh(since: status.received)
                return try checkPhoneIndex(index, scope: status.scope, hashes: hashes, policy: policy,
                                    establishAge: false, date: date, uptime: uptime, decode: { _ in false })
            }
            // The complete batch was checked during planning. Check the retained margin
            // and every page subject to this write again on the fresh OFF status.
            let marginStart = status.state.newest - policy.margin + 1
            for index in marginStart...status.state.newest { _ = try recheck(index) }
            boundary = try AckBoundary.evaluate(scope: status.scope, oldest: status.state.oldest, newest: through,
                                                checkpoint: nil, issueToken: true, grant: grant) { index in
                guard try recheck(index) else { throw StorageFreeingError.noLongerEligible }
                return nil
            }
        } catch let error as StorageFreeingError { throw error }
        catch { handleFailure(error); throw error }
        try requirePhoneArchiveHealthy()
        try status.requireFresh(since: status.received)
        guard ContinuousClock.now < expires else { throw StorageFreeingError.staleStatus }
        guard let token = boundary.token, token.upTo == through else { throw StorageFreeingError.noLongerEligible }
        defer { token.revoke() }
        try write(token)
    }

    /// Contiguous archived prefix computed once from the local ledger for real-Pendant backlog freeing.
    @_spi(KeeperStorageFreeing)
    public struct BacklogFreeingPlan: Sendable {
        public let device: String
        public let epoch: String
        public let sessionLimit: UInt32
        public let firstIndex: UInt32
        public let eligibleUpTo: UInt32?
        fileprivate let entries: [UInt32: LedgerEntry]
        fileprivate let writerID: UUID
        fileprivate let entryCount: Int
        fileprivate let pending: [String: PendingDuplicate]
        fileprivate let statusCopies: [UInt32: Data]

        public var verifiedPendingCount: Int { pending.count }

        public var eligibleCount: Int {
            guard let eligibleUpTo, eligibleUpTo >= firstIndex else { return 0 }
            return Int(UInt64(eligibleUpTo) - UInt64(firstIndex) + 1)
        }
    }

    /// The result of comparing one interrupted write with published files on this phone.
    /// No names, bytes, tokens or durable authorization leave the archive.
    public enum PendingCopy: Equatable, Sendable {
        case page, route, lookup, unmatched, empty, notLocal, inaccessible, sizeLimit
    }

    @_spi(KeeperStorageFreeing)
    public static let maximumPendingFiles = 64

    private static let pendingComparisonBudget = 8 * 1024 * 1024
    private static let maximumPendingFileBytes = 4 * 1024 * 1024

    private enum InterruptedMatch {
        case duplicate(PendingDuplicate)
        case sizeLimit
    }

    fileprivate struct PendingDuplicate: Equatable, Sendable {
        let entry: LedgerEntry
        let digest: String
        let kind: PendingCopy
    }

    private func interruptedFiles() throws -> [URL] {
        let folder = root.appending(path: "recovery/pending")
        try LocalFiles.checkPath(folder)
        guard try LocalFiles.exists(folder) else { return [] }
        guard try fileType(folder) == .typeDirectory else { throw StorageFreeingError.evidence }
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        guard files.count <= Self.maximumPendingFiles else { throw StorageFreeingError.evidence }
        return files
    }

    /// A bounded local diagnostic. No batch, status, or deletion plan is inferred. A match
    /// here is insufficient for Auto-free, which also checks live scope and ledger uniqueness.
    @_spi(KeeperStorageFreeing)
    public func inspectPendingCopies(device: String, epoch: String) throws -> [PendingCopy] {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, dataAvailable, currentState == .ready, writer != nil, let ledger else {
            throw StorageFreeingError.unavailable
        }
        var budget = Self.pendingComparisonBudget
        return try interruptedFiles().sorted { $0.lastPathComponent < $1.lastPathComponent }.map { file in
            do {
                switch try matchInterruptedFile(file, ledger: ledger, device: device, epoch: epoch,
                                                sessionLimit: .max, remainingBytes: &budget) {
                case .duplicate(let match): return match.kind
                case .sizeLimit: return .sizeLimit
                }
            } catch ArchiveOffloadError.phoneCopyRequired {
                return .notLocal
            } catch StorageFreeingError.evidence {
                // This distinction is descriptive only. Even an empty file
                // remains unaccounted for and blocks the real freeing plan.
                if (try? LocalFiles.checkPath(file)) != nil,
                   let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
                   attrs[.type] as? FileAttributeType == .typeRegular,
                   (attrs[.referenceCount] as? NSNumber)?.intValue == 1,
                   (attrs[.size] as? NSNumber)?.intValue == 0 { return .empty }
                return .unmatched
            } catch {
                return .inaccessible
            }
        }
    }

    /// Recovery kept the temporary bytes but lost the original destination. Never publish,
    /// move or discard them. Only an exact duplicate of an independently committed local
    /// page, its route or its lookup can be accounted for. Never follow a pending path.
    private func matchInterruptedFile(_ file: URL, ledger: Ledger, device: String, epoch: String,
                                      sessionLimit: UInt32, remainingBytes: inout Int) throws -> InterruptedMatch {
        let name = file.lastPathComponent
        let parts = name.components(separatedBy: "-.pending-")
        guard parts.count == 2, parts.allSatisfy({ UUID(uuidString: $0)?.uuidString == $0 }) else {
            throw StorageFreeingError.evidence
        }
        try LocalFiles.checkPath(file)
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular,
              (attrs[.referenceCount] as? NSNumber)?.intValue == 1,
              let size = (attrs[.size] as? NSNumber)?.intValue, size > 0 else { throw StorageFreeingError.evidence }
        guard size <= Self.maximumPendingFileBytes, size <= remainingBytes else { return .sizeLimit }
        remainingBytes -= size
        let bytes = try local.read(file)
        guard bytes.count == size else { throw StorageFreeingError.evidence }
        let entry: LedgerEntry
        let kind: PendingCopy
        if bytes.starts(with: "raw/".utf8), let path = String(data: bytes, encoding: .utf8) {
            let fields = path.components(separatedBy: "/")
            guard fields.count == 4, PageScope.isDirectoryName(fields[2]),
                  let index = UInt32(fields[3].dropLast(5)), fields[3] == "\(index).page",
                  let saved = try ledger.entry(scopeDirectory: fields[2], index: index),
                  Data(saved.rawPath.utf8) == bytes,
                  try local.read(routeURL(scopeDirectory: fields[2], index: index)) == bytes else {
                throw StorageFreeingError.evidence
            }
            entry = saved
            kind = .route
        } else if bytes.first == 0x7b {
            guard bytes.count <= Ledger.maximumRecordSize, let saved = try? ledger.duplicateLookup(bytes) else {
                throw StorageFreeingError.evidence
            }
            entry = saved
            kind = .lookup
        } else {
            let page = FlashPage(storageBuffer: bytes)
            guard let index = page.index, let session = page.session,
                  let saved = try ledger.entry(PageScope(device: device, session: session, epoch: epoch), index)
            else { throw StorageFreeingError.evidence }
            entry = saved
            kind = .page
        }
        guard entry.verified, entry.scope.device == device, entry.scope.epoch == epoch,
              entry.scope.session <= sessionLimit else { throw StorageFreeingError.evidence }
        let primary = try readVerified(entry, in: root, using: local)
        let page = FlashPage(storageBuffer: primary)
        guard kind != .page || bytes == primary, page.index == entry.index, page.session == entry.scope.session,
              page.classification == entry.classification,
              page.classification == .audio || page.classification == .unverified,
              !page.frames.isEmpty || page.isStrictDeviceStatus else { throw StorageFreeingError.evidence }
        return .duplicate(PendingDuplicate(entry: entry, digest: SHA256.hex(bytes), kind: kind))
    }

    private func pendingDuplicates(ledger: Ledger, device: String, epoch: String,
                                   sessionLimit: UInt32) throws -> [String: PendingDuplicate] {
        var result: [String: PendingDuplicate] = [:]
        var remainingBytes = Self.pendingComparisonBudget
        for file in try interruptedFiles() {
            guard case .duplicate(let match) = try matchInterruptedFile(
                file, ledger: ledger, device: device, epoch: epoch,
                sessionLimit: sessionLimit, remainingBytes: &remainingBytes) else {
                throw StorageFreeingError.evidence
            }
            result[file.lastPathComponent] = match
        }
        return result
    }

    private func requireBacklogArchiveHealthy(plan: BacklogFreeingPlan) throws {
        try requireBacklogBaseHealth()
        guard let ledger,
              try pendingDuplicates(ledger: ledger, device: plan.device, epoch: plan.epoch,
                                    sessionLimit: plan.sessionLimit) == plan.pending else {
            throw StorageFreeingError.evidence
        }
    }

    // All gates except interrupted writes, which must be reconciled with the ledger separately.
    private func requireBacklogBaseHealth() throws {
        guard !closed, dataAvailable, currentState == .ready, writer != nil, ledger != nil,
              try !LocalFiles.exists(faultURL), try ackTrialDisposition() != .pending else {
            throw StorageFreeingError.unavailable
        }
        try ledger?.validateSegmentLengths()
        for folder in [conflicts, quarantine, unverified,
                       root.appending(path: "recovery/ledger"), root.appending(path: "evidence-inventory/conflicts"),
                       root.appending(path: "evidence-inventory/unverified")] {
            if try LocalFiles.exists(folder) {
                try LocalFiles.checkPath(folder)
                guard try fileType(folder) == .typeDirectory,
                      try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty else {
                    throw StorageFreeingError.evidence
                }
            }
        }
    }

    /// Scans the local ledger once to find the contiguous verified prefix starting at `range.lowerBound`
    /// that is already archived on this iPhone for `(device, epoch)` at sessions `<= sessionLimit`.
    @_spi(KeeperStorageFreeing)
    public func prepareBacklogFreeing(device: String, epoch: String, sessionLimit: UInt32,
                                      range: ClosedRange<UInt32>,
                                      completedSyncStatusCopies: [UInt32: Data]? = nil) throws -> BacklogFreeingPlan {
        lock.lock()
        defer { lock.unlock() }
        try requireBacklogBaseHealth()
        guard let ledger else { throw StorageFreeingError.unavailable }
        let pending = try pendingDuplicates(ledger: ledger, device: device, epoch: epoch, sessionLimit: sessionLimit)
        guard pending.isEmpty || completedSyncStatusCopies != nil else { throw StorageFreeingError.evidence }
        let pendingIndices = Set(pending.values.map(\.entry.index))
        var candidates: [UInt32: LedgerEntry] = [:]
        var ambiguous = Set<UInt32>()
        // A firmware report may have been filed as suspected encryption. Only a
        // complete, strictly parsed, byte-matching observation can qualify it.
        // Reject a known unsafe packetless copy here so that a later bad slot
        // doesn't take the verified prefix in front of it out of service.
        func permitsPlanning(_ entry: LedgerEntry) -> Bool {
            switch entry.classification {
            case .audio: return true
            case .malformed, .noAudio: return false
            case .suspectedEncrypted, .unverified:
                guard let bytes = completedSyncStatusCopies?[entry.index] else {
                    // Playable pages with status siblings can be unverified.
                    // Submission still requires the local re-read and either
                    // playable packets or a current byte-matched device report.
                    return entry.classification == .unverified
                }
                guard SHA256.hex(bytes) == entry.sha256 else { return false }
                let page = FlashPage(storageBuffer: bytes)
                return page.index == entry.index && page.session == entry.scope.session
                    && page.classification == entry.classification && page.isReplayDevicePage
            }
        }
        try ledger.forEachEntry { entry in
            guard entry.scope.device == device, range.contains(entry.index) || pendingIndices.contains(entry.index) else { return }
            // A cumulative acknowledgement cannot skip an ambiguous, reused or repaired slot.
            guard entry.scope.epoch == epoch, entry.scope.session <= sessionLimit,
                  entry.verified, permitsPlanning(entry),
                  candidates[entry.index].map({ $0 == entry }) ?? true else {
                ambiguous.insert(entry.index)
                return
            }
            candidates[entry.index] = entry
        }
        for match in pending.values {
            guard !ambiguous.contains(match.entry.index), candidates[match.entry.index] == match.entry else {
                throw StorageFreeingError.evidence
            }
        }
        var eligible: [UInt32: LedgerEntry] = [:]
        var cursor = range.lowerBound
        var highest: UInt32?
        while true {
            guard !ambiguous.contains(cursor), let entry = candidates[cursor] else { break }
            eligible[cursor] = entry
            highest = cursor
            if cursor == range.upperBound { break }
            cursor += 1
        }
        return BacklogFreeingPlan(device: device, epoch: epoch, sessionLimit: sessionLimit,
                                  firstIndex: range.lowerBound, eligibleUpTo: highest, entries: eligible,
                                  writerID: ledger.writerID, entryCount: ledger.entryCount,
                                  pending: pending, statusCopies: completedSyncStatusCopies ?? [:])
    }

    /// Verifies that every page in `stored.lowerBound...through` has a verified ledger lookup and
    /// hash-matching local copy on this iPhone while keeping at least the newest 64 stored pages,
    /// then mints a single-use scoped `AckBoundary.Token` and synchronously submits it under the writer lock.
    @_spi(KeeperStorageFreeing)
    public func authorizeBacklogAck(status: StorageFreeingStatus, plan: BacklogFreeingPlan,
                                    through: UInt32, keepMargin: UInt32 = 64,
                                    write: (AckBoundary.Token) throws -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        try requireBacklogArchiveHealthy(plan: plan)
        guard let ledger else { throw StorageFreeingError.unavailable }
        try status.requireFresh(since: status.received)
        // Even a second session claiming one of these indices invalidates the whole plan.
        guard ledger.writerID == plan.writerID, ledger.entryCount == plan.entryCount,
              let stored = status.storedRange,
              status.scope.device == plan.device, status.scope.epoch == plan.epoch,
              status.scope.session == plan.sessionLimit, stored.lowerBound >= plan.firstIndex, keepMargin >= 64,
              through >= stored.lowerBound, through <= stored.upperBound,
              stored.upperBound - through >= keepMargin,
              let eligibleUpTo = plan.eligibleUpTo, through <= eligibleUpTo else {
            throw StorageFreeingError.changedWindow
        }
        let grant = AckBoundary.Grant(connection: status.connection,
                                      expires: status.received.advanced(by: AckPlanner.statusLifetime))
        let boundary = try AckBoundary.evaluate(scope: status.scope, oldest: stored.lowerBound, newest: through,
                                                checkpoint: nil, issueToken: true, grant: grant) { index in
            guard let entry = plan.entries[index],
                  entry.scope.device == status.scope.device,
                  entry.scope.epoch == status.scope.epoch,
                  entry.scope.session <= status.scope.session,
                  entry.verified, entry.classification != .malformed else {
                throw StorageFreeingError.missingPage(index)
            }
            // Re-read the ledger record and bytes under the same lock as submission.
            // A capture-time flag, a lookup file or a cloud receipt alone cannot prove this.
            guard try ledger.entry(entry.scope, index) == entry else {
                throw StorageFreeingError.missingPage(index)
            }
            let bytes = try readVerified(entry, in: root, using: local)
            let page = FlashPage(storageBuffer: bytes)
            // Even a mixed page with some playable packets and one marked encrypted
            // sibling must stay put. Device reports require a whole-envelope byte match
            // and a second independent structural check under this writer lock.
            let audio = (page.classification == .audio || page.classification == .unverified) && !page.frames.isEmpty
            guard page.index == index, page.session == entry.scope.session,
                  page.classification == entry.classification,
                  audio || (plan.statusCopies[index] == bytes && page.isReplayDevicePage) else {
                throw StorageFreeingError.unsafePage(index)
            }
            if backupRoot != nil, try !secondCopyVerified(entry, final: true) {
                throw StorageFreeingError.unsafePage(index)
            }
            return nil
        }
        defer { boundary.token?.revoke() }
        try requireBacklogArchiveHealthy(plan: plan)
        try status.requireFresh(since: status.received)
        guard let token = boundary.token, token.upTo == through else { throw StorageFreeingError.noLongerEligible }
        try write(token)
    }
}
