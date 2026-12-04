import Foundation
import Testing
@testable import PendantModels

private func temporarySupport() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: "assistant-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@Test func routesAreSavedIntoTheUserLayerWithoutLosingOtherKeys() throws {
    let support = try temporarySupport()
    defer { try? FileManager.default.removeItem(at: support) }
    let library = AssistantLibrary(support: support)
    #expect(library.directory.lastPathComponent == "Assistant Library")
    #expect(try library.loadCatalog(defaults: Data(tieredConfig.utf8)).userLayer == .absent)

    let defaults = Data(tieredConfig.utf8)
    try library.saveRoute([ref("mac/llama"), ref("apple/system")], for: .ask, defaults: defaults)
    var merged = try library.loadCatalog(defaults: Data(tieredConfig.utf8))
    #expect(merged.userLayer == .applied)
    #expect(merged.route(for: .ask) == [ref("mac/llama"), ref("apple/system")])

    // A hand-added provider survives a route change made in the app.
    let edited = """
        { "schema": 1, "note": "synthetic", "providers": [{ "id": "lan", "kind": "openai-chat-completions", "name": "Desk",
          "baseURL": "http://10.0.0.5:8080/v1", "models": [{ "id": "q", "context": 4096 }] }],
          "routes": { "ask": ["lan/q"] } }
        """
    try Data(edited.utf8).write(to: library.userConfigURL)
    try library.saveRoute([ref("lan/q"), ref("apple/system")], for: .suggestions, defaults: defaults)
    merged = try library.loadCatalog(defaults: Data(tieredConfig.utf8))
    #expect(merged.provider("lan") != nil)
    #expect(merged.route(for: .ask) == [ref("lan/q")])
    #expect(merged.route(for: .suggestions) == [ref("lan/q"), ref("apple/system")])
    let object = try JSONSerialization.jsonObject(with: Data(contentsOf: library.userConfigURL)) as? [String: Any]
    #expect(object?["note"] as? String == "synthetic")

    try library.resetRoute(for: .suggestions, defaults: defaults)
    #expect(try library.loadCatalog(defaults: Data(tieredConfig.utf8)).route(for: .suggestions) == [ref("apple/system")])
}

@Test func aBrokenUserFileIsNeverOverwritten() throws {
    let support = try temporarySupport()
    defer { try? FileManager.default.removeItem(at: support) }
    let library = AssistantLibrary(support: support)
    try FileManager.default.createDirectory(at: library.directory, withIntermediateDirectories: true)
    let broken = Data("{ \"schema\": 1, \"providers\": [ ".utf8)
    try broken.write(to: library.userConfigURL)
    let merged = try library.loadCatalog(defaults: Data(tieredConfig.utf8))
    guard case .rejected = merged.userLayer else {
        Issue.record("A broken file was accepted")
        return
    }
    #expect(merged.route(for: .ask) == [ref("cloud/big"), ref("mac/llama"), ref("apple/system")])
    #expect(throws: ConfigError.self) { try library.saveRoute([ref("apple/system")], for: .ask, defaults: Data(tieredConfig.utf8)) }
    #expect(try Data(contentsOf: library.userConfigURL) == broken)
}

@Test func featureSwitchesRoundTripAndDefaultToOnDevice() throws {
    let support = try temporarySupport()
    defer { try? FileManager.default.removeItem(at: support) }
    let library = AssistantLibrary(support: support)
    #expect(library.loadPolicies().isEmpty)
    #expect(RoutingState().policy(for: .ask) == .onDeviceOnly)
    let policies: [Feature: FeaturePolicy] = [.ask: FeaturePolicy(allowCloud: true), .suggestions: FeaturePolicy(allowHomeNetwork: true)]
    try library.savePolicies(policies)
    #expect(library.loadPolicies() == policies)
    try Data("garbage".utf8).write(to: library.featureSettingsURL)
    #expect(library.loadPolicies().isEmpty)
}
