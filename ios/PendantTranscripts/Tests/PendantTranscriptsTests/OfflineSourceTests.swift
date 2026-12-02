import Foundation
import Testing

@Test func productionSourcesStayOffline() throws {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let sources = root.appending(path: "Sources")
    let enumerator = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
    let productionSources = enumerator.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
    try #require(!productionSources.isEmpty)
    var files = productionSources + [root.appending(path: "Package.swift")]
    let app = root.deletingLastPathComponent().appending(path: "PendantKeeper/App")
    if FileManager.default.fileExists(atPath: app.path) {
        files.append(app.appending(path: "KeeperAutoTranscription.swift"))
    }
    let installer = sources.appending(path: "PendantTranscripts/SpeechAssetInstaller.swift").standardizedFileURL
    let forbidden = try offlinePatterns()
    for file in files {
        let source = try String(contentsOf: file, encoding: .utf8)
        let range = NSRange(source.startIndex..., in: source)
        for pattern in forbidden {
            #expect(pattern.firstMatch(in: source, range: range) == nil, "\(file.lastPathComponent): \(pattern.pattern)")
        }
        let violations = installationViolations(in: source, installer: file.standardizedFileURL == installer)
        #expect(violations.isEmpty, "\(file.path): unguarded installation API on lines \(violations)")
    }
}

private func offlinePatterns() throws -> [NSRegularExpression] {
    try [
        #"\b(?:NS)?URLSession\w*\b"#,
        #"\b(?:Network|FoundationNetworking|CFNetwork)\b"#,
        #"(?i)https?://"#,
        #"requiresOnDeviceRecognition\s*=\s*false"#,
    ].map { try NSRegularExpression(pattern: $0) }
}

@Test func localFoundationModelsPassesTheOfflineScan() throws {
    let patterns = try offlinePatterns()
    func isAllowed(_ source: String) -> Bool {
        patterns.allSatisfy { $0.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)) == nil }
    }
    #expect(isAllowed("import FoundationModels\nlet model = SystemLanguageModel.default"))
    for source in ["import Network", "import FoundationNetworking", "NSURLSession()", "URLSession.shared",
                   "http://example.invalid", "HTTPS://example.invalid", "request.requiresOnDeviceRecognition = false"] {
        #expect(!isAllowed(source))
    }
}

private func installationViolations(in source: String, installer: Bool) -> [Int] {
    var guardedBranches: [Bool] = []
    var violations: [Int] = []
    for (offset, line) in source.components(separatedBy: "\n").enumerated() {
        let directive = line.trimmingCharacters(in: .whitespacesAndNewlines)
        let keyword = directive.prefix { $0 == "#" || $0.isLetter }
        switch keyword {
        case "#if": guardedBranches.append(directive == "#if PENDANT_ALLOW_SPEECH_ASSET_INSTALL")
        case "#else", "#elseif":
            if !guardedBranches.isEmpty { guardedBranches[guardedBranches.count - 1] = false }
        case "#endif": _ = guardedBranches.popLast()
        default: break
        }
        if line.range(of: #"\b(assetInstallationRequest|downloadAndInstall)\b"#, options: .regularExpression) != nil,
           !installer || !guardedBranches.contains(true) {
            violations.append(offset + 1)
        }
    }
    return violations
}

@Test func downloadExceptionRequiresTheInstallerAndThePositiveFlagBranch() {
    let sample = """
        #if PENDANT_ALLOW_SPEECH_ASSET_INSTALL
        #if os(iOS)
        assetInstallationRequest()
        #endif
        downloadAndInstall()
        #elseif os(macOS)
        downloadAndInstall()
        #else
        assetInstallationRequest()
        #endif
        downloadAndInstall()
        """
    #expect(installationViolations(in: sample, installer: true) == [7, 9, 11])
    #expect(installationViolations(in: sample, installer: false) == [3, 5, 7, 9, 11])
}
