import Foundation
@_spi(KeeperStorageFreeing) import PendantCore

typealias KeeperFreeing = StorageFreeingCoordinator

/// The general packet allowlist stays closed to operation 7. This overload accepts
/// only the scoped capability during the coordinator's synchronous write callback.
extension KeeperWriteBoundary {
    static func send(_ token: AckBoundary.Token, scope: PageScope, connection: UUID,
                     index: UInt32, transmit: (Data) throws -> Void) throws {
        try CommandPolicy.ack(token, scope: scope, connection: connection, index: index, transmit: transmit)
    }
}

protocol BackupResourceFlags: Sendable {
    func setExcluded(_ excluded: Bool, at url: URL) throws
}

#if canImport(Darwin)
struct DeviceBackupFlags: BackupResourceFlags {
    func setExcluded(_ excluded: Bool, at url: URL) throws {
        func current() throws -> Bool {
            var fresh = URL(fileURLWithPath: url.path)
            fresh.removeAllCachedResourceValues()
            return try fresh.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true
        }
        if try current() != excluded {
            var path = url
            var flags = URLResourceValues()
            flags.isExcludedFromBackup = excluded
            try path.setResourceValues(flags)
            guard try current() == excluded else { throw CoreError.storageFailure }
        }
    }
}
#endif

/// Installed as the existing KeeperFilePolicy. The sync journal repeatedly calls
/// excludeFromBackup on support itself. That ancestor must remain backup-eligible.
struct KeeperArchiveBackupPolicy: KeeperFilePolicy {
    let support: URL
    let documents: URL
    let flags: any BackupResourceFlags
    let journalProtection: Data.WritingOptions = .completeFileProtectionUntilFirstUserAuthentication

    func excludeFromBackup(_ directory: URL) throws {
        if directory.standardizedFileURL.path == support.standardizedFileURL.path {
            try apply()
        } else {
            try flags.setExcluded(true, at: directory)
        }
    }

    /// On first open after unlock, migrate any explicit exclusions left on older
    /// archive children. New raw/ledger files inherit eligibility from their parents.
    func migrateExistingArchive() throws {
        try apply()
        for name in ["raw", "ledger"] {
            let directory = support.appending(path: "Archive").appending(path: name)
            guard FileManager.default.fileExists(atPath: directory.path) else { continue }
            var failure: Error?
            let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]
            guard let walk = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: keys,
                errorHandler: { _, error in failure = error; return false }) else { throw CoreError.storageFailure }
            for case let child as URL in walk {
                let metadata = try child.resourceValues(forKeys: Set(keys))
                guard metadata.isSymbolicLink != true, metadata.isRegularFile == true || metadata.isDirectory == true else {
                    throw CoreError.unsafePath
                }
                try flags.setExcluded(false, at: child)
            }
            if let failure { throw failure }
        }
    }

    func apply() throws {
        let files = FileManager.default
        let archive = support.appending(path: "Archive")
        // Set exclusions before clearing the old inherited exclusion. Prepare known
        // cache roots before the media/export subsystems can populate them.
        for path in [support.appending(path: "Derived Audio"), support.appending(path: "Transcript Library"),
                     support.appending(path: "ExportStaging"), documents.appending(path: "Exports")] {
            try files.createDirectory(at: path, withIntermediateDirectories: true)
            try flags.setExcluded(true, at: path)
        }
        func children(_ directory: URL) throws -> [URL] {
            try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isSymbolicLinkKey])
        }
        for child in try children(support) where child.lastPathComponent != "Archive" {
            guard try child.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                throw CoreError.unsafePath
            }
            try flags.setExcluded(true, at: child)
        }
        if files.fileExists(atPath: archive.path) {
            guard archive.standardizedFileURL.path == archive.resolvingSymlinksInPath().path else {
                throw CoreError.unsafePath
            }
            for child in try children(archive) {
                guard try child.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                    throw CoreError.unsafePath
                }
                let included = ["raw", "ledger"].contains(child.lastPathComponent)
                if included {
                    guard try child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]).isDirectory == true,
                          child.standardizedFileURL.path == child.resolvingSymlinksInPath().path else { throw CoreError.unsafePath }
                }
                try flags.setExcluded(!included, at: child)
            }
            try flags.setExcluded(false, at: archive)
        }
        try flags.setExcluded(false, at: support)
    }
}


extension KeeperFilePolicy {
    /// Use at all three sync journal replacement sites, including corruption evidence.
    func writeSyncMetadata(_ bytes: Data, to url: URL) throws {
        try DurableReplacement.writePrepared(bytes, to: url, protection: journalProtection,
                                             prepareTemporary: { try excludeFromBackup($0) })
    }
}
