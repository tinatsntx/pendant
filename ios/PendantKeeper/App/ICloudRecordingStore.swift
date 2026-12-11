#if os(iOS)
import Foundation
import PendantCore

/// One pair of immutable documents per ledger route inside Keeper's native iCloud Container
/// (`#if KEEPER_ICLOUD`). Unavailable on sideloaded builds without iCloud container entitlements.
struct ICloudRecordingStore: ArchiveCloudStore {
    static let containerIdentifier = "iCloud.com.tinatsntx.pendantkeeper"
    private var manager: FileManager { .default }

    private var container: URL? {
        #if KEEPER_ICLOUD
        manager.url(forUbiquityContainerIdentifier: Self.containerIdentifier)?.resolvingSymlinksInPath()
        #else
        nil
        #endif
    }

    var available: Bool { container != nil }

    private func root() throws -> URL {
        guard let container else { throw ArchiveOffloadError.unavailable }
        return container.appending(path: "Documents/Recordings")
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
        let root = try self.root()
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

    private func isCurrent(_ url: URL) throws -> Bool {
        let values = try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey])
        return values.ubiquitousItemDownloadingStatus == .current
    }

    private func isUploaded(_ url: URL) throws -> Bool {
        let keys: Set<URLResourceKey> = [.isUbiquitousItemKey, .ubiquitousItemIsUploadedKey,
                                         .ubiquitousItemIsUploadingKey, .ubiquitousItemUploadingErrorKey,
                                         .ubiquitousItemHasUnresolvedConflictsKey]
        let values = try URL(fileURLWithPath: url.path).resourceValues(forKeys: keys)
        return values.isUbiquitousItem == true
            && values.ubiquitousItemIsUploaded == true
            && values.ubiquitousItemIsUploading == false
            && values.ubiquitousItemUploadingError == nil
            && values.ubiquitousItemHasUnresolvedConflicts == false
    }

    func withSnapshot(for entry: LedgerEntry, _ body: (Data, Data, () throws -> Bool) throws -> Void) throws {
        let root = try self.root()
        let page = try pageURL(entry, under: root)
        let manifest = page.appendingPathExtension("manifest.json")
        guard let account = manager.ubiquityIdentityToken else { throw ArchiveOffloadError.unavailable }
        try Self.withReadClaims(page: page, manifest: manifest) { raw, sidecar in
            guard raw == page, sidecar == manifest else { throw ArchiveOffloadError.changedCopy }
            try body(documentBytes(raw, limit: 4_194_304), documentBytes(sidecar, limit: 16_384)) {
                guard account.isEqual(self.manager.ubiquityIdentityToken) else { return false }
                return try self.pageURL(entry, under: root) == raw
                    && self.isUploaded(raw)
                    && self.isUploaded(sidecar)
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
        let root = try self.root()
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

    func cachedBytes(for entry: LedgerEntry) throws -> Int {
        let root = try self.root()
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

    func evictCachedPage(for entry: LedgerEntry) throws {
        let root = try self.root()
        let page = try pageURL(entry, under: root)
        let values = try page.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
        guard values.isUbiquitousItem == true else { return }
        if values.ubiquitousItemDownloadingStatus != .notDownloaded {
            guard try isUploaded(page) else { throw ArchiveOffloadError.inaccessible }
            try? manager.evictUbiquitousItem(at: page)
        }
    }
}
#endif
