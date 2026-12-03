import Foundation

/// Files under `Assistant Library`, beside `Transcript Library` (§5.1).
///
/// The folder is eligible for iCloud device backup (owner decision, 2026-12-02) and uses
/// `completeUnlessOpen` protection on iOS. It holds no keys. Phase 1a writes only the owner's
/// config layer and the per-feature switches; chats and suggestions arrive with `assistant.sqlite3`.
public struct AssistantLibrary: Sendable {
    public let directory: URL

    /// `support` is the app's support folder, the parent of `Transcript Library`.
    public init(support: URL) {
        directory = support.appending(path: "Assistant Library", directoryHint: .isDirectory)
    }

    public var userConfigURL: URL { directory.appending(path: "providers.user.json") }
    public var featureSettingsURL: URL { directory.appending(path: "feature-settings.json") }

    public func readUserConfig() throws -> Data? {
        try read(userConfigURL)
    }

    /// The merged catalog. A missing user file is normal. A bad one is reported in `userLayer`.
    public func loadCatalog(defaults: Data? = nil, discovered: DiscoveredModels = [:]) throws -> ModelCatalog {
        let user: Data?
        do {
            user = try readUserConfig()
        } catch {
            let issue = ConfigIssue(severity: .error, layer: "providers.user.json", message: "Could not be read.")
            var catalog = try ModelCatalog.resolve(defaults: defaults ?? ShippedConfig.defaultData(), user: nil,
                                                   discovered: discovered)
            catalog.userLayer = .rejected([issue])
            return catalog
        }
        return try ModelCatalog.resolve(defaults: defaults ?? ShippedConfig.defaultData(), user: user, discovered: discovered)
    }

    /// Sets one feature's route in the owner's file and leaves every other key as written.
    /// Refuses to rewrite a file that does not parse, so a hand edit is never lost.
    public func saveRoute(_ route: [ModelRef], for feature: Feature) throws {
        var object: [String: Any] = ["schema": ModelConfigFile.currentSchema]
        if let existing = try readUserConfig() {
            guard let parsed = try? JSONSerialization.jsonObject(with: existing) as? [String: Any] else {
                throw ConfigError(issues: [.init(severity: .error, layer: "providers.user.json",
                                                 message: "Fix or remove the file before changing routes here.")])
            }
            object = parsed
        }
        var routes = object["routes"] as? [String: Any] ?? [:]
        routes[feature.rawValue] = route.map(\.description)
        object["routes"] = routes
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        try write(data, to: userConfigURL)
    }

    /// Removes the owner's route for a feature so the shipped default applies again.
    public func resetRoute(for feature: Feature) throws {
        guard let existing = try readUserConfig(),
              var object = try? JSONSerialization.jsonObject(with: existing) as? [String: Any] else { return }
        var routes = object["routes"] as? [String: Any] ?? [:]
        routes[feature.rawValue] = nil
        object["routes"] = routes.isEmpty ? nil : routes
        try write(try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
                  to: userConfigURL)
    }

    struct FeatureSettingsFile: Codable {
        var schema = 1
        var features: [String: FeaturePolicy]
    }

    /// Unreadable or unknown settings fall back to on device for every feature.
    public func loadPolicies() -> [Feature: FeaturePolicy] {
        guard let data = try? read(featureSettingsURL),
              let file = try? JSONDecoder().decode(FeatureSettingsFile.self, from: data), file.schema == 1 else { return [:] }
        return Dictionary(uniqueKeysWithValues: file.features.map { (Feature($0.key), $0.value) })
    }

    public func savePolicies(_ policies: [Feature: FeaturePolicy]) throws {
        let file = FeatureSettingsFile(features: Dictionary(uniqueKeysWithValues: policies.map { ($0.key.rawValue, $0.value) }))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try write(try encoder.encode(file), to: featureSettingsURL)
    }

    private func read(_ url: URL) throws -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try Data(contentsOf: url)
    }

    private func write(_ data: Data, to url: URL) throws {
        try prepareDirectory()
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
        #else
        try data.write(to: url, options: [.atomic])
        #endif
    }

    private func prepareDirectory() throws {
        let files = FileManager.default
        #if os(iOS)
        try files.createDirectory(at: directory, withIntermediateDirectories: true,
                                  attributes: [.protectionKey: FileProtectionType.completeUnlessOpen])
        #else
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        #endif
    }
}
