import Foundation
import PendantCore

enum StorageProfile: String, CaseIterable, Identifiable, Codable {
    case afterFirstUnlock
    case unlessOpen

    var id: Self { self }

    var label: String {
        switch self {
        case .afterFirstUnlock: "After first unlock"
        case .unlessOpen: "Unless open"
        }
    }

    var protection: ArchiveProtection {
        switch self {
        case .afterFirstUnlock: .completeUntilFirstUserAuthentication
        case .unlessOpen: .completeUnlessOpen
        }
    }
}

struct TrialSnapshot: Codable, Equatable {
    let committedPages: UInt32
    let observedFileProtections: [String]
}

enum ClosedPageRead: String, Codable {
    case readable
    case accessDenied
    case otherFailure
}

private struct RawPageManifest: Encodable {
    struct File: Encodable {
        let path: String
        let sha256: String
    }
    let files: [File]
}

enum TrialError: LocalizedError {
    case archiveUnavailable
    case unexpectedPage
    case sampleLimit
    case emptyArchive

    var errorDescription: String? {
        switch self {
        case .archiveUnavailable: "The synthetic archive is unavailable."
        case .unexpectedPage: "A committed synthetic page is missing, altered, or out of order."
        case .sampleLimit: "This profile has reached the synthetic page limit."
        case .emptyArchive: "Commit at least one synthetic page before exporting."
        }
    }
}

final class SyntheticArchive {
    static let pageLimit: UInt32 = 2_000
    private let root: URL
    private let scope: PageScope
    private var closedProbe: URL?
    let archive: Archive

    init(root: URL, profile: StorageProfile, protectedDataAvailable: Bool) throws {
        self.root = root.resolvingSymlinksInPath().standardizedFileURL
        scope = try PageScope(device: "m1-fixture", session: 7, epoch: "synthetic")
        archive = try Archive(root: self.root, backupRoot: nil, protection: profile.protection,
                              protectedDataAvailable: protectedDataAvailable)
    }

    func append(_ index: UInt32) throws {
        guard index < Self.pageLimit else { throw TrialError.sampleLimit }
        try archive.capture(storageBuffer: Self.page(index), scope: scope, index: index, day: "2026-01-01")
    }

    func inspect() throws -> TrialSnapshot {
        guard archive.state == .ready else { throw TrialError.archiveUnavailable }
        var indices = Set<UInt32>()
        var actualProtections = Set<String>()
        try archive.forEachEntry { entry in
            guard entry.scope == scope, entry.index < Self.pageLimit,
                  indices.insert(entry.index).inserted else { throw TrialError.unexpectedPage }
            let file = root.appendingPathComponent(entry.rawPath)
            _ = try checkedBytes(for: entry)
            if entry.index == 0 { closedProbe = file }
            if let protection = try Self.fileProtection(at: file) { actualProtections.insert(protection) }
        }
        let count = UInt32(indices.count)
        guard (0..<count).allSatisfy(indices.contains) else { throw TrialError.unexpectedPage }
        return TrialSnapshot(committedPages: count, observedFileProtections: actualProtections.sorted())
    }

    func export(to destination: URL, report: Data) throws {
        let files = FileManager.default
        let staging = root.deletingLastPathComponent().appendingPathComponent(".m1-export-\(UUID().uuidString)")
        try files.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: staging) }
        var digests: [RawPageManifest.File] = []
        try archive.forEachEntry { entry in
            guard entry.rawPath.hasPrefix("raw/") else { throw TrialError.unexpectedPage }
            let target = staging.appendingPathComponent(entry.rawPath)
            let bytes = try checkedBytes(for: entry)
            try files.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: target, options: .withoutOverwriting)
            digests.append(.init(path: String(entry.rawPath.dropFirst(4)), sha256: entry.sha256))
        }
        guard !digests.isEmpty else { throw TrialError.emptyArchive }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let manifest = RawPageManifest(files: digests.sorted { $0.path < $1.path })
        try encoder.encode(manifest).write(to: staging.appendingPathComponent("raw-manifest.json"))
        try report.write(to: staging.appendingPathComponent("report.json"))
        try files.moveItem(at: staging, to: destination)
    }

    private func checkedBytes(for entry: LedgerEntry) throws -> Data {
        let file = root.appendingPathComponent(entry.rawPath).standardizedFileURL
        guard file.path.hasPrefix(root.path + "/raw/"),
              file.path == file.resolvingSymlinksInPath().path else { throw TrialError.unexpectedPage }
        let bytes = try Data(contentsOf: file)
        guard bytes == Self.page(entry.index) else { throw TrialError.unexpectedPage }
        return bytes
    }

    func readClosedPage() -> ClosedPageRead? {
        guard let closedProbe else { return nil }
        do {
            let handle = try FileHandle(forReadingFrom: closedProbe)
            defer { try? handle.close() }
            let expected = Self.page(0)
            return try handle.read(upToCount: expected.count + 1) == expected ? .readable : .otherFailure
        } catch {
            let failure = error as NSError
            let cause = failure.userInfo[NSUnderlyingErrorKey] as? NSError ?? failure
            if (failure.domain == NSCocoaErrorDomain && failure.code == NSFileReadNoPermissionError) ||
                (cause.domain == NSPOSIXErrorDomain && [1, 13].contains(cause.code)) {
                return .accessDenied
            }
            return .otherFailure
        }
    }

    func boundaryStatus(through index: UInt32) -> String {
        String(describing: archive.boundary(scope: scope, oldest: 0, newest: index).blockedBy)
    }

    private static func fileProtection(at file: URL) throws -> String? {
        #if os(iOS) && !targetEnvironment(simulator)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        return (attributes[.protectionKey] as? FileProtectionType)?.rawValue ??
            (attributes[.protectionKey] as? String) ?? "unknown"
        #else
        return nil
        #endif
    }

    static func page(_ index: UInt32) -> Data {
        // Synthetic diagnostic-only StorageBuffer. Pinned pendant-cli
        // 5e0eace94042096a74944861cc4d60060cd3aa8f: server.proto:281-288,
        // flash_page.proto:59-64. There are no audio chunks.
        let timestamp = Data([0x08]) + varint(1_767_225_600_000 + UInt64(index))
        return Data([0x10, 0x07, 0x28]) + varint(UInt64(index)) + Data([0x32])
            + varint(UInt64(timestamp.count)) + timestamp
    }

    private static func varint(_ number: UInt64) -> Data {
        var number = number
        var bytes = Data()
        while number >= 128 {
            bytes.append(UInt8(number & 127) | 128)
            number >>= 7
        }
        bytes.append(UInt8(number))
        return bytes
    }
}
