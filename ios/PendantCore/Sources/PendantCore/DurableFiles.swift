import Foundation
#if os(iOS) && !targetEnvironment(simulator)
import PendantFileProtection
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public enum ArchiveProtection: Sendable {
    case completeUntilFirstUserAuthentication
    case completeUnlessOpen

}

/// Replaces one metadata file with a synced temporary file in the same directory.
public enum DurableReplacement {
    public enum Stage { case written, fileSynced, renamed, directorySynced }

    public static func syncDirectory(_ path: URL) throws {
        try LocalFiles.syncDirectory(path)
    }

    public static func write(_ bytes: Data, to path: URL, protection: Data.WritingOptions,
                             checkpoint: (Stage) throws -> Void = { _ in }) throws {
        try writePrepared(bytes, to: path, protection: protection, prepareTemporary: { _ in }, checkpoint: checkpoint)
    }

    /// Apply metadata such as backup exclusion to the same inode before durable publication.
    public static func writePrepared(_ bytes: Data, to path: URL, protection: Data.WritingOptions,
                                     prepareTemporary: (URL) throws -> Void,
                                     checkpoint: (Stage) throws -> Void = { _ in }) throws {
        let root = path.deletingLastPathComponent()
        let temporary = root.appending(path: ".pending-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try bytes.write(to: temporary, options: [.withoutOverwriting, protection])
        try prepareTemporary(temporary)
        try checkpoint(.written)
        let handle = try FileHandle(forUpdating: temporary)
        defer { try? handle.close() }
        try LocalFiles.sync(handle)
        try checkpoint(.fileSynced)
        guard rename(temporary.path, path.path) == 0 else { throw LocalFiles.posixError() }
        try checkpoint(.renamed)
        try syncDirectory(root)
        try checkpoint(.directorySynced)
    }
}

protocol DurableFiles: AnyObject {
    func read(_ url: URL) throws -> Data
    func writeOnce(_ bytes: Data, to url: URL) throws
    func append(_ bytes: Data, through handle: FileHandle, at url: URL) throws
}

final class LocalFiles: DurableFiles {
    enum Stage: CaseIterable {
        case pageWritten, pageRenamed, ledgerWritten, ledgerSynced
    }

    let protection: ArchiveProtection
    private let beforePublish: (URL) -> Void
    private let stage: (Stage) -> Void

    init(protection: ArchiveProtection = .completeUntilFirstUserAuthentication,
         beforePublish: @escaping (URL) -> Void = { _ in }, stage: @escaping (Stage) -> Void = { _ in }) {
        self.protection = protection
        self.beforePublish = beforePublish
        self.stage = stage
    }

    static func sync(_ handle: FileHandle) throws {
        #if canImport(Darwin) && !targetEnvironment(simulator)
        while fcntl(handle.fileDescriptor, F_FULLFSYNC) != 0 {
            if errno != EINTR { throw posixError() }
        }
        #else
        try handle.synchronize()
        #endif
    }

    static func posixError() -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }

