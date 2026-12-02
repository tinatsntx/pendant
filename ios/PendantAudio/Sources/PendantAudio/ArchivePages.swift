import CryptoKit
import Darwin
import Foundation
import PendantCore

struct ArchivePages {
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
    private static let maximumPageSize = 4 * 1024 * 1024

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

    struct FileStamp: Codable, Equatable {
        let device: Int32
        let inode: UInt64
        let size: Int
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        init(_ handle: FileHandle) throws {
            var info = stat()
            guard fstat(handle.fileDescriptor, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFREG, (0...Int64(ArchivePages.maximumPageSize)).contains(info.st_size) else {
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

func hexDigest(_ data: Data) -> String {
    hexDigest(SHA256.hash(data: data))
}

func hexDigest(_ digest: SHA256.Digest) -> String {
    digest.map { String(format: "%02x", $0) }.joined()
}
