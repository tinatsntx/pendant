import Foundation
import Testing

@Test func productionSourcesStayOffline() throws {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let sources = root.appending(path: "Sources")
    let enumerator = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
    let productionSources = enumerator.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
    try #require(!productionSources.isEmpty)
    let files = productionSources + [root.appending(path: "Package.swift")]
    let forbidden = try [
        #"\b(?:NS)?URLSession\w*\b"#,
        #"\bNetwork\b"#,
        #"(?i)https?://"#,
        #"requiresOnDeviceRecognition\s*=\s*false"#,
        #"\b(assetInstallationRequest|downloadAndInstall)\b"#,
    ].map { try NSRegularExpression(pattern: $0) }
    for file in files {
        let source = try String(contentsOf: file, encoding: .utf8)
        let range = NSRange(source.startIndex..., in: source)
        for pattern in forbidden {
            #expect(pattern.firstMatch(in: source, range: range) == nil, "\(file.lastPathComponent): \(pattern.pattern)")
        }
    }
}
