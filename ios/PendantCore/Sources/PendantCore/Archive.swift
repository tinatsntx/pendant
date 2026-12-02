import Foundation

public enum ArchiveFault: String, Codable, Sendable {
    case diskFull, conflictingReplay, integrity, io, legacyWriter
}

public enum ArchiveState: Equatable, Sendable {
    case ready, recovering, paused, faulted(ArchiveFault)
}

public final class Archive {
    public let root: URL
    public let backupRoot: URL?
    private let protection: ArchiveProtection
    let local: LocalFiles
    private let files: any DurableFiles
    private let decodeVerified: (LedgerEntry, FlashPage) -> Bool
    // Storage offload shares capture's writer lock, path validation and durable file policy.
    let lock = NSRecursiveLock()
    var offloadStore: (any ArchiveCloudStore)?
    private var writer: ArchiveWriterLock?
    private var ledger: Ledger?
    private var closed = false
    private var dataAvailable: Bool
    private var currentState: ArchiveState = .recovering
    private var checkpoint: (scope: PageScope, oldest: UInt32, index: UInt32)?

    public convenience init(root: URL, backupRoot: URL?, protection: ArchiveProtection = .completeUntilFirstUserAuthentication,
                            protectedDataAvailable: Bool = true) throws {
        try self.init(root: root, backupRoot: backupRoot, local: LocalFiles(protection: protection),
                      protectedDataAvailable: protectedDataAvailable)
    }

