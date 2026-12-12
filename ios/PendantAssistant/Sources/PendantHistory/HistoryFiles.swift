import Foundation

/// Why a file or folder in an export could not be used. Carries no path or content.
enum HistoryFileFailure: Error, Equatable {
    /// A link where a file or folder was expected. Links are never followed.
    case link
    /// Not a regular file, or not a folder, or a file with other hard links.
    case wrongType
    case tooLarge
    case unreadable
}

// The C calls, under names no method here shadows.
private func posixOpen(_ path: String, _ flags: Int32) -> Int32 { open(path, flags) }
private func posixRead(_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int) -> Int { read(descriptor, buffer, count) }

/// A folder opened by descriptor. Every child is opened relative to it with `O_NOFOLLOW`, so a link put in
/// place of a file or folder is refused, never followed, and a folder swapped after it was opened
/// redirects nothing. Only ever opened for reading: nothing here can create, change or remove a file.
final class HistoryReadFolder: @unchecked Sendable {
    let descriptor: Int32
    /// For listing names only. Every open goes through `descriptor`.
    let path: String

    private init(descriptor: Int32, path: String) {
        self.descriptor = descriptor
        self.path = path
    }

    deinit { close(descriptor) }

    /// Opens a folder by its resolved path. The path must already be resolved (`realpath`), so its last
    /// part is not a link; if it has become one since, the open fails.
    static func open(resolvedPath: String) throws(HistoryFileFailure) -> HistoryReadFolder {
        let descriptor = posixOpen(resolvedPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw failure(errno) }
        return HistoryReadFolder(descriptor: descriptor, path: resolvedPath)
    }

    /// The child folder `name`, or nil when there is none.
    func folder(_ name: String) throws(HistoryFileFailure) -> HistoryReadFolder? {
        guard Self.isPlainName(name) else { throw .unreadable }
        let child = openat(descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard child >= 0 else {
            if errno == ENOENT { return nil }
            throw Self.failure(errno)
        }
        return HistoryReadFolder(descriptor: child, path: path + "/" + name)
    }

    /// The names in the folder, sorted. Hidden names (starting with a dot) are included.
    func names() throws(HistoryFileFailure) -> [String] {
        do {
            return try FileManager.default.contentsOfDirectory(atPath: path).sorted()
        } catch {
            throw .unreadable
        }
    }

    /// What `name` is, without following a link. Nil when it does not exist.
    func kind(of name: String) -> FileKind? {
        guard Self.isPlainName(name) else { return nil }
        var info = stat()
        guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return nil }
        switch info.st_mode & S_IFMT {
        case S_IFREG: return .file
        case S_IFDIR: return .folder
        case S_IFLNK: return .link
        default: return .other
        }
    }

    enum FileKind: Equatable { case file, folder, link, other }

    /// The whole file `name`, at most `limit` bytes. Nil when it does not exist.
    func read(_ name: String, limit: Int) throws(HistoryFileFailure) -> Data? {
        guard let file = try open(name, limit: Int64(limit)) else { return nil }
        var data = Data()
        data.reserveCapacity(Int(min(file.size, Int64(limit))))
        while let chunk = try file.next(maximum: 1 << 20) {
            data.append(chunk)
            guard data.count <= limit else { throw .tooLarge }
        }
        return data
    }

    /// The file `name` opened for reading in pieces. Nil when it does not exist. It must be a regular file
    /// with one link, no larger than `limit`.
    func open(_ name: String, limit: Int64) throws(HistoryFileFailure) -> HistoryReadFile? {
        guard Self.isPlainName(name) else { throw .unreadable }
        let file = openat(descriptor, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else {
            if errno == ENOENT { return nil }
            throw Self.failure(errno)
        }
        var info = stat()
        guard fstat(file, &info) == 0 else {
            close(file)
            throw .unreadable
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            close(file)
            throw .wrongType
        }
        guard Int64(info.st_size) <= limit else {
            close(file)
            throw .tooLarge
        }
        return HistoryReadFile(descriptor: file, size: Int64(info.st_size), limit: limit)
    }

    /// A single path component: not empty, not `.` or `..`, no `/` and no NUL.
    static func isPlainName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.utf8.contains(47) && !name.utf8.contains(0)
            && name.utf8.count <= 255
    }

    static func failure(_ code: Int32) -> HistoryFileFailure {
        switch code {
        case ELOOP: .link
        case ENOTDIR: .wrongType
        default: .unreadable
        }
    }
}

/// An open regular file, read in bounded pieces. It never reads more than its limit, even if the file
/// grows while it is read.
final class HistoryReadFile: @unchecked Sendable {
    let descriptor: Int32
    /// The size when it was opened.
    let size: Int64
    private let limit: Int64
    private var consumed: Int64 = 0

    init(descriptor: Int32, size: Int64, limit: Int64) {
        self.descriptor = descriptor
        self.size = size
        self.limit = limit
    }

    deinit { close(descriptor) }

    /// The next piece, or nil at the end. Throws `.tooLarge` once more than the limit has been read.
    func next(maximum: Int) throws(HistoryFileFailure) -> Data? {
        var buffer = [UInt8](repeating: 0, count: maximum)
        while true {
            let count = buffer.withUnsafeMutableBytes { posixRead(descriptor, $0.baseAddress, maximum) }
            if count < 0 {
                if errno == EINTR { continue }
                throw .unreadable
            }
            if count == 0 { return nil }
            consumed += Int64(count)
            guard consumed <= limit else { throw .tooLarge }
            return Data(buffer[0..<count])
        }
    }
}
