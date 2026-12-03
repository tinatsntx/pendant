import Foundation
import Testing
@testable import PendantModels
import PendantModelsTesting

// Repros for the second PR #14 review, of bfe3804. Synthetic data only.

private func temporaryLibrary() throws -> AssistantLibrary {
    let support = FileManager.default.temporaryDirectory.appending(path: "assistant-\(UUID().uuidString)", directoryHint: .isDirectory)
    let library = AssistantLibrary(support: support)
    try FileManager.default.createDirectory(at: library.directory, withIntermediateDirectories: true)
    return library
}

private func text(_ url: URL) throws -> String {
    String(decoding: try Data(contentsOf: url), as: UTF8.self)
}

// MARK: Finding 1: Keeper never saves a file that loading would discard

@Test func aRouteEditThatWouldPassTheSizeLimitIsRefused() throws {
    let library = try temporaryLibrary()
    defer { try? FileManager.default.removeItem(at: library.support) }
    let frame = #"{"schema":1,"note":""}"#
    let padding = String(repeating: "x", count: AssistantLibrary.maximumFileSize - 10 - frame.utf8.count)
    let large = Data(#"{"schema":1,"note":"\#(padding)"}"#.utf8)
    #expect(large.count == AssistantLibrary.maximumFileSize - 10)
    try large.write(to: library.userConfigURL)
    #expect(try library.loadCatalog().userLayer == .applied)

    do {
        try library.saveRoute([ref("apple/system")], for: .ask)
        Issue.record("A route edit that pushes the file past the size limit was saved")
    } catch let error as ConfigError {
        #expect(error.issues.contains { $0.message.contains("larger than Keeper reads") })
    }
    #expect(try Data(contentsOf: library.userConfigURL) == large)
    #expect(try library.loadCatalog().userLayer == .applied)
}

@Test func aSwitchEditThatWouldPassTheSizeLimitIsRefused() throws {
    let library = try temporaryLibrary()
    defer { try? FileManager.default.removeItem(at: library.support) }
    let frame = #"{"schema":1,"note":""}"#
    let padding = String(repeating: "x", count: AssistantLibrary.maximumFileSize - 10 - frame.utf8.count)
    let large = Data(#"{"schema":1,"note":"\#(padding)"}"#.utf8)
    try large.write(to: library.featureSettingsURL)
    #expect(library.loadFeatureSettings().state == .applied)

    #expect(throws: ConfigError.self) { try library.savePolicies([.ask: FeaturePolicy(allowCloud: true)]) }
    #expect(try Data(contentsOf: library.featureSettingsURL) == large)
    #expect(library.loadFeatureSettings().state == .applied)
}

// MARK: Finding 2: an edit changes nothing outside the edited value

/// Number and string forms a Double or a Swift `String` comparison would alter or merge.
private let exactValues = """
    { "schema": 1,
      "future": {
        "numbers": [9007199254740993.5, 123456789012345678901234567890123456789012345, 0.12345678901234567890123,
                    6.02e23, 1E+2, -0.0e-7, 2.5E-308, 10, 1.0],
        "text": "caf\\u00e9 \\ud83d\\ude00 e\\u0301 \\/ caf\u{e9} e\u{301}\\t\\u0000"
      },
      "routes": { "suggestions": ["apple/system"] } }
    """

@Test func aRouteEditKeepsEveryOtherByte() throws {
    let library = try temporaryLibrary()
    defer { try? FileManager.default.removeItem(at: library.support) }
    try Data(exactValues.utf8).write(to: library.userConfigURL)
    #expect(try library.loadCatalog().userLayer == .applied)

    try library.saveRoute([ref("apple/system")], for: .ask)
    let saved = try text(library.userConfigURL)
    let prefix = exactValues.prefix { $0 != "}" }   // Everything up to the end of "future".
    #expect(saved.hasPrefix(prefix))
    for literal in ["9007199254740993.5", "123456789012345678901234567890123456789012345", "0.12345678901234567890123",
                    "6.02e23", "1E+2", "-0.0e-7", "2.5E-308", "1.0", "caf\\u00e9 \\ud83d\\ude00 e\\u0301 \\/ "] {
        #expect(saved.contains(literal), "\(literal) was rewritten")
    }
    let catalog = try library.loadCatalog()
    #expect(catalog.userLayer == .applied)
    #expect(catalog.route(for: .ask) == [ref("apple/system")])

    // Resetting the route gives back the owner's file exactly.
    try library.resetRoute(for: .ask)
    #expect(try text(library.userConfigURL) == exactValues)
}

@Test func aSwitchEditKeepsEveryOtherByte() throws {
    let library = try temporaryLibrary()
    defer { try? FileManager.default.removeItem(at: library.support) }
    let written = exactValues.replacingOccurrences(of: #""routes": { "suggestions": ["apple/system"] }"#,
                                                   with: #""features": { "ask": { "allowHomeNetwork": false, "allowCloud": false, "allowOffDeviceInBackground": false, "future": 1e2 } }"#)
    try Data(written.utf8).write(to: library.featureSettingsURL)
    #expect(library.loadFeatureSettings().state == .applied)

    try library.savePolicies([.ask: FeaturePolicy(allowCloud: true), .translate: FeaturePolicy(allowHomeNetwork: true)])
    let saved = try text(library.featureSettingsURL)
    #expect(saved.hasPrefix(written.prefix { $0 != "}" }))
    for literal in ["9007199254740993.5", "123456789012345678901234567890123456789012345", "0.12345678901234567890123",
                    "6.02e23", "1E+2", "-0.0e-7", "2.5E-308", "1.0", #""future": 1e2"#, "caf\\u00e9 \\ud83d\\ude00 e\\u0301 \\/ "] {
        #expect(saved.contains(literal), "\(literal) was rewritten")
    }
    #expect(library.loadPolicies() == [.ask: FeaturePolicy(allowCloud: true), .translate: FeaturePolicy(allowHomeNetwork: true)])
}

@Test(arguments: [
    #"{"schema":1,"tag":"first","tag":"last"}"#,
    #"{"schema":1,"tag":"first","tag":"first"}"#,
    #"{"schema":1,"future":{"é":1,"é":2}}"#,
    "{\"schema\":1,\"future\":{\"\\u00e9\":1,\"e\\u0301\":2}}",
    #"{"schema":1,"future":[{"a":1,"a":2}]}"#,
    #"{"schema":1,"routes":{"suggestions":["apple/system"],"suggestions":["apple/system"]}}"#,
])
func aRouteEditRefusesAFileThatRepeatsAKey(written: String) throws {
    let library = try temporaryLibrary()
    defer { try? FileManager.default.removeItem(at: library.support) }
    try Data(written.utf8).write(to: library.userConfigURL)
    do {
        try library.saveRoute([ref("apple/system")], for: .ask)
        Issue.record("A file that repeats a key was rewritten")
    } catch let error as ConfigError {
        #expect(error.issues.contains { $0.message.contains("appears more than once") })
    }
    #expect(throws: ConfigError.self) { try library.resetRoute(for: .suggestions) }
    #expect(try text(library.userConfigURL) == written)
}

@Test(arguments: [
    #"{"schema":1,"tag":"first","tag":"last","features":{}}"#,
    #"{"schema":1,"features":{"translate":{"allowCloud":true,"allowCloud":false}}}"#,
])
func aSwitchEditRefusesAFileThatRepeatsAKey(written: String) throws {
    let library = try temporaryLibrary()
    defer { try? FileManager.default.removeItem(at: library.support) }
    try Data(written.utf8).write(to: library.featureSettingsURL)
    #expect(throws: ConfigError.self) { try library.savePolicies([.ask: FeaturePolicy(allowCloud: true)]) }
    #expect(try text(library.featureSettingsURL) == written)
}

@Test func aSavedFileLeavesNoTemporaryFilesBehind() throws {
    let library = try temporaryLibrary()
    defer { try? FileManager.default.removeItem(at: library.support) }
    try library.saveRoute([ref("apple/system")], for: .ask)
    try library.savePolicies([.ask: FeaturePolicy(allowCloud: true)])
    try library.saveRoute([ref("apple/system")], for: .suggestions)
    #expect(try FileManager.default.contentsOfDirectory(atPath: library.directory.path).sorted()
            == ["feature-settings.json", "providers.user.json"])
    #expect(try library.loadCatalog().route(for: .suggestions) == [ref("apple/system")])
    #expect(library.loadPolicies() == [.ask: FeaturePolicy(allowCloud: true)])
}

// MARK: Finding 3: an unpriced off-phone model never routes, budget or not

@Test func anUnpricedOffPhoneModelIsRefusedWithoutABudget() async throws {
    var defaults = try #require(try JSONSerialization.jsonObject(with: ShippedConfig.defaultData()) as? [String: Any])
    defaults.removeValue(forKey: "monthlyBudgetUSD")
    let catalog = try ModelCatalog.resolve(defaults: JSONSerialization.data(withJSONObject: defaults),
                                           user: Data(#"{"schema":1,"routes":{"ask":["openai/test","apple/system"]}}"#.utf8),
                                           discovered: ["openai": [ModelEntry(id: "test")]])
    #expect(catalog.userLayer == .applied)
    #expect(catalog.budget(for: try #require(catalog.provider("openai"))) == nil)
    let decision = await router(catalog, state: RoutingState(policies: [.ask: FeaturePolicy(allowCloud: true)], savedCredentials: ["openai"]))
        .decide(RoutingContext(feature: .ask))
    #expect(decision.selected?.ref == ref("apple/system"))
    #expect(decision.skipped == [.init(ref: ref("openai/test"), reason: .priceUnknown)])

    // A priced model still routes with no budget: there is no cap to stop it.
    let unbudgeted = tieredConfig.replacingOccurrences(of: #""monthlyBudgetUSD": 10,"#, with: "")
    let priced = await router(try ModelCatalog.resolve(defaults: Data(unbudgeted.utf8), user: nil),
                              state: RoutingState(policies: [.ask: FeaturePolicy(allowHomeNetwork: true, allowCloud: true)],
                                                  savedCredentials: ["cloud"], monthlySpendUSD: ["cloud": 1000]))
        .decide(RoutingContext(feature: .ask))
    #expect(priced.selected?.ref == ref("cloud/big"))
}
