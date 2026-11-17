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
    let observedFileProtection: String?
}

enum TrialError: LocalizedError {
    case archiveUnavailable
    case unexpectedPage
    case sampleLimit

    var errorDescription: String? {
        switch self {
        case .archiveUnavailable: "The synthetic archive is unavailable."
        case .unexpectedPage: "A committed synthetic page is missing, altered, or out of order."
        case .sampleLimit: "This profile has reached the synthetic page limit."
        }
    }
}

final class SyntheticArchive {
    static let pageLimit: UInt32 = 2_000
    private let root: URL
    private let scope: PageScope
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
        var actualProtection: String?
        try archive.forEachEntry { entry in
            guard entry.scope == scope, entry.index < Self.pageLimit,
                  indices.insert(entry.index).inserted else { throw TrialError.unexpectedPage }
            let file = root.appendingPathComponent(entry.rawPath)
            guard try Data(contentsOf: file) == Self.page(entry.index) else { throw TrialError.unexpectedPage }
            if actualProtection == nil {
                actualProtection = try Self.fileProtection(at: file)
            }
        }
        let count = UInt32(indices.count)
        guard (0..<count).allSatisfy(indices.contains) else { throw TrialError.unexpectedPage }
        return TrialSnapshot(committedPages: count, observedFileProtection: actualProtection)
    }

    func copyRawPages(to destination: URL) throws {
        try archive.forEachEntry { entry in
            let target = destination.appendingPathComponent(entry.rawPath)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: root.appendingPathComponent(entry.rawPath), to: target)
        }
    }

    func boundaryStatus(through index: UInt32) -> String {
        String(describing: archive.boundary(scope: scope, oldest: 0, newest: index).blockedBy)
    }

    private static func fileProtection(at file: URL) throws -> String? {
        #if os(iOS)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        return (attributes[.protectionKey] as? FileProtectionType)?.rawValue ?? attributes[.protectionKey] as? String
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
