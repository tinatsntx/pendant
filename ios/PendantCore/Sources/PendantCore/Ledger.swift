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
        let parts = name.split(separator: "-", maxSplits: 1)
        guard parts.count == 2, parts[0].first == "d",
              let deviceLength = Int(parts[0].dropFirst()), (1...80).contains(deviceLength) else { return false }
        let device = parts[1].prefix(deviceLength)
        let suffix = parts[1].dropFirst(deviceLength)
        guard suffix.hasPrefix("-s") else { return false }
        let sessionAndEpoch = suffix.dropFirst(2)
        guard let separator = sessionAndEpoch.range(of: "-e"),
              let session = UInt32(sessionAndEpoch[..<separator.lowerBound]),
              let scope = try? PageScope(device: String(device), session: session,
                                        epoch: String(sessionAndEpoch[separator.upperBound...])) else { return false }
        return scope.directoryName == name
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

    init(root: URL, files: any DurableFiles, local: LocalFiles,
         onRecoveredEntry: (LedgerEntry) -> Void = { _ in }) throws {
        self.root = root
        self.files = files
        directory = root.appendingPathComponent("ledger")
        segment = directory.appendingPathComponent(UUID().uuidString + ".jsonl")
        try LocalFiles.directory(directory)
        encoder.outputFormatting = [.sortedKeys]
        handle = try local.create(segment)
        try LocalFiles.syncDirectory(directory)
        try recover(excluding: segment.lastPathComponent, onRecoveredEntry: onRecoveredEntry)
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

    private func lookup(_ scopeDirectory: String, _ index: UInt32) -> URL {
        directory.appendingPathComponent("index/\(scopeDirectory)/\(index).json")
    }

    func entry(_ scope: PageScope, _ index: UInt32) throws -> LedgerEntry? {
        try entry(scopeDirectory: scope.directoryName, index: index)
    }

    func hasLookup(_ scope: PageScope, _ index: UInt32) throws -> Bool {
        let pointer = lookup(scope.directoryName, index)
        guard try LocalFiles.exists(pointer) else { return false }
        let type = try FileManager.default.attributesOfItem(atPath: pointer.path)[.type] as? FileAttributeType
        return type == .typeRegular
    }

    func entry(scopeDirectory: String, index: UInt32) throws -> LedgerEntry? {
        guard let location = try location(for: scopeDirectory, index) else { return nil }
        return try readEntry(at: location, scopeDirectory: scopeDirectory, index: index)
    }

    private func location(for scopeDirectory: String, _ index: UInt32) throws -> Location? {
        let pointer = lookup(scopeDirectory, index)
        guard try LocalFiles.exists(pointer) else { return nil }
        return try decoder.decode(Location.self, from: files.read(pointer))
    }

    private func readEntry(at location: Location, scopeDirectory: String, index: UInt32) throws -> LedgerEntry {
        let name = location.segment
        guard name == "ledger.jsonl" || (name.hasSuffix(".jsonl") && UUID(uuidString: String(name.dropLast(6))) != nil),
              (1...Self.maximumRecordSize).contains(location.length) else { throw CoreError.corruptLedger }
        let log = directory.appendingPathComponent(name)
        try LocalFiles.checkPath(log)
        let reader = try FileHandle(forReadingFrom: log)
        defer { try? reader.close() }
        try reader.seek(toOffset: location.offset)
        guard let bytes = try reader.read(upToCount: location.length), bytes.count == location.length,
              SHA256.hex(bytes) == location.digest else { throw CoreError.corruptLedger }
        let entry = try decode(bytes)
        guard entry.scope.directoryName == scopeDirectory, entry.index == index else { throw CoreError.corruptLedger }
        return entry
    }

    private func decode(_ bytes: Data) throws -> LedgerEntry {
        guard bytes.last == 10 else { throw CoreError.corruptLedger }
        let entry = try decoder.decode(LedgerEntry.self, from: bytes)
        _ = try PageScope(device: entry.scope.device, session: entry.scope.session, epoch: entry.scope.epoch)
        guard entry.verified, entry.sha256.utf8.count == 64, entry.sha256.utf8.allSatisfy({
            (48...57).contains($0) || (97...102).contains($0)
        }) else { throw CoreError.corruptLedger }
        return entry
    }

    private func publish(_ entry: LedgerEntry, bytes: Data, offset: UInt64, name: String) throws {
        let location = Location(segment: name, offset: offset, length: bytes.count, digest: SHA256.hex(bytes))
        try files.writeOnce(encoder.encode(location), to: lookup(entry.scope.directoryName, entry.index))
    }

    func append(_ entry: LedgerEntry) throws {
        let bytes = try encoder.encode(entry) + Data([10])
        try files.append(bytes, through: handle, at: segment)
        let start = offset
        offset += UInt64(bytes.count)
        try publish(entry, bytes: bytes, offset: start, name: segment.lastPathComponent)
    }

    private func recover(excluding current: String, onRecoveredEntry: (LedgerEntry) -> Void) throws {
        try forEachSegment { url in
            guard url.lastPathComponent != current else { return }
            let sealURL = url.appendingPathExtension("sealed")
            let sealed = try LocalFiles.exists(sealURL)
            if sealed {
                let length = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber
                guard let length, try files.read(sealURL) == Data(String(length.uint64Value).utf8) else {
                    throw CoreError.corruptLedger
                }
            } else {
                try LocalFiles.checkPath(url)
                let recoveringHandle = try FileHandle(forUpdating: url)
                defer { try? recoveringHandle.close() }
                try LocalFiles.sync(recoveringHandle)
            }
            // A seal proves the expected length. The segment remains authoritative
            // if a derived lookup file disappeared while the archive was closed.
            let torn = try Self.readRecords(url) { bytes, offset in
                let recovered = try self.decode(bytes)
                let scope = recovered.scope.directoryName
                guard let location = try self.location(for: scope, recovered.index) else {
                    try self.publish(recovered, bytes: bytes, offset: offset, name: url.lastPathComponent)
                    onRecoveredEntry(recovered)
                    return
                }
                if location.segment == url.lastPathComponent && location.offset == offset {
                    guard location.length == bytes.count, location.digest == SHA256.hex(bytes) else {
                        throw CoreError.corruptLedger
                    }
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
                let evidence = root.appendingPathComponent("recovery/ledger/\(url.lastPathComponent).torn")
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
        try forEachSegment { url in
            _ = try Self.readRecords(url) { bytes, offset in
                let entry = try self.decode(bytes)
                // Legacy M0 segments may contain several rows for an identical page.
                let path = self.lookup(entry.scope.directoryName, entry.index)
                let location = try self.decoder.decode(Location.self, from: self.files.read(path))
                if location.segment == url.lastPathComponent && location.offset == offset {
                    guard SHA256.hex(bytes) == location.digest else { throw CoreError.corruptLedger }
                    try body(entry)
                }
            }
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
        var offset: UInt64 = 0
        while let chunk = try stream.read(upToCount: 64 * 1024), !chunk.isEmpty {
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