    init(root: URL, backupRoot: URL?, local: LocalFiles = LocalFiles(), files: (any DurableFiles)? = nil,
         protectedDataAvailable: Bool = true, decodeVerified: @escaping (LedgerEntry, FlashPage) -> Bool = { _, _ in false }) throws {
        self.root = root.standardizedFileURL
        self.backupRoot = backupRoot?.standardizedFileURL
        protection = local.protection
        self.local = local
        self.files = files ?? local
        self.decodeVerified = decodeVerified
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
    private var conflicts: URL { root.appendingPathComponent("conflicts") }
    private var unverified: URL { root.appendingPathComponent("unverified") }
    private var reserve: URL { root.appendingPathComponent(".fault-reserve") }
    private var rawLayoutMarker: URL { root.appendingPathComponent("ledger/.raw-layout-v2") }
    private static let rawLayoutVersion = Data("2".utf8)
    private static let rawLayoutFaultPrefix = "rawLayoutMarker:"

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
            let marker: RawLayoutMarker
            do { marker = try readRawLayoutMarker() }
            catch where Self.isAccessError(error as NSError) {
                currentState = .paused
                return
            }
            if marker == .invalid {
                recordFault(.integrity, detail: Self.rawLayoutFaultPrefix + UUID().uuidString)
                return
            }
            try recoverPendingFiles()
            let recovered = try Ledger(root: root, files: files, local: local)
            if marker == .missing {
                try recoverRawRoutes(using: recovered)
                try files.writeOnce(Self.rawLayoutVersion, to: rawLayoutMarker)
            }
            ledger = recovered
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

    private func recordFault(_ fault: ArchiveFault, detail: String? = nil) {
        currentState = .faulted(fault)
        checkpoint = nil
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
        let failure = error as NSError
        let cause = failure.userInfo[NSUnderlyingErrorKey] as? NSError ?? failure
        if !dataAvailable && Self.isAccessError(failure) {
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
        let recovered = try Ledger(root: root, files: files, local: local)
        try recoverRawRoutes(using: recovered, verifySecondCopies: true)
        try prepareReserve()
        try files.writeOnce(Self.rawLayoutVersion, to: rawLayoutMarker)
        try preserveFaultMarker()
        ledger = recovered
        currentState = .ready
    }

    private func recoverPendingFiles() throws {
        let recovery = root.appendingPathComponent("recovery/pending")
        try traverse(root) { item, enumerator in
            if enumerator.level == 1 && item.lastPathComponent == "recovery" {
                enumerator.skipDescendants()
            } else if item.lastPathComponent.hasPrefix(".pending-") {
                let parts = item.pathComponents.suffix(enumerator.level)
                if parts.starts(with: ["offload-index", "raw"]), parts.count == 5,
                   UUID(uuidString: String(item.lastPathComponent.dropFirst(".pending-".count))) != nil,
                   try fileType(item) == .typeRegular {
                    // An interrupted metadata receipt never authorized removal. Preserve it away from live routes.
                    try preserveRecoveryFile(item, in: root.appendingPathComponent("offload-index/interrupted"))
                    return
                }
                if parts.starts(with: ["ledger", "locations"]) {
                    // Only a route write's temporary file belongs in pending recovery.
                    guard parts.count == 4, PageScope.isDirectoryName(item.deletingLastPathComponent().lastPathComponent),
                          UUID(uuidString: String(item.lastPathComponent.dropFirst(".pending-".count))) != nil,
                          try fileType(item) == .typeRegular else { throw CoreError.corruptLedger }
                }
                try preserveRecoveryFile(item, in: recovery)
            }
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
            if verifySecondCopies { _ = try self.secondCopyVerified(entry) }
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

    /// Keeps bytes that cannot enter the verified ledger. A conflict does not prevent
    /// this caller from preserving other envelopes in the current notification.
    public func preserveUnverifiedCapture(_ bytes: Data, index: UInt32, conflictingReplay: Bool) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, writer != nil, bytes.count <= 4 * 1024 * 1024 else { throw CoreError.storageFailure }
        let folder = conflictingReplay ? conflicts : unverified
        let path = "\(index)-\(SHA256.hex(bytes)).page"
        try files.writeOnce(bytes, to: folder.appendingPathComponent(path))
    }

    public func boundary(scope: PageScope, oldest: UInt32, newest: UInt32) -> AckBoundary {
        evaluate(scope: scope, oldest: oldest, newest: newest, full: false)
    }

    public func reverifyBoundary(scope: PageScope, oldest: UInt32, newest: UInt32) -> AckBoundary {
        evaluate(scope: scope, oldest: oldest, newest: newest, full: true)
    }

    private func evaluate(scope: PageScope, oldest: UInt32, newest: UInt32, full: Bool) -> AckBoundary {
        lock.lock()
        defer { lock.unlock() }
        if currentState == .paused { return .blocked(.protectedData) }
        guard !closed, currentState == .ready, let ledger else { return .blocked(.storageFailure) }
        do {
            guard try !LocalFiles.exists(conflicts), try !LocalFiles.exists(unverified) else {
                return .blocked(.storageFailure)
            }
            _ = try PageScope(device: scope.device, session: scope.session, epoch: scope.epoch)
            try ledger.validateSegmentLengths()
            let start = checkpoint.flatMap { $0.scope == scope && $0.oldest == oldest && !full ? $0.index : nil }
            let result = try AckBoundary.evaluate(scope: scope, oldest: oldest, newest: newest, checkpoint: start,
                                                  issueToken: full) { index in
                guard let entry = try ledger.entry(scope, index) else { return .missing(index) }
                // Coverage can reuse historical verification. Issuing a token still runs every live check below.
                if !full, let page = try offloadedPage(entry) {
                    guard page.strictClassification == entry.classification, entry.classification == .audio else {
                        return .unsafePage(index, entry.classification)
                    }
                    guard try secondCopyVerified(entry) else { return .backupUnavailable(index) }
                    return page.decodeVerified ? nil : .decodeUnverified(index)
                }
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

    /// Use the same durable write/readback as capture at the route already committed in the ledger.
    public func verifyOrRestorePrimary(_ bytes: Data, for entry: LedgerEntry) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, writer != nil, currentState == .ready || (currentState == .paused && protection == .completeUnlessOpen),
              bytes.count <= 4 * 1024 * 1024, SHA256.hex(bytes) == entry.sha256 else { throw CoreError.storageFailure }
        do {
            guard try committedEntry(scope: entry.scope, index: entry.index) == entry else { throw CoreError.corruptLedger }
            let primary = try rawURL(entry.rawPath, in: root, scope: entry.scope, index: entry.index)
            try files.writeOnce(bytes, to: primary)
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
        do { return try readVerified(entry, in: root) }
        catch CoreError.corruptLedger { recordFault(.integrity); throw CoreError.corruptLedger }
    }

    private func readVerified(_ entry: LedgerEntry, in directory: URL) throws -> Data {
        let url = try rawURL(entry.rawPath, in: directory, scope: entry.scope, index: entry.index)
        if directory == root, try !LocalFiles.exists(url), try uploadedReceipt(entry) != nil {
            return try resolveCloudPage(entry)
        }
        let bytes = try files.read(url)
        guard SHA256.hex(bytes) == entry.sha256 else { throw CoreError.corruptLedger }
        return bytes
    }

    private func receiptProof(_ entry: LedgerEntry) -> URL {
        root.appendingPathComponent("receipts/pages/\(entry.scope.directoryName)/\(entry.index).hash")
    }

    private func secondCopyVerified(_ entry: LedgerEntry) throws -> Bool {
        if let backupRoot {
            let path = try rawURL(entry.rawPath, in: backupRoot, scope: entry.scope, index: entry.index)
            if try LocalFiles.exists(path) {
                _ = try readVerified(entry, in: backupRoot)
                return true
            }
        }
        let path = receiptProof(entry)
        guard try LocalFiles.exists(path) else { return false }
        guard try files.read(path) == Data(entry.sha256.utf8) else { throw CoreError.corruptLedger }
        return true
    }

    public func importReceipt(_ receipt: ExportReceipt) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, currentState == .ready, let ledger else { throw CoreError.storageFailure }
        _ = try PageScope(device: receipt.scope.device, session: receipt.scope.session, epoch: receipt.scope.epoch)
        guard receipt.version == 1, receipt.firstIndex <= receipt.lastIndex else { throw CoreError.malformed }
        let indices = receipt.firstIndex...receipt.lastIndex
        do {
            var digest = ExportReceipt.start(receipt.scope, first: receipt.firstIndex, last: receipt.lastIndex)
            for index in indices {
                guard let entry = try ledger.entry(receipt.scope, index) else { throw CoreError.malformed }
                _ = try readVerified(entry, in: root)
                digest = ExportReceipt.extend(digest, index: index, sha256: entry.sha256)
            }
            guard digest == receipt.rangeHash else { throw CoreError.malformed }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let receiptURL = root.appendingPathComponent("receipts/\(digest).json")
            try files.writeOnce(encoder.encode(receipt), to: receiptURL)
            for index in indices {
                guard let entry = try ledger.entry(receipt.scope, index) else { throw CoreError.corruptLedger }
                try files.writeOnce(Data(entry.sha256.utf8), to: receiptProof(entry))
            }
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
}
