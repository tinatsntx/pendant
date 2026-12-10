import CryptoKit
import Darwin
import Foundation
import PendantCore

struct ArchivePages: Sendable {
    let root: URL
    let source: LedgerReader

    func resolvedPage(_ entry: LedgerEntry, allowCloudDownload: Bool = true) throws -> FlashPage {
        do { return try withPage(entry) { try verifiedPage(entry, handle: $0, stamp: $1) } }
        catch ReadFailure.unreadablePage where allowCloudDownload {
            guard try source.archive.offloadedPage(entry) != nil else { throw ReadFailure.unreadablePage }
            return FlashPage.trialPage(storageBuffer: try source.archive.verifiedPrimary(entry))
        }
    }

    // PendantCore caps captured StorageBuffers at 4 MiB in Archive.capture.
    fileprivate static let maximumPageSize = 4 * 1024 * 1024

    /// Reuses open directory descriptors across sorted ledger entries and uses `fstatat` (no file open / key unwrap)
    /// to validate cache hits before opening any page file. Use one cursor per worker thread.
    final class DirectoryCursor {
        private let pages: ArchivePages
        private var archiveFD: Int32 = -1
        private var rawFD: Int32 = -1
        private var dayFDs: [String: Int32] = [:]
        private var currentScopeKey: String?
        private var scopeFD: Int32 = -1

        init(pages: ArchivePages) {
            self.pages = pages
        }

        deinit {
            if scopeFD >= 0 { _ = close(scopeFD) }
            for fd in dayFDs.values where fd >= 0 { _ = close(fd) }
            if rawFD >= 0 { _ = close(rawFD) }
            if archiveFD >= 0 { _ = close(archiveFD) }
        }