    static func syncDirectory(_ url: URL) throws {
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw posixError() }
        defer { _ = close(fd) }
        while fsync(fd) != 0 {
            if errno != EINTR { throw posixError() }
        }
    }

    static func directory(_ url: URL) throws {
        let manager = FileManager.default
        if manager.fileExists(atPath: url.path) {
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else { throw CoreError.unsafePath }
            return
        }
        let parent = url.deletingLastPathComponent()
        try directory(parent)
        try manager.createDirectory(at: url, withIntermediateDirectories: false)
        try syncDirectory(parent)
    }

    static func checkPath(_ url: URL) throws {
        guard url.isFileURL, url.standardizedFileURL.path == url.resolvingSymlinksInPath().path else { throw CoreError.unsafePath }
    }

    func read(_ url: URL) throws -> Data {
        try Self.checkPath(url)
        return try Data(contentsOf: url)
    }

    /// The type of the entry itself, never of a link's target, or nil if nothing is there. Throws for a link on the way.
    static func entryType(_ url: URL) throws -> mode_t? {
        try checkPath(url.deletingLastPathComponent())
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw posixError()
        }
        return info.st_mode & S_IFMT
    }

    /// Nil if nothing is there. Only a regular file is opened, because reading a pipe could block for good.
    static func readRegular(_ url: URL, upTo limit: Int) throws -> Data? {
        guard let type = try entryType(url) else { return nil }
        guard type == S_IFREG else { throw CoreError.unsafePath }
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        return try FileHandle(fileDescriptor: fd, closeOnDealloc: true).read(upToCount: limit) ?? Data()
    }

    func create(_ url: URL) throws -> FileHandle {
        let fd: Int32
        // Simulator tests exercise the archive on the Mac's filesystem.
        // File protection classes are measured on the physical iPhone.
        #if os(iOS) && !targetEnvironment(simulator)
        fd = pendant_open_protected_file(url.path, protection == .completeUnlessOpen ? 1 : 0)
        #else
        fd = open(url.path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC | O_NOFOLLOW, mode_t(S_IRUSR | S_IWUSR))
        #endif
        guard fd >= 0 else { throw Self.posixError() }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    func writeOnce(_ bytes: Data, to url: URL) throws {
        try Self.checkPath(url)
        let parent = url.deletingLastPathComponent()
        try Self.directory(parent)
        if FileManager.default.fileExists(atPath: url.path) {
            let existing = try FileHandle(forUpdating: url)
            defer { try? existing.close() }
            guard try existing.read(upToCount: bytes.count + 1) ?? Data() == bytes else { throw CoreError.conflict }
            try Self.sync(existing)
            try Self.syncDirectory(parent)
            return
        }

        let temporary = parent.appendingPathComponent(".pending-" + UUID().uuidString)
        let handle = try create(temporary)
        defer { try? handle.close() }
        try handle.write(contentsOf: bytes)
        if url.pathExtension == "page" { stage(.pageWritten) }
        try Self.sync(handle)
        try handle.seek(toOffset: 0)
        guard try handle.read(upToCount: bytes.count + 1) ?? Data() == bytes else { throw CoreError.storageFailure }
        try handle.close()
        beforePublish(url)
        try FileManager.default.moveItem(at: temporary, to: url)
        if url.pathExtension == "page" { stage(.pageRenamed) }
        try Self.syncDirectory(parent)
    }

    /// Only for clock migration under the exclusive archive writer. Push each
    /// inode's data to the device before publishing, but defer the device cache
    /// flush and directory syncs to finishBackfill. Never use for live capture.
    func publishBackfill(_ bytes: Data, to url: URL, replacingTorn: Bool) throws {
        try Self.checkPath(url)
        let parent = url.deletingLastPathComponent().standardizedFileURL
        let temporary = parent.appendingPathComponent(".pending-" + UUID().uuidString)
        guard temporary.deletingLastPathComponent().standardizedFileURL.path == parent.path else {
            throw CoreError.unsafePath
        }
        try Self.checkPath(temporary)
        let handle = try create(temporary)
        defer { try? handle.close() }
        try handle.write(contentsOf: bytes)
        while fsync(handle.fileDescriptor) != 0 {
            if errno != EINTR { throw Self.posixError() }
        }
        try handle.close()
        beforePublish(url)
        if replacingTorn {
            guard rename(temporary.path, url.path) == 0 else { throw Self.posixError() }
        } else {
            try FileManager.default.moveItem(at: temporary, to: url)
        }
    }

    static func finishBackfill(scopes: Set<URL>, lastReceipt: URL) throws {
        // Include scopes published during an interrupted run. Even if every
        // receipt exists, its rename may still need the directory sync.
        for directory in scopes { try syncDirectory(directory) }
        let handle = try FileHandle(forUpdating: lastReceipt)
        defer { try? handle.close() }
        try sync(handle)
    }

    func append(_ bytes: Data, through handle: FileHandle, at url: URL) throws {
        let offset = try handle.offset()
        try handle.write(contentsOf: bytes)
        stage(.ledgerWritten)
        try Self.sync(handle)
        stage(.ledgerSynced)
        try handle.seek(toOffset: offset)
        guard try handle.read(upToCount: bytes.count) == bytes else { throw CoreError.corruptLedger }
    }

    static func exists(_ url: URL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 { return true }
        if errno == ENOENT { return false }
        throw posixError()
    }

    #if canImport(Darwin)
    typealias DirectoryStream = UnsafeMutablePointer<DIR>
    #else
    typealias DirectoryStream = OpaquePointer
    #endif

    /// Opens a directory stream without following symlinks on the final component.
    static func openDirectoryStream(_ url: URL) throws -> DirectoryStream {
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        guard let stream = fdopendir(fd) else {
            let error = posixError()
            _ = close(fd)
            throw error
        }
        return stream
    }

    /// Returns a pointer directly to `dirent.d_name` without copying the full fixed-size C array
    /// (safe for Darwin's variable-length `d_reclen` directory entries).
    static func direntNamePointer(_ entry: UnsafeMutablePointer<dirent>) -> UnsafePointer<CChar> {
        UnsafeRawPointer(entry)
            .advanced(by: MemoryLayout<dirent>.offset(of: \.d_name)!)
            .assumingMemoryBound(to: CChar.self)
    }
}

final class ArchiveWriterLock {
    private let handle: FileHandle

    init(_ url: URL) throws {
        try LocalFiles.checkPath(url)
        let fd = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, mode_t(S_IRUSR | S_IWUSR))
        guard fd >= 0 else { throw LocalFiles.posixError() }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            if errno == EWOULDBLOCK { throw CoreError.archiveBusy }
            throw LocalFiles.posixError()
        }
    }
}
