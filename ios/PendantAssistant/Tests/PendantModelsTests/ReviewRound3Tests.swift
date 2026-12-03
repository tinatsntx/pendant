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

// A switch written twice must not load as whichever value the decoder keeps.
@Test(arguments: [
    #"{"schema":1,"features":{"ask":{"allowCloud":true,"allowCloud":false}}}"#,
    #"{"schema":1,"features":{"ask":{"allowCloud":false,"allowCloud":true}}}"#,
    #"{"schema":1,"features":{"ask":{"allowCloud":true}},"features":{}}"#,
    #"{"schema":1,"features":{"ask":{"allowCloud":true},}}"#,
])
func conflictingOrLooseSwitchesFallBackOnDevice(written: String) throws {
    let library = try temporaryLibrary()
    defer { try? FileManager.default.removeItem(at: library.support) }
    try Data(written.utf8).write(to: library.featureSettingsURL)
    let settings = library.loadFeatureSettings()
    guard case .rejected = settings.state else { Issue.record("Loaded \(settings.state)"); return }
    #expect(settings.policies.isEmpty)
    #expect(library.loadPolicies()[.ask]?.allowCloud != true)
}

// The owner's config layer is not used when it repeats a key.
@Test func aUserConfigThatRepeatsAKeyIsNotUsed() throws {
    let library = try temporaryLibrary()
    defer { try? FileManager.default.removeItem(at: library.support) }
    let written = #"{"schema":1,"routes":{"ask":["apple/system"],"ask":["apple/system"]}}"#
    try Data(written.utf8).write(to: library.userConfigURL)
    let catalog = try library.loadCatalog()
    guard case .rejected(let issues) = catalog.userLayer else { Issue.record("Used \(catalog.userLayer)"); return }
    #expect(issues.contains { $0.message.contains("repeats a key") })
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
