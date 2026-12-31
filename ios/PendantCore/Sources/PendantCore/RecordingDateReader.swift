import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Kept by one worker for a bounded read. Each child is opened relative to
/// a checked parent. Replacing any directory makes earlier handles unusable.
final class ArchiveReadDirectory {
    let fd: Int32
    let name: String
    let parent: ArchiveReadDirectory?
    let device: dev_t
    let inode: ino_t

    init?(_ name: String, in parent: ArchiveReadDirectory? = nil) {
        guard !name.utf8.contains(0), parent == nil ? name.hasPrefix("/") : Self.childName(name) else { return nil }
        let flags = O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW
        let fd = parent.map { openat($0.fd, name, flags) } ?? open(name, flags)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0 else { _ = close(fd); return nil }
        self.fd = fd
        self.name = name
        self.parent = parent
        device = info.st_dev
        inode = info.st_ino
    }

    deinit { _ = close(fd) }

    // A descriptor stays valid if its folder is renamed or swapped.
    // Recheck the path to the root before accepting a file.
    var current: Bool {
        var info = stat()
        let result: Int32
        if let parent {
            guard parent.current else { return false }
            result = fstatat(parent.fd, name, &info, AT_SYMLINK_NOFOLLOW)
        } else {
            result = lstat(name, &info)
        }
        return result == 0 && info.st_dev == device && info.st_ino == inode &&
            (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR)
    }

    private static func childName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.utf8.contains(0) && !name.utf8.contains(UInt8(ascii: "/"))
    }

    /// A complete published file or one exact ledger record. An open file
    /// descriptor alone cannot prove its directory or name is still current.
    func contents(_ name: String, maximum: Int, recordOffset: UInt64? = nil) throws -> Data {
        guard Self.childName(name), maximum > 0, maximum <= 4 * 1024 * 1024 else { throw CoreError.unsafePath }
        let file = openat(fd, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard file >= 0 else { throw CoreError.storageFailure }
        defer { _ = close(file) }
        var info = stat()
        guard fstat(file, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              info.st_nlink == 1, info.st_size > 0 else { throw CoreError.unsafePath }
        let offset = recordOffset ?? 0
        let size = UInt64(info.st_size)
        guard offset <= size, recordOffset == nil ? size <= UInt64(maximum) : UInt64(maximum) <= size - offset
        else { throw CoreError.storageFailure }
        let count = recordOffset == nil ? Int(size) : maximum
        var data = Data(count: count)
        let got = data.withUnsafeMutableBytes { pread(file, $0.baseAddress, $0.count, off_t(offset)) }
        var live = stat()
        guard got == count, fstatat(fd, name, &live, AT_SYMLINK_NOFOLLOW) == 0,
              live.st_dev == info.st_dev, live.st_ino == info.st_ino, live.st_size == info.st_size,
              live.st_nlink == 1, current else { throw CoreError.storageFailure }
        return data
    }
}

extension RecordingTime {
    /// One reader per scan worker or transcript. Reuse checked directory
    /// descriptors, never a trust decision or the contents of a receipt.
    /// Deliberately not Sendable. No file is opened for writing.
    public final class ReceiptReader {
        private typealias Folder = ArchiveReadDirectory
        private let holds: Folder
        private let lookups: Folder
        private var active: (scope: PageScope, dates: Folder, entries: Folder)?

        public init?(in root: URL) {
            guard (try? LocalFiles.checkPath(root)) != nil,
                  let base = Folder(root.path), let dates = Folder("clock-holds", in: base),
                  let ledger = Folder("ledger", in: base), let index = Folder("index", in: ledger)
            else { return nil }
            holds = dates
            lookups = index
        }

        public func trustedDate(scope: PageScope, index: UInt32) -> Date? {
            if active?.scope != scope {
                // Decodable bypasses the validating initializer. Revalidate
                // before using a decoded scope as a path component.
                guard (try? PageScope(device: scope.device, session: scope.session, epoch: scope.epoch)) == scope,
                      let dates = Folder(scope.directoryName, in: holds),
                      let entries = Folder(scope.directoryName, in: lookups) else { return nil }
                active = (scope, dates, entries)
            }
            guard let active else { return nil }
            let name = String(index)
            let fd = openat(active.dates.fd, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { return nil }
            defer { _ = close(fd) }
            var file = stat()
            guard fstat(fd, &file) == 0, (file.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
                  file.st_nlink == 1, file.st_size >= 21, file.st_size <= 28 else { return nil }
            // "trusted " + 13...20 decimal digits. An extra byte detects
            // growth between stat and read. Short, torn or locked = untrusted.
            var bytes = Data(count: Int(file.st_size) + 1)
            let count = bytes.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            guard count == file.st_size else { return nil }
            bytes.removeLast()
            var receipt = stat()
            var pointer = stat()
            guard fstatat(active.dates.fd, name, &receipt, AT_SYMLINK_NOFOLLOW) == 0,
                  receipt.st_dev == file.st_dev, receipt.st_ino == file.st_ino, receipt.st_size == file.st_size,
                  fstatat(active.entries.fd, name + ".json", &pointer, AT_SYMLINK_NOFOLLOW) == 0,
                  (pointer.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), pointer.st_nlink == 1,
                  active.dates.current, active.entries.current else { return nil }
            return RecordingTime.date(fromReceipt: bytes)
        }
    }
}
