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

private func sources(under folder: String, excluding excluded: String? = nil) throws -> [URL] {
    try swiftFiles(under: folder).filter { url in excluded.map { !url.path.contains("/\($0)/") } ?? true }
}

private let networkPattern = #"\b(?:NS)?URLSession\w*\b|\bURLRequest\b|\bURLProtocol\b|\bURLResponse\b|\bNWConnection\b|\bimport\s+(?:Network|FoundationNetworking|CFNetwork)\b|(?i)https?://"#

/// §5.4: the assistant code has no path to raw pages or the ledger, and each target imports only
/// what it needs.
@Test func theModelLayerCannotReachTheArchive() throws {
    let manifest = try String(contentsOf: packageRoot.appending(path: "Package.swift"), encoding: .utf8)
    #expect(!manifest.contains(".package("), "PendantAssistant must not depend on another package")
    for forbidden in ["PendantCore", "PendantAudio", "PendantKeeper"] {
        #expect(!manifest.contains("\"\(forbidden)\""))
        #expect(!manifest.contains("../\(forbidden)"))
    }
    let rules: [(files: [URL], allowed: Set<String>)] = [
        (try sources(under: "Sources/PendantModels", excluding: "Transport"), ["Foundation", "FoundationModels", "Security", "os"]),
        (try swiftFiles(under: "Sources/PendantModels/Transport"), ["Foundation", "FoundationNetworking", "PendantModels"]),
        (try swiftFiles(under: "Sources/PendantModelsTesting"), ["Foundation", "PendantModels"]),
        // Hand-offs and Shortcuts leave through another app; this target has no network code (§2.2).
        (try swiftFiles(under: "Sources/PendantAssistant"), ["Foundation", "PendantModels"]),
        // Ask's history (phase 3b-1): SQLite and nothing that reaches the network.
        (try swiftFiles(under: "Sources/PendantAssistantStore"), ["Foundation", "PendantModels", "PendantAssistant", "SQLite3"]),
        // Imported Limitless history (phase 6a-1): its own store, with no path to Ask's history, the archive or the network.
        (try swiftFiles(under: "Sources/PendantHistory"), ["Foundation", "PendantModels", "SQLite3", "CryptoKit"]),
        (try swiftFiles(under: "Tests"), ["Foundation", "FoundationNetworking", "Security", "Testing", "PendantModels",
                                          "PendantModelsTesting", "PendantModelsTransport", "PendantAssistant",
                                          "PendantAssistantStore", "PendantHistory"]),
    ]
    for rule in rules {
        for file in rule.files {
            let source = try String(contentsOf: file, encoding: .utf8)
            for module in imports(in: source) {
                #expect(rule.allowed.contains(module), "\(file.lastPathComponent) imports \(module)")
            }
        }
    }
}

/// §4.1: network code appears only under PendantModels/Transport, which is its own module.
@Test func networkCodeIsOnlyInTransport() throws {
    let forbidden = try NSRegularExpression(pattern: networkPattern)
    for file in try sources(under: "Sources/PendantModels", excluding: "Transport") + swiftFiles(under: "Sources/PendantModelsTesting")
        + swiftFiles(under: "Sources/PendantAssistant") + swiftFiles(under: "Sources/PendantAssistantStore")
        + swiftFiles(under: "Sources/PendantHistory") {
        let source = try String(contentsOf: file, encoding: .utf8)
        let match = forbidden.firstMatch(in: source, range: NSRange(source.startIndex..., in: source))
        #expect(match == nil, "\(file.lastPathComponent) contains network code")
    }
}

/// A build without the flag compiles Transport empty, so every file there is wrapped whole, and
/// one file opens sessions.
@Test func transportIsGatedAndHasOneSessionOpener() throws {
    for file in try swiftFiles(under: "Sources/PendantModels/Transport") {
        let source = try String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(source.hasPrefix("#if !KEEPER_AI_NETWORK_DISABLED\n"), "\(file.lastPathComponent) is not gated")
        #expect(source.hasSuffix("\n#endif"), "\(file.lastPathComponent) is not gated to its end")
        let opensSessions = source.contains("URLSession(")
        #expect(opensSessions == (file.lastPathComponent == "HTTPStream.swift"), "\(file.lastPathComponent) opens a session")
    }
    let manifest = try String(contentsOf: packageRoot.appending(path: "Package.swift"), encoding: .utf8)
    #expect(manifest.contains(#"path: "Sources/PendantModels/Transport""#))
    #expect(manifest.contains(#"exclude: ["Transport"]"#))
}

/// §4.5: the model layer and transport log only through AILog, which takes static strings,
/// numbers and enums.
@Test func onlyAILogLogs() throws {
    let logging = try NSRegularExpression(pattern: #"\b(?:print|debugPrint|dump|NSLog|os_log)\s*\(|\bLogger\s*\(|\bOSLog\b"#)
    for file in try swiftFiles(under: "Sources") where file.lastPathComponent != "AILog.swift" {
        let source = try String(contentsOf: file, encoding: .utf8)
        let match = logging.firstMatch(in: source, range: NSRange(source.startIndex..., in: source))
        #expect(match == nil, "\(file.lastPathComponent) logs outside AILog")
    }
    let helper = try String(contentsOf: packageRoot.appending(path: "Sources/PendantModels/AILog.swift"), encoding: .utf8)
    #expect(helper.contains("_ message: StaticString, _ values: Value..."))
    #expect(!helper.contains("case text("))
}

@Test func theBoundaryScansCatchViolations() throws {
    #expect(imports(in: "import PendantCore\n@testable import PendantAudio\n  import Foundation") ==
            ["PendantCore", "PendantAudio", "Foundation"])
    let forbidden = try NSRegularExpression(pattern: networkPattern)
    for sample in ["URLSession.shared", "let u = \"HTTPS://x\"", "var r: URLRequest", "import FoundationNetworking"] {
        #expect(forbidden.firstMatch(in: sample, range: NSRange(sample.startIndex..., in: sample)) != nil)
    }
}