        private func parseComponents(_ entry: LedgerEntry) throws -> (day: String, scope: String, file: String) {
            let parts = entry.rawPath.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 4, parts[0] == "raw",
                  parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.utf8.contains(0) }),
                  parts[3] == "\(entry.index).page" else { throw ReadFailure.unreadablePage }
            return (String(parts[1]), String(parts[2]), String(parts[3]))
        }

        private func dayDirectoryFD(day: String) throws -> Int32 {
            if let existing = dayFDs[day] { return existing }
            if dayFDs.count >= 64 {
                for fd in dayFDs.values where fd >= 0 { _ = close(fd) }
                dayFDs.removeAll(keepingCapacity: true)
            }
            let fd = openat(rawFD, day, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw ReadFailure.unreadablePage }
            dayFDs[day] = fd
            return fd
        }

        private func scopeDirectoryFD(day: String, scope: String) throws -> Int32 {
            if archiveFD < 0 {
                archiveFD = open(pages.root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard archiveFD >= 0 else { throw ReadFailure.unreadablePage }
            }
            if rawFD < 0 {
                rawFD = openat(archiveFD, "raw", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard rawFD >= 0 else { throw ReadFailure.unreadablePage }
            }
            let scopeKey = day + "/" + scope
            if currentScopeKey != scopeKey || scopeFD < 0 {
                if scopeFD >= 0 { _ = close(scopeFD); scopeFD = -1; currentScopeKey = nil }
                let dayFD = try dayDirectoryFD(day: day)
                let fd = openat(dayFD, scope, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard fd >= 0 else { throw ReadFailure.unreadablePage }
                scopeFD = fd
                currentScopeKey = scopeKey
            }
            return scopeFD
        }

        /// Checks file metadata via `fstatat` without opening the page file.
        /// Returns `true` when the on-disk regular file matches `expectedStamp`.
        func matchesCacheStamp(_ entry: LedgerEntry, expectedStamp: FileStamp) throws -> Bool {
            let (day, scope, file) = try parseComponents(entry)
            let dirFD = try scopeDirectoryFD(day: day, scope: scope)
            var info = stat()
            guard fstatat(dirFD, file, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw ReadFailure.unreadablePage
            }
            let stamp = try FileStamp(stat: info)
            return stamp == expectedStamp
        }

        /// Opens, hashes, and parses the local raw page file using the cached scope directory descriptor.
        func readVerifiedPage(_ entry: LedgerEntry) throws -> (stamp: FileStamp, page: FlashPage) {
            let (day, scope, file) = try parseComponents(entry)
            let dirFD = try scopeDirectoryFD(day: day, scope: scope)
            let fd = openat(dirFD, file, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw ReadFailure.unreadablePage }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            let stamp = try FileStamp(handle)
            let page = try pages.verifiedPage(entry, handle: handle, stamp: stamp)
            return (stamp, page)
        }
    }

    func makeCursor() -> DirectoryCursor { DirectoryCursor(pages: self) }

    /// Walk the archived route with no symlink following, including intermediate directories.
    func withPage<T>(_ entry: LedgerEntry, _ read: (FileHandle, FileStamp) throws -> T) throws -> T {
        let parts = entry.rawPath.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "raw",
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.utf8.contains(0) }),
              parts[3] == "\(entry.index).page" else { throw ReadFailure.unreadablePage }

        let archiveFD = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard archiveFD >= 0 else { throw ReadFailure.unreadablePage }
        var parent = archiveFD
        defer { _ = close(parent) }
        for part in parts.dropLast() {
            let child = openat(parent, String(part), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard child >= 0 else { throw ReadFailure.unreadablePage }
            _ = close(parent)
            parent = child
        }

        let fd = openat(parent, String(parts[3]), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw ReadFailure.unreadablePage }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        return try read(handle, FileStamp(handle))
    }

    func verifiedPage(_ entry: LedgerEntry, handle: FileHandle, stamp: FileStamp) throws -> FlashPage {
        let bytes = try handle.read(upToCount: stamp.size + 1) ?? Data()
        guard bytes.count == stamp.size, try FileStamp(handle) == stamp else {
            throw ReadFailure.unreadablePage
        }
        guard hexDigest(bytes) == entry.sha256 else { throw ReadFailure.hashMismatch }
        let page = FlashPage(storageBuffer: bytes)
        // PendantCore exposes proto3 implicit index zero through its trial parser.
        return entry.index == 0 && page.index == nil ? FlashPage.trialPage(storageBuffer: bytes) : page
    }

    struct FileStamp: Codable, Equatable, Sendable {
        let device: Int32
        let inode: UInt64
        let size: Int
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        init(stat info: stat, maximumSize: Int = ArchivePages.maximumPageSize) throws {
            guard (info.st_mode & S_IFMT) == S_IFREG,
                  (0...Int64(maximumSize)).contains(info.st_size) else {
                throw ReadFailure.unreadablePage
            }
            device = info.st_dev
            inode = info.st_ino
            size = Int(info.st_size)
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanoseconds = info.st_ctimespec.tv_nsec
        }

        init(_ handle: FileHandle) throws {
            var info = stat()
            guard fstat(handle.fileDescriptor, &info) == 0 else {
                throw ReadFailure.unreadablePage
            }
            try self.init(stat: info)
        }
    }

    enum ReadFailure: Error {
        case unreadablePage, hashMismatch

        var reason: RecordingIssue.Reason {
            switch self {
            case .unreadablePage: .unreadablePage
            case .hashMismatch: .hashMismatch
            }
        }
    }
}

private let hexLookupTable: [UInt8] = Array("0123456789abcdef".utf8)

func hexDigest(_ data: Data) -> String {
    hexDigest(SHA256.hash(data: data))
}

func hexDigest(_ digest: SHA256.Digest) -> String {
    var out = [UInt8]()
    out.reserveCapacity(64)
    for byte in digest {
        out.append(hexLookupTable[Int(byte >> 4)])
        out.append(hexLookupTable[Int(byte & 0x0f)])
    }
    return String(decoding: out, as: UTF8.self)
}
