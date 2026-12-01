import CryptoKit
import Foundation
import PendantCore

struct Fingerprint: Codable, Equatable {
    let session: UInt32
    let index: UInt32
    let bufferSHA256: String
    let flashSHA256: String
    let classification: String
}

struct TrialReport: Encodable {
    let trial = UUID()
    let started = Date()
    var finished: Date?
    var resumedFrom: UUID?
    var peripheral: String?
    var result = "Preparing"
    var snapshots: [TrialStorageSnapshot] = []
    var commands: [String] = []
    var expected: [UInt32] = []
    var discardedBaseline: [[UInt32]] = [[], []]
    var pageErrors: [[TrialPageError]] = [[], []]
    var first: [Fingerprint] = []
    var second: [Fingerprint] = []
    var flashHashesMatch: Bool?
    var bufferHashesMatch: Bool?
}

struct TrialPageError: Codable {
    let index: UInt32?
    let reason: String
}

struct PreviousWindow: Decodable {
    let trial: UUID
    let finished: Date?
    let commands: [String]
    let peripheral: UUID
    let snapshots: [TrialStorageSnapshot]
    let expected: [UInt32]
    let flashHashesMatch: Bool?

    var interrupted: Bool { finished == nil }

    init(id: UUID, documents: URL = .documentsDirectory, fromRecovery: Bool = false,
         read: (URL) throws -> Data = { try Data(contentsOf: $0) }) throws {
        let path = documents.appending(path: "Trial-" + id.uuidString).appending(path: "report.json")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self = try decoder.decode(Self.self, from: read(path))
        guard trial == id, snapshots.count >= 2,
              fromRecovery || flashHashesMatch == nil &&
                (finished != nil || commands.contains(where: { $0.split(separator: " ").last == "startBatch" })),
              let lower = expected.first, let upper = expected.last, expected.count <= 256,
              upper >= lower, Int64(upper) - Int64(lower) + 1 == Int64(expected.count),
              expected == Array(lower...upper) else { throw CoreError.invalidScope }
        let baseline = snapshots[0], recorded = snapshots[1]
        guard (-1...Int64(Int32.max)).contains(baseline.newest), upper <= UInt32(Int32.max),
              baseline.totalPages == recorded.totalPages, recorded.newest == Int64(upper),
              baseline.oldest == recorded.oldest,
              (baseline.isEmpty ? Int64(recorded.oldest) : baseline.newest + 1) == Int64(lower),
              Int64(lower) - Int64(recorded.oldest) >= 0, Int64(lower) - Int64(recorded.oldest) <= 32 else {
            throw CoreError.invalidScope
        }
    }
}

// Each connection writes its own archive. Reopen and hash the stored bytes before comparing.
final class TrialFiles {
    let folder: URL
    private var archive: Archive?
    private var passFolder: URL?
    private var device = ""
    private var day = ""
    private var seen: [UInt32: Fingerprint] = [:]
    private var originalHashes: [UInt32: String] = [:]

    init(id: UUID, documents: URL = .documentsDirectory) throws {
        folder = documents.appending(path: "Trial-" + id.uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
            attributes: [.protectionKey: FileProtectionType.complete])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var url = folder
        try url.setResourceValues(values)
    }

    // The pointer refers to the original window even when a retry uses a fresh archive.
    struct Recovery: Codable, Equatable {
        let window: UUID
        var cleanupPending: Bool
        var abandoned = false
    }

    static func loadRecovery(in documents: URL,
                             read: (URL) throws -> Data = { try Data(contentsOf: $0) }) throws -> Recovery? {
        let marker = documents.appending(path: ".active-batch")
        let data: Data
        do { data = try read(marker) }
        catch {
            let failure = error as NSError
            guard failure.domain == NSCocoaErrorDomain,
                  [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(failure.code),
                  try !FileManager.default.contentsOfDirectory(atPath: documents.path).contains(marker.lastPathComponent)
            else { throw error }
            return nil
        }
        if let id = UUID(uuidString: String(decoding: data, as: UTF8.self)) {
            return Recovery(window: id, cleanupPending: true)
        }
        let record = try JSONDecoder().decode(Recovery.self, from: data)
        guard !record.abandoned || record.cleanupPending else { throw CoreError.invalidScope }
        return record
    }

    static func saveRecovery(_ next: Recovery?, replacing previous: Recovery?, in documents: URL) throws {
        guard try loadRecovery(in: documents) == previous else { throw CoreError.conflict }
        let marker = documents.appending(path: ".active-batch")
        if let next {
            try JSONEncoder().encode(next).write(to: marker, options: [.atomic, .completeFileProtection])
        } else if previous != nil {
            try FileManager.default.removeItem(at: marker)
        }
    }

    func save(_ report: TrialReport) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(report).write(to: folder.appending(path: "report.json"),
                                        options: [.atomic, .completeFileProtection])
    }

