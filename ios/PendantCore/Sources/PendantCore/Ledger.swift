import Foundation

public struct PageScope: Codable, Hashable, Sendable {
    public let device: String
    public let session: UInt32
    /// Explicit host-assigned sequence epoch; never inferred from max(index) or reused across wrap.
    public let epoch: String
    public init(device: String, session: UInt32, epoch: String) throws {
        func safe(_ value: String) -> Bool {
            !value.isEmpty && value.count <= 80 && value.utf8.allSatisfy {
                (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45
            }
        }
        guard safe(device), safe(epoch) else { throw CoreError.invalidScope }
        self.device = device; self.session = session; self.epoch = epoch
    }
    var directoryName: String { "d\(device.utf8.count)-\(device)-s\(session)-e\(epoch)" }
}

public struct LedgerEntry: Codable, Equatable, Sendable {
    public let scope: PageScope
    public let index: UInt32
    public let rawPath: String
    public let sha256: String
    public let classification: PageClassification
    public let verified: Bool
    public let backupVerified: Bool
    public let ackable: Bool
}

/// Append-only JSONL. Only Archive can originate entries after a durable raw write.
public struct Ledger {
    public private(set) var entries: [LedgerEntry] = []
    private(set) var bytes = Data()
    let url: URL
    let files: any DurableFiles

    init(url: URL, files: any DurableFiles) throws {
        self.url = url; self.files = files
        if FileManager.default.fileExists(atPath: url.path) {
            bytes = try files.read(url)
            guard bytes.isEmpty || bytes.last == 10 else { throw CoreError.corruptLedger }
            let decoder = JSONDecoder()
            do {
                for line in bytes.split(separator: 10, omittingEmptySubsequences: false).dropLast() {
                    guard !line.isEmpty else { throw CoreError.corruptLedger }
                    let entry = try decoder.decode(LedgerEntry.self, from: Data(line))
                    _ = try PageScope(device: entry.scope.device, session: entry.scope.session, epoch: entry.scope.epoch)
                    guard entry.sha256.count == 64, entry.verified,
                          entry.ackable == (entry.classification == .audio) else { throw CoreError.corruptLedger }
                    entries.append(entry)
                }
            } catch { throw CoreError.corruptLedger }
        }
    }

    mutating func append(_ entry: LedgerEntry) throws {
        // Full integrity is checked before every boundary calculation. For append,
        // verify the length and the new suffix rather than rereading a growing log
        // twice for every page (quadratic IO on long captures).
        if FileManager.default.fileExists(atPath: url.path) {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard (attributes[.size] as? NSNumber)?.intValue == bytes.count else { throw CoreError.corruptLedger }
        } else if !bytes.isEmpty { throw CoreError.corruptLedger }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let line = try encoder.encode(entry) + Data([10])
        try files.append(line, to: url)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(bytes.count))
        guard try handle.readToEnd() == line else { throw CoreError.corruptLedger }
        bytes.append(line)
        entries.append(entry)
    }

    func validateDisk() throws {
        if bytes.isEmpty && !FileManager.default.fileExists(atPath: url.path) { return }
        guard try files.read(url) == bytes else { throw CoreError.corruptLedger }
    }
}
