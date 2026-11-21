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
    var first: [Fingerprint] = []
    var second: [Fingerprint] = []
    var flashHashesMatch: Bool?
    var bufferHashesMatch: Bool?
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

    init(id: UUID) throws {
        let path = URL.documentsDirectory.appending(path: "Trial-" + id.uuidString).appending(path: "report.json")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self = try decoder.decode(Self.self, from: Data(contentsOf: path))
        guard trial == id, flashHashesMatch == nil, snapshots.count >= 2,
              finished != nil || commands.contains(where: { $0.split(separator: " ").last == "startBatch" }),
              let lower = expected.first, let upper = expected.last, expected.count <= 256,
              upper >= lower, Int64(upper) - Int64(lower) + 1 == Int64(expected.count),
              expected == Array(lower...upper) else { throw CoreError.invalidScope }
        let baseline = snapshots[0], recorded = snapshots[1]
        guard baseline.totalPages == recorded.totalPages, recorded.newest == Int64(upper),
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

    init(id: UUID) throws {
        folder = URL.documentsDirectory.appending(path: "Trial-" + id.uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
            attributes: [.protectionKey: FileProtectionType.complete])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var url = folder
        try url.setResourceValues(values)
    }

    // A small local pointer lets a normal app relaunch offer the interrupted window.
    // Keep the partial archive intact and redownload into a new trial directory.
    private static var activeBatchURL: URL { URL.documentsDirectory.appending(path: ".active-batch") }
    static var activeBatch: UUID? {
        guard let text = try? String(contentsOf: activeBatchURL, encoding: .utf8) else { return nil }
        return UUID(uuidString: text)
    }
    static func markBatch(_ id: UUID) throws {
        try Data(id.uuidString.utf8).write(to: activeBatchURL, options: [.atomic, .completeFileProtection])
    }
    static func clearBatch(_ id: UUID) throws {
        if activeBatch == id { try FileManager.default.removeItem(at: activeBatchURL) }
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
        archive = try Archive(root: root, backupRoot: nil, protection: .completeUnlessOpen)
    }

    private static func hash(_ data: Data) -> String {
        CryptoKit.SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func fingerprint(_ page: FlashPage) throws -> Fingerprint {
        guard let index = page.index, let session = page.session, let flash = page.flashPageBytes else {
            throw CoreError.malformed
        }
        return Fingerprint(session: session, index: index, bufferSHA256: hash(page.raw),
                           flashSHA256: hash(flash), classification: page.classification.rawValue)
    }

    enum Capture: Equatable { case discarded(UInt32), stored(complete: Bool) }

    func capture(_ bytes: Data, expected: Set<UInt32>, excluded: Set<UInt32> = []) throws -> Capture {
        let index = try FlashPage.trialIndex(of: bytes)
        guard !expected.contains(index) || !excluded.contains(index) else { throw CoreError.conflict }
        if excluded.contains(index) { return .discarded(index) }
        guard expected.contains(index) else { throw CoreError.invalidScope }
        guard let archive else { throw CoreError.invalidScope }
        if let previous = seen[index] {
            guard previous.bufferSHA256 == Self.hash(bytes) else { throw CoreError.conflict }
        } else {
            let scope = try PageScope(device: device, session: FlashPage.trialSession(of: bytes), epoch: "trial")
            let page = try archive.capture(storageBuffer: bytes, scope: scope, index: index, day: day)
            seen[index] = try Self.fingerprint(page)
        }
        return .stored(complete: Set(seen.keys) == expected)
    }

    func finish() throws -> [Fingerprint] {
        guard let passFolder else { return [] }
        archive?.close()
        archive = nil
        self.passFolder = nil
        let disk = try Archive(root: passFolder, backupRoot: nil, protection: .completeUnlessOpen)
        defer { disk.close() }
        var saved: [Fingerprint] = []
        try disk.forEachEntry { entry in
            let raw = try Data(contentsOf: passFolder.appending(path: entry.rawPath))
            let mark = try Self.fingerprint(FlashPage(storageBuffer: raw))
            guard entry.sha256 == mark.bufferSHA256, seen[mark.index] == mark else { throw CoreError.conflict }
            saved.append(mark)
        }
        guard saved.count == seen.count else { throw CoreError.conflict }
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
