import Foundation
import Testing

private let packageRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

private func swiftFiles(under folder: String) throws -> [URL] {
    let directory = packageRoot.appending(path: folder)
    let enumerator = try #require(FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil))
    let files = enumerator.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
    try #require(!files.isEmpty)
    return files
}

private func imports(in source: String) -> [String] {
    source.components(separatedBy: .newlines).compactMap { line in
        let words = line.replacingOccurrences(of: "@testable ", with: "").replacingOccurrences(of: "@preconcurrency ", with: "")
            .trimmingCharacters(in: .whitespaces).split(separator: " ")
        return words.count >= 2 && words[0] == "import" ? String(words[1]) : nil
    }
}

/// §5.4: the assistant code has no path to raw pages or the ledger.
@Test func theModelLayerCannotReachTheArchive() throws {
    let manifest = try String(contentsOf: packageRoot.appending(path: "Package.swift"), encoding: .utf8)
    #expect(!manifest.contains(".package("), "PendantAssistant must not depend on another package in phase 1a")
    for forbidden in ["PendantCore", "PendantAudio", "PendantKeeper"] {
        #expect(!manifest.contains("\"\(forbidden)\""))
        #expect(!manifest.contains("../\(forbidden)"))
    }
    let allowed: Set<String> = ["Foundation", "FoundationModels", "PendantModels", "PendantModelsTesting", "Testing"]
    for file in try swiftFiles(under: "Sources") + swiftFiles(under: "Tests") {
        let source = try String(contentsOf: file, encoding: .utf8)
        for module in imports(in: source) {
            #expect(allowed.contains(module), "\(file.lastPathComponent) imports \(module)")
        }
    }
}

/// Phase 1a has no network code at all. Phase 1b allows it only under PendantModels/Transport.
@Test func phase1aSourcesHaveNoNetworkCode() throws {
    let forbidden = try NSRegularExpression(pattern:
        #"\b(?:NS)?URLSession\w*\b|\bURLRequest\b|\bURLProtocol\b|\bNWConnection\b|\bimport\s+(?:Network|FoundationNetworking|CFNetwork)\b|(?i)https?://"#)
    for file in try swiftFiles(under: "Sources") {
        let source = try String(contentsOf: file, encoding: .utf8)
        let match = forbidden.firstMatch(in: source, range: NSRange(source.startIndex..., in: source))
        #expect(match == nil, "\(file.lastPathComponent) contains network code")
    }
}

@Test func theBoundaryScansCatchViolations() throws {
    #expect(imports(in: "import PendantCore\n@testable import PendantAudio\n  import Foundation") ==
            ["PendantCore", "PendantAudio", "Foundation"])
    let forbidden = try NSRegularExpression(pattern: #"\b(?:NS)?URLSession\w*\b|(?i)https?://"#)
    for sample in ["URLSession.shared", "let u = \"HTTPS://x\""] {
        #expect(forbidden.firstMatch(in: sample, range: NSRange(sample.startIndex..., in: sample)) != nil)
    }
}
