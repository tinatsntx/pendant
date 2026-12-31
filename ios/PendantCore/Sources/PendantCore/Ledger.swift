import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public struct PageScope: Codable, Hashable, Sendable {
    public let device: String
    public let session: UInt32
    /// Explicit host-assigned sequence epoch; never inferred from max(index) or reused across wrap.
    public let epoch: String
    public init(device: String, session: UInt32, epoch: String) throws {
        func safe(_ value: String) -> Bool {
            !value.isEmpty && value.count <= 80 && value.utf8.allSatisfy {
                (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45
            }
        }
        guard safe(device), safe(epoch) else { throw CoreError.invalidScope }
        self.device = device; self.session = session; self.epoch = epoch
    }
    var directoryName: String { "d\(device.utf8.count)-\(device)-s\(session)-e\(epoch)" }

    static func isDirectoryName(_ name: String) -> Bool {
        scope(fromDirectoryName: name) != nil
    }

    private static func scope(fromDirectoryName name: String) -> PageScope? {
        let parts = name.split(separator: "-", maxSplits: 1)
        guard parts.count == 2, parts[0].first == "d",
              let deviceLength = Int(parts[0].dropFirst()), (1...80).contains(deviceLength) else { return nil }
        let device = parts[1].prefix(deviceLength)
        let suffix = parts[1].dropFirst(deviceLength)
        guard suffix.hasPrefix("-s") else { return nil }
        let sessionAndEpoch = suffix.dropFirst(2)
        guard let separator = sessionAndEpoch.range(of: "-e"),
              let session = UInt32(sessionAndEpoch[..<separator.lowerBound]),
              let scope = try? PageScope(device: String(device), session: session,
                                         epoch: String(sessionAndEpoch[separator.upperBound...])),
              scope.directoryName == name else { return nil }
        return scope
    }

    /// Decoding a PageScope does not call its validating initializer.
    static func checkedFile(in directory: URL, scopeDirectory: String, name: String) throws -> URL {
        guard let scope = scope(fromDirectoryName: scopeDirectory),
              !name.isEmpty, name != ".", name != "..", !name.utf8.contains(0),
              !name.utf8.contains(UInt8(ascii: "/")) else { throw CoreError.unsafePath }
        let parent = directory.appendingPathComponent(scope.directoryName, isDirectory: true).standardizedFileURL
        let url = parent.appendingPathComponent(name, isDirectory: false).standardizedFileURL
        guard parent.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path,
              url.deletingLastPathComponent().standardizedFileURL.path == parent.path,
              url.lastPathComponent == name else { throw CoreError.unsafePath }
        try LocalFiles.checkPath(url)
        return url
    }
}

/// Only the phone's observation of a page can bound its date. In particular,
/// opening the library next year must not rehabilitate a future timestamp.
public enum RecordingTime {
    public static func trusted(_ milliseconds: UInt64?, receivedAt: Date) -> Date? {
        guard let milliseconds else { return nil }
        let date = Date(timeIntervalSince1970: Double(milliseconds) / 1_000)
        return trusted(date, receivedAt: receivedAt) ? date : nil
    }

    private static func trusted(_ date: Date, receivedAt: Date) -> Bool {
        date.timeIntervalSince1970 >= 1_577_836_800 && date <= receivedAt.addingTimeInterval(48 * 3600)
    }

    static func hold(in root: URL, scope: PageScope, index: UInt32) throws -> URL {
        try PageScope.checkedFile(in: root.appendingPathComponent("clock-holds"),
                                  scopeDirectory: scope.directoryName, name: String(index))
    }

    static func backfillMarker(in root: URL) -> URL {
        root.appendingPathComponent("clock-holds/backfill-v1")
    }

    static let backfillVersion = Data("complete".utf8)

    /// Transcript access can precede the archive open on a cold launch.
    /// Never build daily projections from a partial migration.
    public static func backfillComplete(in root: URL) throws -> Bool {
        let marker = backfillMarker(in: root)
        guard try LocalFiles.exists(marker) else { return false }
        let attributes = try marker.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard attributes.isRegularFile == true, attributes.isSymbolicLink == false,
              attributes.fileSize == backfillVersion.count, try LocalFiles().read(marker) == backfillVersion else {
            throw CoreError.storageFailure
        }
        return true
    }

    // After migration, only an explicit positive receipt can establish trust.
    // A missing or unreadable receipt never falls back to a restored mtime.
    static func receipt(_ stamp: UInt64?, receivedAt: Date) -> Data {
        guard let stamp, trusted(stamp, receivedAt: receivedAt) != nil else { return Data([1]) }
        return Data("trusted \(stamp)".utf8)
    }

    public static func trustedDate(in root: URL, scope: PageScope, index: UInt32) -> Date? {
        guard let file = try? hold(in: root, scope: scope, index: index),
              let pointer = try? PageScope.checkedFile(in: root.appendingPathComponent("ledger/index"),
                                                       scopeDirectory: scope.directoryName, name: "\(index).json"),
              (try? LocalFiles.exists(pointer)) == true,
              let bytes = try? Data(contentsOf: file) else { return nil }
        return date(fromReceipt: bytes)
    }

    static func date(fromReceipt bytes: Data) -> Date? {
        guard let stamp = UInt64(String(decoding: bytes.dropFirst("trusted ".utf8.count), as: UTF8.self)),
              stamp >= 1_577_836_800_000, bytes == Data("trusted \(stamp)".utf8) else { return nil }
        return Date(timeIntervalSince1970: Double(stamp) / 1_000)
    }

    public static func trusted(_ date: Date, in root: URL, scope: PageScope, index: UInt32) -> Bool {
        trustedDate(in: root, scope: scope, index: index) == date
    }
}

public struct LedgerEntry: Codable, Equatable, Sendable {
    public let scope: PageScope
    public let index: UInt32
    public let rawPath: String
    public let sha256: String
    public let classification: PageClassification
    public let verified: Bool
    public let backupVerified: Bool
    public let ackable: Bool
}

/// A small immutable lookup file points to each committed JSONL record.
/// The pointer is published only after the record is synced.
final class Ledger {
    struct Location: Codable, Equatable {
        let segment: String
        let offset: UInt64
        let length: Int
        let digest: String
    }

    static let maximumRecordSize = 4096
    private let root: URL
    private let directory: URL
    private let files: any DurableFiles
    private let segment: URL
    private let handle: FileHandle
    private var offset: UInt64 = 0
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    /// Verified committed entries kept in memory while this exclusive writer holds the archive lock.
    private var committedEntries: [LedgerEntry] = []
    /// Committed entries are append-only after this writer finishes opening.
    let writerID = UUID()
    var entryCount: Int { committedEntries.count }
    func entry(at offset: Int) -> LedgerEntry { committedEntries[offset] }
    private var lastValidatedScope: PageScope?
    private var lastValidatedScopeDirectory: String = ""

    init(root: URL, files: any DurableFiles, local: LocalFiles,
         verifyAllLookups: Bool = false,
         onRecoveredEntry: (LedgerEntry) -> Void = { _ in }) throws {
        self.root = root
        self.files = files
        directory = root.appendingPathComponent("ledger")
        segment = directory.appendingPathComponent(UUID().uuidString + ".jsonl")
        try LocalFiles.directory(directory)
        encoder.outputFormatting = [.sortedKeys]
        handle = try local.create(segment)
        try LocalFiles.syncDirectory(directory)
        try recover(excluding: segment.lastPathComponent,
                    verifyAllLookups: verifyAllLookups,
                    onRecoveredEntry: onRecoveredEntry)
    }

    func close() throws {
        try validateSegmentLengths()
        try seal(segment)
        try handle.close()
    }

    private func seal(_ url: URL) throws {
        let length = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber
        guard let length else { throw CoreError.corruptLedger }
        try files.writeOnce(Data(String(length.uint64Value).utf8), to: url.appendingPathExtension("sealed"))
    }

    private func lookup(_ scopeDirectory: String, _ index: UInt32) throws -> URL {
        try PageScope.checkedFile(in: directory.appendingPathComponent("index"),
                                  scopeDirectory: scopeDirectory, name: "\(index).json")
    }

    func entry(_ scope: PageScope, _ index: UInt32) throws -> LedgerEntry? {
        try entry(scopeDirectory: scope.directoryName, index: index)
    }

    /// The best available estimate of first receipt for a pre-clock archive.
    /// Only the one-time backfill may use this, since a restore can advance it.
    func legacyReceiptTime(_ entry: LedgerEntry) throws -> Date? {
        let pointer = try lookup(entry.scope.directoryName, entry.index)
        do {
            let metadata = try FileManager.default.attributesOfItem(atPath: pointer.path)
            guard metadata[.type] as? FileAttributeType == .typeRegular else { return nil }
            return metadata[.modificationDate] as? Date
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            return nil
        } catch let error as NSError where error.domain == NSCocoaErrorDomain &&
            [NSFileReadNoSuchFileError, NSFileNoSuchFileError].contains(error.code) {
            return nil
        }
    }

    func hasLookup(_ scope: PageScope, _ index: UInt32) throws -> Bool {
        let pointer = try lookup(scope.directoryName, index)
        guard try LocalFiles.exists(pointer) else { return false }
        let type = try FileManager.default.attributesOfItem(atPath: pointer.path)[.type] as? FileAttributeType
        return type == .typeRegular
    }

    func entry(scopeDirectory: String, index: UInt32) throws -> LedgerEntry? {
        guard let location = try location(for: scopeDirectory, index) else { return nil }
        return try readEntry(at: location, scopeDirectory: scopeDirectory, index: index)
    }

    private func location(for scopeDirectory: String, _ index: UInt32) throws -> Location? {
        let pointer = try lookup(scopeDirectory, index)
        guard try LocalFiles.exists(pointer) else { return nil }
        return try decoder.decode(Location.self, from: files.read(pointer))
    }

    private func readEntry(at location: Location, scopeDirectory: String, index: UInt32) throws -> LedgerEntry {
        let entry = try record(at: location)
        guard entry.scope.directoryName == scopeDirectory, entry.index == index else { throw CoreError.corruptLedger }
        return entry
    }

    /// Accept only the exact canonical pointer that is currently published for this record.
    func duplicateLookup(_ bytes: Data) throws -> LedgerEntry {
        let location = try decoder.decode(Location.self, from: bytes)
        guard try encoder.encode(location) == bytes else { throw CoreError.corruptLedger }
        let entry = try record(at: location)
        guard try files.read(lookup(entry.scope.directoryName, entry.index)) == bytes else {
            throw CoreError.corruptLedger
        }
        return entry
    }

    private func record(at location: Location) throws -> LedgerEntry {
        try decode(Self.recordBytes(at: location, directory: directory))
    }

    /// Read one already-published pointer without constructing another ledger
    /// writer. The caller must also check route, page bytes and receipt.
    static func previewEntry(_ pointer: Data, root: URL, scope: PageScope, index: UInt32) throws -> LedgerEntry {
        let decoder = JSONDecoder()
        let location = try decoder.decode(Location.self, from: pointer)
        let bytes = try recordBytes(at: location, directory: root.appendingPathComponent("ledger"), preview: true)
        guard bytes.last == 10 else { throw CoreError.corruptLedger }
        let entry = try decoder.decode(LedgerEntry.self, from: bytes)
        guard entry.verified, entry.scope == scope, entry.index == index,
              entry.classification == .audio else { throw CoreError.corruptLedger }
        return entry
    }

    private static func recordBytes(at location: Location, directory: URL, preview: Bool = false) throws -> Data {
        let name = location.segment
        guard name == "ledger.jsonl" || (name.hasSuffix(".jsonl") && UUID(uuidString: String(name.dropLast(6))) != nil),
              location.offset <= UInt64(Int64.max) - UInt64(Self.maximumRecordSize),
              (1...Self.maximumRecordSize).contains(location.length) else { throw CoreError.corruptLedger }
        let log = directory.appendingPathComponent(name)
        try LocalFiles.checkPath(log)
        if preview {
            let attributes = try FileManager.default.attributesOfItem(atPath: log.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  (attributes[.referenceCount] as? NSNumber)?.intValue == 1 else { throw CoreError.unsafePath }
        }
        let reader = try FileHandle(forReadingFrom: log)
        defer { try? reader.close() }
        try reader.seek(toOffset: location.offset)
        guard let bytes = try reader.read(upToCount: location.length), bytes.count == location.length,
              SHA256.hex(bytes) == location.digest else { throw CoreError.corruptLedger }
        return bytes
    }

    private func decode(_ bytes: Data) throws -> LedgerEntry {
        guard bytes.last == 10 else { throw CoreError.corruptLedger }
        let entry = try decoder.decode(LedgerEntry.self, from: bytes)
        if entry.scope != lastValidatedScope {
            _ = try PageScope(device: entry.scope.device, session: entry.scope.session, epoch: entry.scope.epoch)
            lastValidatedScope = entry.scope
            lastValidatedScopeDirectory = entry.scope.directoryName
        }
        guard entry.verified, entry.sha256.utf8.count == 64, entry.sha256.utf8.allSatisfy({
            (48...57).contains($0) || (97...102).contains($0)
        }) else { throw CoreError.corruptLedger }
        return entry
    }

    private func scopeDirectoryName(for scope: PageScope) -> String {
        if scope == lastValidatedScope { return lastValidatedScopeDirectory }
        return scope.directoryName
    }

    private func publish(_ entry: LedgerEntry, bytes: Data, offset: UInt64, name: String) throws {
        let location = Location(segment: name, offset: offset, length: bytes.count, digest: SHA256.hex(bytes))
        try files.writeOnce(encoder.encode(location), to: lookup(scopeDirectoryName(for: entry.scope), entry.index))
    }

    func append(_ entry: LedgerEntry) throws {
        let bytes = try encoder.encode(entry) + Data([10])
        try files.append(bytes, through: handle, at: segment)
        let start = offset
        offset += UInt64(bytes.count)
        try publish(entry, bytes: bytes, offset: start, name: segment.lastPathComponent)
        committedEntries.append(entry)
    }

    private func existingLookupIndices(for scopeDirectory: String) throws -> Set<UInt32> {
        let scopeDir = directory.appendingPathComponent("index/\(scopeDirectory)")
        try LocalFiles.checkPath(scopeDir)
        let stream: LocalFiles.DirectoryStream
        do {
            stream = try LocalFiles.openDirectoryStream(scopeDir)
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            return []
        }
        defer { closedir(stream) }
        var indices = Set<UInt32>()
        while true {
            errno = 0
            guard let ent = readdir(stream) else {
                if errno != 0 { throw LocalFiles.posixError() }
                break
            }
            let bytes = UnsafeRawPointer(LocalFiles.direntNamePointer(ent)).assumingMemoryBound(to: UInt8.self)
            var value: UInt64 = 0
            var i = 0
            while i < 10 && bytes[i] >= 48 && bytes[i] <= 57 {
                value = value * 10 + UInt64(bytes[i] - 48)
                if value > UInt64(UInt32.max) { break }
                i += 1
            }
            if i > 0, (i == 1 || bytes[0] != 48), value <= UInt64(UInt32.max),
               bytes[i] == 46,      // '.'
               bytes[i + 1] == 106, // 'j'
               bytes[i + 2] == 115, // 's'
               bytes[i + 3] == 111, // 'o'
               bytes[i + 4] == 110, // 'n'
               bytes[i + 5] == 0 {
                indices.insert(UInt32(value))
            }
        }
        return indices
    }

    private func recover(excluding current: String, verifyAllLookups: Bool,
                         onRecoveredEntry: (LedgerEntry) -> Void) throws {
        var existingLookups: [String: Set<UInt32>] = [:]
        var seenEntries: [String: [UInt32: (entry: LedgerEntry, slot: Int)]] = [:]

        func restoreLookup(_ entry: LedgerEntry, bytes: Data, offset: UInt64, name: String) throws {
            // A repaired lookup has today's mtime. Persist the veto first so
            // even a crash after repair cannot give an old page a new date.
            if try !LocalFiles.exists(RecordingTime.backfillMarker(in: root)) {
                let hold = try RecordingTime.hold(in: root, scope: entry.scope, index: entry.index)
                if try !LocalFiles.exists(hold) { try files.writeOnce(Data([1]), to: hold) }
            }
            try publish(entry, bytes: bytes, offset: offset, name: name)
        }

        func lookupSet(for scope: String) throws -> Set<UInt32> {
            if let cached = existingLookups[scope] { return cached }
            let loaded = try existingLookupIndices(for: scope)
            existingLookups[scope] = loaded
            return loaded
        }

        try forEachSegment { url in
            let segmentName = url.lastPathComponent
            guard segmentName != current else { return }
            let sealURL = url.appendingPathExtension("sealed")
            let sealed = try LocalFiles.exists(sealURL)
            if sealed {
                let length = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber
                guard let length, try files.read(sealURL) == Data(String(length.uint64Value).utf8) else {
                    throw CoreError.corruptLedger
                }
                if length.uint64Value == 0 { return }
            } else {
                try LocalFiles.checkPath(url)
                let recoveringHandle = try FileHandle(forUpdating: url)
                defer { try? recoveringHandle.close() }
                try LocalFiles.sync(recoveringHandle)
            }
            // A seal proves the expected length. For already-sealed segments on ordinary opens, verify every JSON
            // record sequentially and check lookup presence via directory listing instead of opening 100k+ individual
            // Class B lookup files. Unsealed segments and explicit integrity repairs still verify every lookup digest.
            let fastSealed = sealed && !verifyAllLookups
            let torn = try Self.readRecords(url) { bytes, offset in
                let recovered = try self.decode(bytes)
                let scope = self.scopeDirectoryName(for: recovered.scope)
                if fastSealed {
                    if let prior = seenEntries[scope]?[recovered.index] {
                        if prior.entry == recovered { return }
                        guard prior.entry.rawPath == recovered.rawPath, prior.entry.sha256 == recovered.sha256 else {
                            throw CoreError.conflict
                        }
                        // Legacy duplicate differed in metadata; reconcile against the authoritative lookup file.
                        if let authoritative = try self.entry(scopeDirectory: scope, index: recovered.index) {
                            self.committedEntries[prior.slot] = authoritative
                            seenEntries[scope]?[recovered.index] = (authoritative, prior.slot)
                        }
                        return
                    }
                    let present = try lookupSet(for: scope)
                    if !present.contains(recovered.index) {
                        try restoreLookup(recovered, bytes: bytes, offset: offset, name: segmentName)
                        existingLookups[scope, default: []].insert(recovered.index)
                    }
                    let slot = self.committedEntries.count
                    seenEntries[scope, default: [:]][recovered.index] = (recovered, slot)
                    self.committedEntries.append(recovered)
                    onRecoveredEntry(recovered)
                    return
                }
                let present = try lookupSet(for: scope)
                guard present.contains(recovered.index), let location = try self.location(for: scope, recovered.index) else {
                    try restoreLookup(recovered, bytes: bytes, offset: offset, name: segmentName)
                    existingLookups[scope, default: []].insert(recovered.index)
                    if let prior = seenEntries[scope]?[recovered.index] {
                        guard prior.entry.rawPath == recovered.rawPath, prior.entry.sha256 == recovered.sha256 else {
                            throw CoreError.conflict
                        }
                        self.committedEntries[prior.slot] = recovered
                        seenEntries[scope]?[recovered.index] = (recovered, prior.slot)
                        return
                    }
                    let slot = self.committedEntries.count
                    seenEntries[scope, default: [:]][recovered.index] = (recovered, slot)
                    self.committedEntries.append(recovered)
                    onRecoveredEntry(recovered)
                    return
                }
                if location.segment == segmentName && location.offset == offset {
                    guard location.length == bytes.count, location.digest == SHA256.hex(bytes) else {
                        throw CoreError.corruptLedger
                    }
                    if let prior = seenEntries[scope]?[recovered.index] {
                        guard prior.entry.rawPath == recovered.rawPath, prior.entry.sha256 == recovered.sha256 else {
                            throw CoreError.conflict
                        }
                        self.committedEntries[prior.slot] = recovered
                        seenEntries[scope]?[recovered.index] = (recovered, prior.slot)
                        return
                    }
                    let slot = self.committedEntries.count
                    seenEntries[scope, default: [:]][recovered.index] = (recovered, slot)
                    self.committedEntries.append(recovered)
                    onRecoveredEntry(recovered)
                    return
                }
                // Legacy M0 may have duplicate rows for an identical raw page.
                let prior = try self.readEntry(at: location, scopeDirectory: scope, index: recovered.index)
                guard prior.rawPath == recovered.rawPath, prior.sha256 == recovered.sha256 else {
                    throw CoreError.conflict
                }
            }
            if !torn.isEmpty {
                // Keep the original segment so existing pointers remain valid.
                let evidence = root.appendingPathComponent("recovery/ledger/\(segmentName).torn")
                if sealed {
                    guard try LocalFiles.exists(evidence), try files.read(evidence) == torn else {
                        throw CoreError.corruptLedger
                    }
                } else {
                    try files.writeOnce(torn, to: evidence)
                }
            }
            if !sealed { try seal(url) }
        }
    }

    func forEachEntry(_ body: (LedgerEntry) throws -> Void) throws {
        for entry in committedEntries {
            try body(entry)
        }
    }

    func validateSegmentLengths() throws {
        let size = try FileManager.default.attributesOfItem(atPath: segment.path)[.size] as? NSNumber
        guard size?.uint64Value == offset else { throw CoreError.corruptLedger }
    }

    private func forEachSegment(_ body: (URL) throws -> Void) throws {
        var traversalError: Error?
        guard let entries = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil,
                                                           options: [.skipsSubdirectoryDescendants], errorHandler: { _, error in
            traversalError = error
            return false
        }) else {
            throw CoreError.corruptLedger
        }
        for case let url as URL in entries where url.pathExtension == "jsonl" { try body(url) }
        if let traversalError { throw traversalError }
    }

    /// Stream fixed-size blocks. Only an unterminated final line is recoverable.
    @discardableResult
    static func readRecords(_ url: URL, _ body: (Data, UInt64) throws -> Void) throws -> Data {
        try LocalFiles.checkPath(url)
        let stream = try FileHandle(forReadingFrom: url)
        defer { try? stream.close() }
        var pending = Data()
        pending.reserveCapacity(512)
        var offset: UInt64 = 0
        while let chunk = try stream.read(upToCount: 256 * 1024), !chunk.isEmpty {
            try chunk.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
                guard let base = buffer.baseAddress else { return }
                var start = 0
                while start < buffer.count {
                    let current = base.advanced(by: start)
                    guard let newline = memchr(current, 10, buffer.count - start) else {
                        pending.append(contentsOf: UnsafeRawBufferPointer(rebasing: buffer[start...]))
                        break
                    }
                    let end = base.distance(to: UnsafeRawPointer(newline)) + 1
                    pending.append(contentsOf: UnsafeRawBufferPointer(rebasing: buffer[start..<end]))
                    guard pending.count <= maximumRecordSize else { throw CoreError.corruptLedger }
                    try body(pending, offset)
                    offset += UInt64(pending.count)
                    pending.removeAll(keepingCapacity: true)
                    start = end
                }
            }
            guard pending.count <= maximumRecordSize else { throw CoreError.corruptLedger }
        }
        return pending
    }
}
