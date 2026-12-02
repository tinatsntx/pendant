import Foundation
@testable import PendantCore

enum ReplayExportStage: CaseIterable { case pageCopied, manifestWritten, reportWritten, published }

private struct ReplayManifestFile: Encodable {
    let path: String
    let sha256: String
}

// Keeper depends on Core. Core tests cannot import KeeperArchive.export. Mirror its
// sorted manifests, consolidated JSONL ledger and evidence/<kind>/<index>-<sha>.page.
struct ReplayEvidence {
    let source: String
    let path: String
    let digest: String

    init(folder: String, index: UInt32, captured: Data, sourceName: String? = nil) {
        digest = SHA256.hex(captured)
        let name = "\(index)-\(digest).page"
        source = folder + "/" + (sourceName ?? name)
        path = "evidence/\(folder)/\(name)"
    }
}

func exportReplay(_ archive: Archive, to destination: URL, report: Data,
                  evidence: [ReplayEvidence] = [],
                  stage: (ReplayExportStage) -> Void = { _ in }) throws {
    let manager = FileManager.default
    let staging = destination.deletingLastPathComponent().appendingPathComponent(".replay-export-\(UUID())")
    try manager.createDirectory(at: staging, withIntermediateDirectories: false)
    defer { try? manager.removeItem(at: staging) }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    var listed: [ReplayManifestFile] = []
    func write(_ bytes: Data, _ path: String, digest: String) throws {
        guard SHA256.hex(bytes) == digest else { throw CoreError.storageFailure }
        let target = staging.appendingPathComponent(path)
        try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: target, options: .withoutOverwriting)
        listed.append(ReplayManifestFile(path: path, sha256: digest))
    }
    func write(_ bytes: Data, _ path: String) throws {
        try write(bytes, path, digest: SHA256.hex(bytes))
    }
    var entries: [LedgerEntry] = []
    try archive.forEachEntry { entries.append($0) }
    var ledger = Data()
    var rows: [ReplayManifestFile] = []
    for entry in entries.sorted(by: { $0.rawPath < $1.rawPath }) {
        try write(Data(contentsOf: archive.root.appendingPathComponent(entry.rawPath)), entry.rawPath, digest: entry.sha256)
        rows.append(ReplayManifestFile(path: String(entry.rawPath.dropFirst("raw/".count)), sha256: entry.sha256))
        ledger.append(try encoder.encode(entry))
        ledger.append(10)
        stage(.pageCopied)
    }
    try write(ledger, "ledger/ledger.jsonl")
    try write(encoder.encode(["files": rows]), "raw-manifest.json")
    stage(.manifestWritten)
    var present = Set<String>()
    for folder in ["unverified", "conflicts", "quarantine"] {
        let directory = archive.root.appendingPathComponent(folder)
        if manager.fileExists(atPath: directory.path) {
            for name in try manager.contentsOfDirectory(atPath: directory.path) {
                present.insert("\(folder)/\(name)")
            }
        }
    }
    guard present == Set(evidence.map(\.source)) else { throw CoreError.storageFailure }
    for item in evidence {
        try write(Data(contentsOf: archive.root.appendingPathComponent(item.source)), item.path, digest: item.digest)
    }
    try write(report, "report.json")
    struct Manifest: Encodable { let files: [ReplayManifestFile]; let evidenceOnly: Bool }
    let inventory = Manifest(files: listed.sorted { $0.path < $1.path }, evidenceOnly: rows.isEmpty)
    try encoder.encode(inventory).write(to: staging.appendingPathComponent("export-manifest.json"))
    stage(.reportWritten)
    try manager.moveItem(at: staging, to: destination)
    stage(.published)
}
