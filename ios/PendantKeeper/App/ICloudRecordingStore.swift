#if os(iOS)
import Foundation
import PendantCore

/// One pair of immutable documents per ledger route. Supports both the Apple Developer iCloud
/// Container (`#if KEEPER_ICLOUD`) and a user-picked iCloud Drive / Files folder via security-scoped
/// bookmark (works on Signulous sideloaded builds without iCloud container entitlements).
struct ICloudRecordingStore: ArchiveCloudStore {
    static let containerIdentifier = "iCloud.com.tinatsntx.pendantkeeper"
    private static let bookmarkFilename = "cloud-folder-bookmark.dat"
    private static let folderNameFilename = "cloud-folder-name.txt"
    private let support: URL?
    private var manager: FileManager { .default }

    init(support: URL? = nil) {
        self.support = support
    }

    private var container: URL? {
        #if KEEPER_ICLOUD
        manager.url(forUbiquityContainerIdentifier: Self.containerIdentifier)?.resolvingSymlinksInPath()
        #else
        nil
        #endif
    }

    private var bookmarkURL: URL? {
        support?.appending(path: Self.bookmarkFilename)
    }

    private final class ScopedFolderCache: @unchecked Sendable {
        private enum Entry {
            case absent
            case active(folder: URL, root: URL, accessing: Bool)
        }
        private let lock = NSLock()
        private var entries: [String: Entry] = [:]

        private static func cacheKey(for bookmarkFile: URL) -> String {
            bookmarkFile.deletingLastPathComponent().resolvingSymlinksInPath()
                .appending(path: bookmarkFile.lastPathComponent).standardizedFileURL.path
        }

        func resolveRoot(bookmarkFile: URL) throws -> URL {
            let key = Self.cacheKey(for: bookmarkFile)
            if let cached = lock.withLock({ entries[key] }) {
                switch cached {
                case .absent: throw ArchiveOffloadError.unavailable
                case .active(_, let root, _): return root
                }
            }
            guard let data = try? Data(contentsOf: bookmarkFile) else {
                lock.withLock { entries[key] = .absent }
                throw ArchiveOffloadError.unavailable
            }
            var stale = false
            let folder: URL
            do {
                folder = try URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
            } catch {
                throw ArchiveOffloadError.inaccessible
            }
            let accessed = folder.startAccessingSecurityScopedResource()
            if stale, let refreshed = try? folder.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil) {
                try? refreshed.write(to: bookmarkFile, options: [.atomic])
            }
            let root = folder.resolvingSymlinksInPath().standardizedFileURL.appending(path: "Recordings")
            let displaced: (URL, Bool)? = lock.withLock {
                let previous = entries[key]
                entries[key] = .active(folder: folder, root: root, accessing: accessed)
                if case .active(let oldFolder, _, let oldAccess) = previous {
                    return (oldFolder, oldAccess)
                }
                return nil
            }
            if let (oldFolder, oldAccess) = displaced, oldAccess {
                oldFolder.stopAccessingSecurityScopedResource()
            }
            return root
        }

