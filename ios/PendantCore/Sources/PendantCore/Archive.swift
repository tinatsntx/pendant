import Foundation

/// Serialized single-writer raw archive. Use outside the repository for real capture data.
/// A stale .writer-lock after process death intentionally requires operator inspection.
public final class Archive {
    public let root: URL
    public let backupRoot: URL?
    private let files: any DurableFiles
    private var ledger: Ledger
    private let lock = NSRecursiveLock()
    private let writerLock: URL
    private var closed = false
    private var halted = false

    public convenience init(root: URL, backupRoot: URL?) throws {
        try self.init(root: root, backupRoot: backupRoot, files: LocalFiles())
    }

    init(root: URL, backupRoot: URL?, files: any DurableFiles) throws {
        self.root = root.standardizedFileURL
        self.backupRoot = backupRoot?.standardizedFileURL
        self.files = files
        try LocalFiles.checkPath(self.root)
        if let backup = self.backupRoot {
            try LocalFiles.checkPath(backup)
            guard backup.path != self.root.path,
                  !backup.path.hasPrefix(self.root.path + "/"), !self.root.path.hasPrefix(backup.path + "/") else {
                throw CoreError.unsafePath
            }
        }
        try LocalFiles.directory(self.root)
        writerLock = self.root.appendingPathComponent(".writer-lock", isDirectory: true)
        do { try FileManager.default.createDirectory(at: writerLock, withIntermediateDirectories: false) }
        catch { throw CoreError.archiveBusy }
        do {
            try LocalFiles.protect(writerLock)
            try LocalFiles.syncDirectory(self.root)
            try LocalFiles.directory(self.root.appendingPathComponent("ledger"))
            ledger = try Ledger(url: self.root.appendingPathComponent("ledger/ledger.jsonl"), files: files)
        } catch {
            try? FileManager.default.removeItem(at: writerLock)
            throw error
        }
    }

    deinit { close() }

    public func close() {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        // The preexisting, synced lock is also the durable fault marker. In
        // particular, a disk-full failure may prevent writing quarantine evidence.
        // Never let a normal close erase the only persistent reason to stop.
        guard !halted else { return }
        try? FileManager.default.removeItem(at: writerLock)
        try? LocalFiles.syncDirectory(root)
    }

    public var entries: [LedgerEntry] {
        lock.lock(); defer { lock.unlock() }
        return ledger.entries
    }

    /// Caller supplies only routing identity; decoded identity must agree before eligibility.
    @discardableResult
    public func capture(storageBuffer: Data, scope: PageScope, index: UInt32, day: String) throws -> FlashPage {
        lock.lock(); defer { lock.unlock() }
        guard !closed, !halted else { throw CoreError.storageFailure }
        _ = try PageScope(device: scope.device, session: scope.session, epoch: scope.epoch)
        guard Self.validDay(day), storageBuffer.count <= 4 * 1024 * 1024 else { throw CoreError.invalidScope }
        do {
            let previous = ledger.entries.last { $0.scope == scope && $0.index == index }
            let hash = SHA256.hex(storageBuffer)
            if let previous, previous.sha256 != hash {
                // Preserve conflicting replay bytes; quarantine presence blocks every token,
                // including after reopening. Never replace the original capture.
                try files.writeOnce(storageBuffer, to: root.appendingPathComponent("quarantine/\(UUID().uuidString).page"))
                throw CoreError.conflict
            }
            let path = previous?.rawPath ?? "raw/\(day)/\(scope.directoryName)/\(index).page"
            let primary = try rawURL(path, in: root, scope: scope, index: index)
            try files.writeOnce(storageBuffer, to: primary)
            guard SHA256.hex(try files.read(primary)) == hash else { throw CoreError.storageFailure }
            // Decode only after durable write, directory sync and read-back verification.
            let page = FlashPage(storageBuffer: storageBuffer)
            var backupVerified = false
            if let backupRoot {
                // The configured destination must already exist (never recreate a lost mount).
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: backupRoot.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                    throw CoreError.storageFailure
                }
                let backup = try rawURL(path, in: backupRoot, scope: scope, index: index)
                try files.writeOnce(storageBuffer, to: backup)
                backupVerified = SHA256.hex(try files.read(backup)) == hash
                guard backupVerified else { throw CoreError.storageFailure }
            }
            let identityMatches = page.index == index && page.session == scope.session
            let classification = identityMatches ? page.classification : .unverified
            let entry = LedgerEntry(scope: scope, index: index, rawPath: path, sha256: hash,
                                    classification: classification, verified: true,
                                    backupVerified: backupVerified, ackable: classification == .audio)
            if previous != entry { try ledger.append(entry) }
            return page
        } catch {
            halted = true
            throw error
        }
    }

    public func boundary(scope: PageScope, oldest: UInt32, newest: UInt32) -> AckBoundary {
        lock.lock(); defer { lock.unlock() }
        guard !closed, !halted else { return .failed }
        do {
            try ledger.validateDisk()
            let quarantine = root.appendingPathComponent("quarantine")
            if FileManager.default.fileExists(atPath: quarantine.path),
               !(try FileManager.default.contentsOfDirectory(atPath: quarantine.path)).isEmpty { return .failed }
            return AckBoundary.evaluate(scope: scope, oldest: oldest, newest: newest, entries: ledger.entries) { entry in
                let url = try self.rawURL(entry.rawPath, in: self.root, scope: entry.scope, index: entry.index)
                let raw = try self.files.read(url)
                guard SHA256.hex(raw) == entry.sha256,
                      let backupRoot = self.backupRoot,
                      SHA256.hex(try self.files.read(self.rawURL(entry.rawPath, in: backupRoot,
                                                               scope: entry.scope, index: entry.index))) == entry.sha256 else {
                    throw CoreError.storageFailure
                }
                // Never trust a persisted boolean as evidence of successful parsing.
                let page = FlashPage(storageBuffer: raw)
                guard page.index == entry.index, page.session == entry.scope.session,
                      page.classification == .audio else { throw CoreError.corruptLedger }
            }
        } catch { return .failed }
    }

    public func writeAudio(frames: [Data], scope: PageScope, day: String,
                           time: String, firstIndex: UInt32, lastIndex: UInt32) throws -> URL {
        lock.lock(); defer { lock.unlock() }
        guard !closed, !halted, Self.validDay(day), time.count == 6, time.utf8.allSatisfy({ (48...57).contains($0) }),
              firstIndex <= lastIndex else { throw CoreError.invalidScope }
        _ = try PageScope(device: scope.device, session: scope.session, epoch: scope.epoch)
        let path = "audio/\(day)/\(time)-\(scope.directoryName)-\(firstIndex)-\(lastIndex).ogg"
        let url = root.appendingPathComponent(path)
        do { try files.writeOnce(OggOpus.mux(frames: frames), to: url) }
        catch { halted = true; throw error }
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
