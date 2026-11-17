import Foundation

/// Internal fault-injection seam; production always uses local, synchronous file IO.
protocol DurableFiles: AnyObject {
    func read(_ url: URL) throws -> Data
    func writeOnce(_ bytes: Data, to url: URL) throws
    func append(_ bytes: Data, to url: URL) throws
}

final class LocalFiles: DurableFiles {
    static func protect(_ url: URL) throws {
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUnlessOpen], ofItemAtPath: url.path)
        #endif
    }

    static func syncDirectory(_ url: URL) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.synchronize()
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
        try protect(url)
        try syncDirectory(parent)
    }

    static func checkPath(_ url: URL) throws {
        guard url.isFileURL, url.standardizedFileURL.path == url.resolvingSymlinksInPath().path else { throw CoreError.unsafePath }
    }

    func read(_ url: URL) throws -> Data {
        try Self.checkPath(url)
        return try Data(contentsOf: url)
    }

    func writeOnce(_ bytes: Data, to url: URL) throws {
        try Self.checkPath(url)
        try Self.directory(url.deletingLastPathComponent())
        if FileManager.default.fileExists(atPath: url.path) {
            guard try read(url) == bytes else { throw CoreError.conflict }
            // A prior attempt may have died after rename but before the directory
            // barrier. Replay must reestablish durability, not merely compare bytes.
            let existing = try FileHandle(forWritingTo: url)
            defer { try? existing.close() }
            try Self.protect(url)
            try existing.synchronize()
            try Self.syncDirectory(url.deletingLastPathComponent())
            return
        }
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".pending-" + UUID().uuidString)
        // A failed write deliberately leaves its temporary file for operator inspection.
        try bytes.write(to: temporary, options: .withoutOverwriting)
        try Self.protect(temporary)
        let handle = try FileHandle(forWritingTo: temporary)
        defer { try? handle.close() }
        try handle.synchronize()
        try FileManager.default.moveItem(at: temporary, to: url)
        try Self.syncDirectory(url.deletingLastPathComponent())
        guard try read(url) == bytes else { throw CoreError.storageFailure }
    }

    func append(_ bytes: Data, to url: URL) throws {
        try Self.checkPath(url)
        if !FileManager.default.fileExists(atPath: url.path) { try writeOnce(Data(), to: url) }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: bytes)
        // Foundation's throwing fsync barrier; pinned Omi BaseBatchAudioWriter.swift:319-326
        // at fab07e226686d94f8ae506f5f83c64de947f53b6 uses the same primitive.
        try handle.synchronize()
    }
}
