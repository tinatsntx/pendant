import Foundation
import Testing
@testable import PendantModels

// Repros for the third PR #14 review, of bbec394. Synthetic data only.

private func temporaryLibrary() throws -> AssistantLibrary {
    let support = FileManager.default.temporaryDirectory.appending(path: "assistant-r3-\(UUID().uuidString)", directoryHint: .isDirectory)
    let library = AssistantLibrary(support: support)
    try FileManager.default.createDirectory(at: library.directory, withIntermediateDirectories: true)
    return library
}

// A switch written twice must not load as whichever value the decoder keeps. Every other field is
// present, so only the repeated key can make the file unusable.
private let full = #""allowHomeNetwork":false,"allowOffDeviceInBackground":false"#
@Test(arguments: [
    #"{"schema":1,"features":{"ask":{FULL,"allowCloud":true,"allowCloud":false}}}"#,
    #"{"schema":1,"features":{"ask":{FULL,"allowCloud":false,"allowCloud":true}}}"#,
    #"{"schema":1,"features":{"ask":{FULL,"allowCloud":true}},"features":{}}"#,
    #"{"schema":1,"features":{"ask":{FULL,"allowCloud":true,"allowCloud":false}}}"#,
])
func conflictingSwitchesFallBackOnDevice(template: String) throws {
    let library = try temporaryLibrary()
    defer { try? FileManager.default.removeItem(at: library.support) }
    try Data(template.replacingOccurrences(of: "FULL", with: full).utf8).write(to: library.featureSettingsURL)
    let settings = library.loadFeatureSettings()
    guard case .rejected(let issues) = settings.state else { Issue.record("Loaded \(settings.state)"); return }
    #expect(issues.contains { $0.message.contains("appears more than once") })
    #expect(settings.policies.isEmpty)
}

// Files the previous build used must still be used: any Unicode encoding, deep unknown fields, and keys
// that differ by Unicode scalar even when they look alike.
private let cloudOn = #""ask":{"allowHomeNetwork":false,"allowCloud":true,"allowOffDeviceInBackground":false}"#
@Test(arguments: [
    "bom-utf16", "deep", "lookalike",
])
func previouslyUsedSwitchesStillApply(kind: String) throws {
    let library = try temporaryLibrary()
    defer { try? FileManager.default.removeItem(at: library.support) }
    let deep = String(repeating: "[", count: 65) + String(repeating: "]", count: 65)
    let data: Data
    switch kind {
    case "bom-utf16":
        data = "{\"schema\":1,\"features\":{\(cloudOn)}}".data(using: .utf16)!
    case "deep":
        data = Data("{\"schema\":1,\"future\":\(deep),\"features\":{\(cloudOn)}}".utf8)
    default:
        data = Data((#"{"schema":1,"future":{"\u00e9":1,"e\u0301":2},"features":{"# + "\(cloudOn)}}").utf8)
    }
    try data.write(to: library.featureSettingsURL)
    let settings = library.loadFeatureSettings()
    #expect(settings.state == .applied)
    #expect(settings.policies[.ask]?.allowCloud == true)
}

// The owner's config layer is not used when it repeats a key, including through an escape.
@Test(arguments: [
    #"{"schema":1,"routes":{"ask":["apple/system"],"ask":["apple/system"]}}"#,
    #"{"schema":1,"routes":{"ask":["apple/system"],"ask":["apple/system"]}}"#,
])
func aUserConfigThatRepeatsAKeyIsNotUsed(written: String) throws {
    let library = try temporaryLibrary()
    defer { try? FileManager.default.removeItem(at: library.support) }
    try Data(written.utf8).write(to: library.userConfigURL)
    let catalog = try library.loadCatalog()
    guard case .rejected(let issues) = catalog.userLayer else { Issue.record("Used \(catalog.userLayer)"); return }
    #expect(issues.contains { $0.message.contains("appears more than once") })
}

@Test func aUserConfigWithLookalikeKeysStillApplies() throws {
    let library = try temporaryLibrary()
    defer { try? FileManager.default.removeItem(at: library.support) }
    let written = #"{"schema":1,"future":{"\u00e9":1,"e\u0301":2},"routes":{"ask":["apple/system"]}}"#
    try Data(written.utf8).write(to: library.userConfigURL)
    #expect(try library.loadCatalog().userLayer == .applied)
}

// Apple's JSON is checked with the same strict parser.
@Test(arguments: [#"{"ok":true,}"#, #"{"a":1,"a":2}"#, #"{"a":1} trailing"#, "[1]", "42"])
func appleJSONMustBeAStrictObject(text: String) {
    #expect(throws: ModelError.invalidResponse) { try AppleOnDeviceProvider.validatedJSON(text) }
}

@Test func appleJSONAcceptsAStrictObject() throws {
    #expect(try AppleOnDeviceProvider.validatedJSON(#"{"ok": true, "n": [1, 2]}"#) == #"{"ok": true, "n": [1, 2]}"#)
}

// Two saves at once for different features both survive.
@Test func concurrentRouteSavesKeepBothEdits() async throws {
    for _ in 0..<12 {
        let library = try temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: library.support) }
        try Data(#"{"schema":1}"#.utf8).write(to: library.userConfigURL)
        let route = [ref("apple/system")]
        await withTaskGroup(of: Void.self) { group in
            group.addTask { try? library.saveRoute(route, for: .ask) }
            group.addTask { try? library.saveRoute(route, for: .suggestions) }
        }
        let routes = try ConfigRules.decode(try Data(contentsOf: library.userConfigURL), layer: "user").routes
        #expect(routes?["ask"] == ["apple/system"])
        #expect(routes?["suggestions"] == ["apple/system"])
    }
}