        func invalidate(bookmarkFile: URL) {
            let key = Self.cacheKey(for: bookmarkFile)
            let previous = lock.withLock { entries.removeValue(forKey: key) }
            if case .active(let oldFolder, _, let oldAccess) = previous, oldAccess {
                oldFolder.stopAccessingSecurityScopedResource()
            }
        }
    }

    private static let scopedCache = ScopedFolderCache()

    static func saveFolderBookmark(for url: URL, in support: URL) throws -> String {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey])
        var isDir: ObjCBool = false
        let existsAsDir = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
        guard values?.isDirectory == true || existsAsDir || url.hasDirectoryPath else {
            throw ArchiveOffloadError.inaccessible
        }
        let data: Data
        do {
            data = try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        } catch {
            data = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        }
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let bookmarkFile = support.appending(path: Self.bookmarkFilename)
        try data.write(to: bookmarkFile, options: [.atomic])
        var mutableBookmark = bookmarkFile
        var exclude = URLResourceValues()
        exclude.isExcludedFromBackup = true
        try? mutableBookmark.setResourceValues(exclude)

        let name = url.lastPathComponent.isEmpty ? "iCloud Drive" : url.lastPathComponent
        let nameFile = support.appending(path: Self.folderNameFilename)
        try Data(name.utf8).write(to: nameFile, options: [.atomic])
        var mutableName = nameFile
        try? mutableName.setResourceValues(exclude)
        Self.scopedCache.invalidate(bookmarkFile: bookmarkFile)
        // Verify the saved bookmark resolves cleanly right away so any permission issue surfaces immediately.
        _ = try Self.scopedCache.resolveRoot(bookmarkFile: bookmarkFile)
        return name
    }

    static func clearFolderBookmark(in support: URL) {
        let bookmarkFile = support.appending(path: Self.bookmarkFilename)
        try? FileManager.default.removeItem(at: bookmarkFile)
        try? FileManager.default.removeItem(at: support.appending(path: Self.folderNameFilename))
        Self.scopedCache.invalidate(bookmarkFile: bookmarkFile)
    }

    static func folderName(in support: URL?) -> String? {
        #if KEEPER_ICLOUD
        if FileManager.default.url(forUbiquityContainerIdentifier: Self.containerIdentifier) != nil {
            return "iCloud Drive (Pendant Keeper)"
        }
        #endif
        guard let support else { return nil }
        let nameFile = support.appending(path: Self.folderNameFilename)
        guard let data = try? Data(contentsOf: nameFile),
              let name = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty else {
            return FileManager.default.fileExists(atPath: support.appending(path: Self.bookmarkFilename).path) ? "Selected folder" : nil
        }
        return name
    }

    var isUserPickedFolder: Bool {
        container == nil && bookmarkURL.map { manager.fileExists(atPath: $0.path) } == true
    }

    var displayFolderName: String? {
        Self.folderName(in: support)
    }

    var available: Bool {
        if container != nil { return true }
        return (try? withRoot { _, _ in true }) == true
    }

    /// Resolves either the native iCloud Container or the cached security-scoped folder bookmark.
    private func withRoot<T>(_ body: (URL, Bool) throws -> T) throws -> T {
        if let container {
            return try body(container.appending(path: "Documents/Recordings"), true)
        }
        guard let bookmarkFile = bookmarkURL else {
            throw ArchiveOffloadError.unavailable
        }
        let root = try Self.scopedCache.resolveRoot(bookmarkFile: bookmarkFile)
        return try body(root, false)
    }

    private func pageURL(_ entry: LedgerEntry, under root: URL) throws -> URL {
        let page = root.appending(path: entry.rawPath)
        guard page.standardizedFileURL.path.hasPrefix(root.path + "/"),
              page.standardizedFileURL.path == page.resolvingSymlinksInPath().path else { throw CoreError.unsafePath }
        return page
    }

    private func coordinate<T>(_ url: URL, write: Bool, _ operation: (URL) throws -> T) throws -> T {
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var failure: NSError?
        var result: Result<T, Error>?
        withoutActuallyEscaping(operation) { operation in
            let access: (URL) -> Void = { location in result = Result { try operation(location) } }
            if write {
                coordinator.coordinate(writingItemAt: url, options: [], error: &failure, byAccessor: access)
            } else {
                coordinator.coordinate(readingItemAt: url, options: [], error: &failure, byAccessor: access)
            }
        }
        if let failure { throw failure }
        guard let result else { throw ArchiveOffloadError.inaccessible }
        return try result.get()
    }

    func stage(_ bytes: Data, manifest: Data, for entry: LedgerEntry) throws {
        try withRoot { root, _ in
            let page = try pageURL(entry, under: root)
            let folder = page.deletingLastPathComponent()
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            for (destination, data) in [(page, bytes), (page.appendingPathExtension("manifest.json"), manifest)] {
                try coordinate(destination, write: true) { url in
                    guard url.path == destination.path, url.path == url.resolvingSymlinksInPath().path else { throw CoreError.unsafePath }
                    // A dataless document is an existing copy. Never replace it on retry.
                    if manager.isUbiquitousItem(at: url) {
                        if try !isCurrent(url) {
                            try manager.startDownloadingUbiquitousItem(at: url)
                            throw ArchiveOffloadError.downloading
                        }
                    } else if !manager.fileExists(atPath: url.path) {
                        // Atomic, exclusive publication. Partial writes cannot poison an immutable route on restart.
                        let temp = folder.appending(path: ".stage-" + UUID().uuidString)
                        defer { try? manager.removeItem(at: temp) }
                        try data.write(to: temp, options: .withoutOverwriting)
                        try manager.moveItem(at: temp, to: url)
                    }
                }
            }
        }
    }

    private func isCurrent(_ url: URL) throws -> Bool {
        let values = try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey])
        return values.ubiquitousItemDownloadingStatus == .current
    }

    private func isUploaded(_ url: URL, requireUbiquitous: Bool) throws -> Bool {
        let keys: Set<URLResourceKey> = [.isUbiquitousItemKey, .ubiquitousItemIsUploadedKey,
                                         .ubiquitousItemIsUploadingKey, .ubiquitousItemUploadingErrorKey,
                                         .ubiquitousItemHasUnresolvedConflictsKey]
        let values = try URL(fileURLWithPath: url.path).resourceValues(forKeys: keys)
        if values.isUbiquitousItem == true {
            return values.ubiquitousItemIsUploaded == true
                && values.ubiquitousItemIsUploading == false
                && values.ubiquitousItemUploadingError == nil
                && values.ubiquitousItemHasUnresolvedConflicts == false
        }
        if requireUbiquitous { return false }
        // Non-ubiquitous user-selected folder (e.g. external drive / local Files provider): durable once written.
        return manager.fileExists(atPath: url.path)
    }

    func withSnapshot(for entry: LedgerEntry, _ body: (Data, Data, () throws -> Bool) throws -> Void) throws {
        try withRoot { root, isContainer in
            let page = try pageURL(entry, under: root)
            let manifest = page.appendingPathExtension("manifest.json")
            let account: (any NSCoding & NSCopying & NSObjectProtocol)?
            if isContainer {
                guard let token = manager.ubiquityIdentityToken else { throw ArchiveOffloadError.unavailable }
                account = token
            } else {
                account = nil
            }
            try Self.withReadClaims(page: page, manifest: manifest) { raw, sidecar in
                guard raw == page, sidecar == manifest else { throw ArchiveOffloadError.changedCopy }
                try body(documentBytes(raw, limit: 4_194_304), documentBytes(sidecar, limit: 16_384)) {
                    if let account {
                        guard account.isEqual(self.manager.ubiquityIdentityToken) else { return false }
                    }
                    return try self.pageURL(entry, under: root) == raw
                        && self.isUploaded(raw, requireUbiquitous: isContainer)
                        && self.isUploaded(sidecar, requireUbiquitous: isContainer)
                }
            }
        }
    }

    static func withReadClaims(page: URL, manifest: URL, _ body: (URL, URL) throws -> Void) throws {
        let raw = NSFileAccessIntent.readingIntent(with: page, options: [])
        let sidecar = NSFileAccessIntent.readingIntent(with: manifest, options: [])
        let coordinator = NSFileCoordinator(filePresenter: nil)
        let claims = ReadClaims()
        coordinator.coordinate(with: [raw, sidecar], queue: OperationQueue()) { error in
            claims.hold(unless: error)
        }
        // The archive worker owns a recursive lock. Keep verification, receipt fsync
        // and unlink on that thread, inside the lifetime of both coordinated claims.
        try claims.waitForGrant()
        defer { claims.release() }
        try body(raw.url, sidecar.url)
    }

    private final class ReadClaims: @unchecked Sendable {
        private let granted = DispatchSemaphore(value: 0)
        private let released = DispatchSemaphore(value: 0)
        // The coordinator publishes once before signaling; the worker reads only after waiting.
        private var failure: Error?

        func hold(unless error: Error?) {
            failure = error
            granted.signal()
            if error == nil { released.wait() }
        }

        func waitForGrant() throws {
            granted.wait()
            if let failure { throw failure }
        }

        func release() { released.signal() }
    }

    private func documentBytes(_ url: URL, limit: Int) throws -> Data {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .ubiquitousItemHasUnresolvedConflictsKey])
        guard url.path == url.resolvingSymlinksInPath().path, values.isRegularFile == true,
              values.ubiquitousItemHasUnresolvedConflicts != true, let size = values.fileSize,
              (1...limit).contains(size) else { throw ArchiveOffloadError.changedCopy }
        return try Data(contentsOf: url)
    }

    func contentsOrRequestDownload(for entry: LedgerEntry) throws -> Data? {
        try withRoot { root, _ in
            let page = try pageURL(entry, under: root)
            if manager.isUbiquitousItem(at: page) {
                guard try isCurrent(page) else {
                    try manager.startDownloadingUbiquitousItem(at: page)
                    return nil
                }
            }
            return try coordinate(page, write: false) { url in
                if manager.isUbiquitousItem(at: url) {
                    guard try isCurrent(url) else { return nil }
                }
                return try documentBytes(url, limit: 4_194_304)
            }
        }
    }

    func cachedBytes(for entry: LedgerEntry) throws -> Int {
        try withRoot { root, _ in
            let page = try pageURL(entry, under: root)
            let values = try page.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .fileSizeKey])
            if values.isUbiquitousItem == true {
                if values.ubiquitousItemDownloadingStatus == .notDownloaded { return 0 }
                guard values.ubiquitousItemDownloadingStatus != nil, let size = values.fileSize else {
                    throw ArchiveOffloadError.inaccessible
                }
                return size
            }
            return 0
        }
    }

    func evictCachedPage(for entry: LedgerEntry) throws {
        try withRoot { root, isContainer in
            let page = try pageURL(entry, under: root)
            let values = try page.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
            guard values.isUbiquitousItem == true else { return }
            if values.ubiquitousItemDownloadingStatus != .notDownloaded {
                guard try isUploaded(page, requireUbiquitous: isContainer) else { throw ArchiveOffloadError.inaccessible }
                try? manager.evictUbiquitousItem(at: page)
            }
        }
    }
}
#endif
