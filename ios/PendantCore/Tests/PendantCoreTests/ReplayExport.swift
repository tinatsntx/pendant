import Foundation
@testable import PendantCore

enum ReplayExportStage: CaseIterable { case pageCopied, manifestWritten, reportWritten, published }

private struct ReplayManifestFile: Encodable {
    let path: String
    let sha256: String
}

/// Test fixture in Keeper's USB layout. Use the ledger's digests so the independent
/// verifier checks the captured files against the hashes committed by PendantCore.
func exportReplay(_ archive: Archive, to destination: URL, report: Data,
                  stage: (ReplayExportStage) -> Void = { _ in }) throws {
    let manager = FileManager.default
    let staging = destination.deletingLastPathComponent().appendingPathComponent(".replay-export-\(UUID())")
    try manager.createDirectory(at: staging, withIntermediateDirectories: false)
    defer { try? manager.removeItem(at: staging) }
    var rows: [ReplayManifestFile] = []
    try archive.forEachEntry { entry in
        let target = staging.appendingPathComponent(entry.rawPath)
        try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try manager.copyItem(at: archive.root.appendingPathComponent(entry.rawPath), to: target)
        rows.append(ReplayManifestFile(path: String(entry.rawPath.dropFirst("raw/".count)), sha256: entry.sha256))
        stage(.pageCopied)
    }
    let manifest = ["files": rows.sorted { $0.path < $1.path }]
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    try encoder.encode(manifest).write(to: staging.appendingPathComponent("raw-manifest.json"))
    stage(.manifestWritten)
    for folder in ["unverified", "quarantine"] {
        let source = archive.root.appendingPathComponent(folder)
        if manager.fileExists(atPath: source.path) {
            try manager.copyItem(at: source, to: staging.appendingPathComponent(folder))
        }
    }
    try report.write(to: staging.appendingPathComponent("report.json"))
    stage(.reportWritten)
    try manager.moveItem(at: staging, to: destination)
    stage(.published)
}