    func start(pass: Int, device: UUID) throws {
        let root = folder.appending(path: "pass-\(pass)")
        guard !FileManager.default.fileExists(atPath: root.path), archive == nil else { throw CoreError.conflict }
        self.device = device.uuidString
        day = String(ISO8601DateFormatter().string(from: Date()).prefix(10))
        passFolder = root
        seen = [:]
        originalHashes = [:]
        archive = try Archive(root: root, backupRoot: nil, protection: .completeUnlessOpen)
    }

    private static func hash(_ data: Data) -> String {
        CryptoKit.SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func fingerprint(_ page: FlashPage) throws -> Fingerprint {
        guard page.classification != .malformed, let index = page.index, let session = page.session,
              let flash = page.flashPageBytes else {
            throw CoreError.malformed
        }
        return Fingerprint(session: session, index: index, bufferSHA256: hash(page.raw),
                           flashSHA256: hash(flash), classification: page.classification.rawValue)
    }

    enum Capture: Equatable { case discarded(UInt32), stored(complete: Bool) }

    func capture(_ bytes: Data, expected: Set<UInt32>, excluded: Set<UInt32> = []) throws -> Capture {
        let index: UInt32
        do { index = try FlashPage.trialIndex(of: bytes) }
        catch {
            if let candidate = FlashPage.trialIndexCandidates(of: bytes).first(where: expected.contains) {
                guard let archive else { throw CoreError.invalidScope }
                try archive.preserveUnverifiedCapture(bytes, index: candidate, conflictingReplay: false)
            }
            throw error
        }
        guard !expected.contains(index) || !excluded.contains(index) else { throw CoreError.conflict }
        if excluded.contains(index) { return .discarded(index) }
        guard expected.contains(index) else { throw CoreError.invalidScope }
        guard let archive else { throw CoreError.invalidScope }
        let hash = Self.hash(bytes)
        if let original = originalHashes[index] {
            if original != hash {
                try archive.preserveUnverifiedCapture(bytes, index: index, conflictingReplay: true)
                throw CoreError.conflict
            }
            guard seen[index] != nil else { throw CoreError.malformed }
            return .stored(complete: Set(seen.keys) == expected)
        }
        let session: UInt32
        do { session = try FlashPage.trialSession(of: bytes) }
        catch {
            try archive.preserveUnverifiedCapture(bytes, index: index, conflictingReplay: false)
            originalHashes[index] = hash
            throw error
        }
        let scope = try PageScope(device: device, session: session, epoch: "trial")
        let page = try archive.capture(storageBuffer: bytes, scope: scope, index: index, day: day)
        originalHashes[index] = hash
        seen[index] = try Self.fingerprint(page)
        return .stored(complete: Set(seen.keys) == expected)
    }

    func finish(allowIncomplete: Bool = false) throws -> [Fingerprint] {
        guard let passFolder else { return [] }
        archive?.close()
        archive = nil
        self.passFolder = nil
        let disk = try Archive(root: passFolder, backupRoot: nil, protection: .completeUnlessOpen)
        defer { disk.close() }
        var saved: [Fingerprint] = []
        try disk.forEachEntry { entry in
            let raw = try Data(contentsOf: passFolder.appending(path: entry.rawPath))
            guard entry.sha256 == Self.hash(raw), originalHashes[entry.index] == entry.sha256 else { throw CoreError.conflict }
            if allowIncomplete && seen[entry.index] == nil { return }
            let mark = try Self.fingerprint(FlashPage(storageBuffer: raw))
            guard seen[mark.index] == mark else { throw CoreError.conflict }
            saved.append(mark)
        }
        guard saved.count == seen.count, allowIncomplete || originalHashes.count == seen.count else { throw CoreError.conflict }
        return saved.sorted { $0.index < $1.index }
    }

    static func compare(first: [Fingerprint], second: [Fingerprint], expected: [UInt32]) throws -> (flash: Bool, buffer: Bool) {
        guard !expected.isEmpty, expected == Array(Set(expected)).sorted(),
              first.map(\.index) == expected, second.map(\.index) == expected else { throw CoreError.conflict }
        let pairs = zip(first, second)
        return (pairs.allSatisfy { $0.session == $1.session && $0.flashSHA256 == $1.flashSHA256 },
                pairs.allSatisfy { $0.session == $1.session && $0.bufferSHA256 == $1.bufferSHA256 })
    }
}
