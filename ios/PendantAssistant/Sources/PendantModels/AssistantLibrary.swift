import Foundation

/// Files under `Assistant Library`, beside `Transcript Library` (§5.1).
///
/// The folder is eligible for iCloud device backup (owner decision, 2026-12-02) and uses
/// `completeUnlessOpen` protection on iOS. It holds no keys. Phase 1a writes only the owner's
/// config layer and the per-feature switches; chats and suggestions arrive with `assistant.sqlite3`.
///
/// Every read and write first resolves the support folder and requires `Assistant Library` to be a
/// real folder directly inside it, and each file to be a regular file with one link. Symlinks are
/// never followed, so the files cannot be redirected outside the container.
///
/// Keeper never rewrites a file it could not fully read. A file the catalog rejected, a newer
/// schema, or one that would not survive a rewrite unchanged is kept byte for byte, the write is
/// refused, and the reason is reported for the settings screen.
public struct AssistantLibrary: Sendable {
    public static let folderName = "Assistant Library"
    static let userConfigName = "providers.user.json"
    static let featureSettingsName = "feature-settings.json"
    static let featureSettingsSchema = 1
    /// Both files are small. Anything larger is not read.
    static let maximumFileSize = 1 << 20

    public let support: URL
    public let directory: URL

    /// `support` is the app's support folder, the parent of `Transcript Library`.
    public init(support: URL) {
        self.support = support
        directory = support.appending(path: Self.folderName, directoryHint: .isDirectory)
    }

    public var userConfigURL: URL { directory.appending(path: Self.userConfigName) }
    public var featureSettingsURL: URL { directory.appending(path: Self.featureSettingsName) }

    /// How a settings file was used.
    public enum FileState: Sendable, Equatable {
        case absent
        case applied
        /// The file was not used and will not be rewritten until it is fixed or removed.
        case rejected([ConfigIssue])
    }

    public struct FeatureSettings: Sendable, Equatable {
        public var policies: [Feature: FeaturePolicy]
        public var state: FileState
    }

    public func readUserConfig() throws -> Data? {
        try read(Self.userConfigName)
    }

    /// The merged catalog. A missing user file is normal. A bad or unreadable one is reported in `userLayer`.
    public func loadCatalog(defaults: Data? = nil, discovered: DiscoveredModels = [:]) throws -> ModelCatalog {
        let defaults = try defaults ?? ShippedConfig.defaultData()
        let user: Data?
        do {
            user = try readUserConfig()
        } catch {
            var catalog = try ModelCatalog.resolve(defaults: defaults, user: nil, discovered: discovered)
            catalog.userLayer = .rejected([Self.issue(Self.userConfigName, "Could not be read: \(Self.describe(error))")])
            return catalog
        }
        return try ModelCatalog.resolve(defaults: defaults, user: user, discovered: discovered)
    }

    /// Sets one feature's route in the owner's file and leaves every other key as written.
    /// Refuses, keeping the file byte for byte, when the catalog rejected the file or would reject the result.
    public func saveRoute(_ route: [ModelRef], for feature: Feature, defaults: Data? = nil) throws {
        try updateUserConfig(feature: feature, defaults: defaults, createIfMissing: true) { routes in
            routes[feature.rawValue] = route.map(\.description)
        }
    }

    /// Removes the owner's route for a feature so the shipped default applies again.
    public func resetRoute(for feature: Feature, defaults: Data? = nil) throws {
        try updateUserConfig(feature: feature, defaults: defaults, createIfMissing: false) { routes in
            routes[feature.rawValue] = nil
        }
    }

    private func updateUserConfig(feature: Feature, defaults: Data?, createIfMissing: Bool,
                                  _ change: (inout [String: Any]) -> Void) throws {
        let layer = Self.userConfigName
        let defaults = try defaults ?? ShippedConfig.defaultData()
        let existing = try readUserConfig()
        guard existing != nil || createIfMissing else { return }
        var object: [String: Any] = ["schema": ModelConfigFile.currentSchema]
        var before: ModelConfigFile?
        if let existing {
            if case .rejected(let issues) = try ModelCatalog.resolve(defaults: defaults, user: existing).userLayer {
                throw ConfigError(issues: issues + [Self.issue(layer, "Fix or remove the file before changing routes here.")])
            }
            guard let parsed = try? JSONSerialization.jsonObject(with: existing) as? [String: Any] else {
                throw ConfigError(issues: [Self.issue(layer, "Could not be read as a JSON object.")])
            }
            object = parsed
            before = try ConfigRules.decode(existing, layer: layer)
        }
        // An accepted file has an object or nothing under `routes`.
        var routes = object["routes"] as? [String: Any] ?? [:]
        change(&routes)
        object["routes"] = routes.isEmpty ? nil : routes
        let data = try Self.serialize(object)

        // The new file must be accepted, and must say everything the old one said except this route.
        if case .rejected(let issues) = try ModelCatalog.resolve(defaults: defaults, user: data).userLayer {
            throw ConfigError(issues: issues + [Self.issue(layer, "The change was not saved, so the file still works.")])
        }
        var after = try ConfigRules.decode(data, layer: layer)
        guard after.routes?[feature.rawValue] == (routes[feature.rawValue] as? [String]) else { throw Self.roundTripError(layer) }
        if var before {
            before.routes?[feature.rawValue] = nil
            after.routes?[feature.rawValue] = nil
            if before.routes?.isEmpty == true { before.routes = nil }
            if after.routes?.isEmpty == true { after.routes = nil }
            guard before == after else { throw Self.roundTripError(layer) }
        }
        // The same check on the raw JSON, which also covers keys this build does not know.
        let unchanged: (inout [String: JSONValue]) -> Void = { top in
            Self.remove(keys: [feature.rawValue], under: ["routes"], in: &top)
        }
        guard Self.json(existing ?? Data(#"{"schema":1}"#.utf8), without: unchanged) == Self.json(data, without: unchanged) else {
            throw Self.roundTripError(layer)
        }
        try write(data, named: layer)
    }

    // MARK: Feature switches

    struct FeatureSettingsFile: Codable {
        var schema: Int
        var features: [String: FeaturePolicy]?
    }

    private struct SchemaOnly: Decodable { var schema: Int }

    /// The switches, and whether the file was used. Unreadable or unknown settings fall back to on
    /// device for every feature, and the reason is reported.
    public func loadFeatureSettings() -> FeatureSettings {
        do {
            guard let data = try read(Self.featureSettingsName) else { return FeatureSettings(policies: [:], state: .absent) }
            return FeatureSettings(policies: try Self.decodePolicies(data), state: .applied)
        } catch {
            return FeatureSettings(policies: [:], state: .rejected([Self.issue(Self.featureSettingsName, Self.describe(error))]))
        }
    }

    public func loadPolicies() -> [Feature: FeaturePolicy] {
        loadFeatureSettings().policies
    }

    /// Sets the listed features' switches. Other features and any key this build does not know are
    /// kept as written. A file that was not used is never rewritten.
    public func savePolicies(_ policies: [Feature: FeaturePolicy]) throws {
        let layer = Self.featureSettingsName
        var object: [String: Any] = ["schema": Self.featureSettingsSchema]
        var expected: [Feature: FeaturePolicy] = [:]
        let existing = try read(layer)
        if let existing {
            do {
                expected = try Self.decodePolicies(existing)
            } catch {
                throw ConfigError(issues: [Self.issue(layer, Self.describe(error)),
                                           Self.issue(layer, "Fix or remove the file before changing these switches.")])
            }
            guard let parsed = try? JSONSerialization.jsonObject(with: existing) as? [String: Any] else {
                throw ConfigError(issues: [Self.issue(layer, "Could not be read as a JSON object.")])
            }
            object = parsed
        }
        var features = object["features"] as? [String: Any] ?? [:]
        for (feature, policy) in policies {
            var entry = features[feature.rawValue] as? [String: Any] ?? [:]
            entry["allowHomeNetwork"] = policy.allowHomeNetwork
            entry["allowCloud"] = policy.allowCloud
            entry["allowOffDeviceInBackground"] = policy.allowOffDeviceInBackground
            features[feature.rawValue] = entry
            expected[feature] = policy
        }
        object["features"] = features
        let data = try Self.serialize(object)
        let known = ["allowHomeNetwork", "allowCloud", "allowOffDeviceInBackground"]
        let unchanged: (inout [String: JSONValue]) -> Void = { top in
            for feature in policies.keys { Self.remove(keys: known, under: ["features", feature.rawValue], in: &top) }
        }
        guard (try? Self.decodePolicies(data)) == expected,
              Self.json(existing ?? Data(#"{"schema":1}"#.utf8), without: unchanged) == Self.json(data, without: unchanged) else {
            throw Self.roundTripError(layer)
        }
        try write(data, named: layer)
    }

    static func decodePolicies(_ data: Data) throws -> [Feature: FeaturePolicy] {
        guard (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else {
            throw AssistantLibraryError("Not a JSON object.")
        }
        guard let schema = try? JSONDecoder().decode(SchemaOnly.self, from: data).schema else {
            throw AssistantLibraryError("Has no schema number.")
        }
        guard schema == featureSettingsSchema else {
            throw AssistantLibraryError("Schema \(schema) is not supported. This build reads schema \(featureSettingsSchema).")
        }
        let file: FeatureSettingsFile
        do {
            file = try JSONDecoder().decode(FeatureSettingsFile.self, from: data)
        } catch {
            throw AssistantLibraryError("A feature's switches could not be read.")
        }
        return Dictionary(uniqueKeysWithValues: (file.features ?? [:]).map { (Feature($0.key), $0.value) })
    }

    // MARK: Contained file access

    /// Resolves the support folder and returns `Assistant Library` inside it, after checking that it
    /// is a real folder and not a link. Returns nil when it does not exist and `create` is false.
    private func containedDirectory(create: Bool) throws -> URL? {
        let files = FileManager.default
        if create, !files.fileExists(atPath: support.path) {
            try files.createDirectory(at: support, withIntermediateDirectories: true)
        }
        let container = support.resolvingSymlinksInPath()
        let folder = container.appending(path: Self.folderName, directoryHint: .isDirectory)
        var info = stat()
        if lstat(folder.path, &info) != 0 {
            guard errno == ENOENT else { throw AssistantLibraryError("\(Self.folderName) could not be checked.") }
            guard create else { return nil }
            #if os(iOS)
            try files.createDirectory(at: folder, withIntermediateDirectories: false,
                                      attributes: [.protectionKey: FileProtectionType.completeUnlessOpen])
            #else
            try files.createDirectory(at: folder, withIntermediateDirectories: false)
            #endif
            guard lstat(folder.path, &info) == 0 else { throw AssistantLibraryError("\(Self.folderName) could not be checked.") }
        }
        guard info.st_mode & S_IFMT == S_IFDIR else {
            throw AssistantLibraryError("\(Self.folderName) is not a folder inside Keeper's support folder.")
        }
        return folder
    }

    /// Reads a file without following links: the folder was checked above, the file is opened with
    /// `O_NOFOLLOW`, and the open file must be a regular file with one link.
    private func read(_ name: String) throws -> Data? {
        guard let folder = try containedDirectory(create: false) else { return nil }
        let descriptor = open(folder.appending(path: name).path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw AssistantLibraryError(errno == ELOOP ? "\(name) is a link, not a file." : "\(name) could not be opened.")
        }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw AssistantLibraryError("\(name) could not be checked.") }
        try Self.requireOrdinaryFile(info, name: name)
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        let data = try handle.readToEnd() ?? Data()
        guard data.count <= Self.maximumFileSize else { throw AssistantLibraryError("\(name) is too large.") }
        return data
    }

    private func write(_ data: Data, named name: String) throws {
        guard let folder = try containedDirectory(create: true) else { return }
        let url = folder.appending(path: name)
        var info = stat()
        if lstat(url.path, &info) == 0 {
            try Self.requireOrdinaryFile(info, name: name)
        } else if errno != ENOENT {
            throw AssistantLibraryError("\(name) could not be checked.")
        }
        // The atomic write replaces the name in this folder; it never writes through a link.
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
        #else
        try data.write(to: url, options: [.atomic])
        #endif
    }

    private static func requireOrdinaryFile(_ info: stat, name: String) throws {
        guard info.st_mode & S_IFMT == S_IFREG else { throw AssistantLibraryError("\(name) is not a regular file.") }
        guard info.st_nlink == 1 else { throw AssistantLibraryError("\(name) has other links, so it may live outside this folder.") }
        guard info.st_size <= maximumFileSize else { throw AssistantLibraryError("\(name) is too large.") }
    }

    // MARK: Helpers

    private static func serialize(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    /// The file as JSON values with the edited part taken out, to compare a file before and after a
    /// write: everything else must read back the same.
    private static func json(_ data: Data, without edit: (inout [String: JSONValue]) -> Void) -> JSONValue? {
        guard case .object(var top) = try? JSONDecoder().decode(JSONValue.self, from: data) else { return nil }
        edit(&top)
        return .object(top)
    }

    /// Removes `keys` from the object at `path`, then drops objects that the removal left empty.
    private static func remove(keys: [String], under path: [String], in object: inout [String: JSONValue]) {
        guard let first = path.first else {
            for key in keys { object[key] = nil }
            return
        }
        guard case .object(var child)? = object[first] else { return }
        remove(keys: keys, under: Array(path.dropFirst()), in: &child)
        object[first] = child.isEmpty ? nil : .object(child)
    }

    private static func roundTripError(_ layer: String) -> ConfigError {
        ConfigError(issues: [issue(layer, "Keeper could not rewrite the file without changing other settings, so it was left as is.")])
    }

    private static func issue(_ layer: String, _ message: String) -> ConfigIssue {
        ConfigIssue(severity: .error, layer: layer, message: message)
    }

    /// A sentence for the settings screen saying why a file was not read or written.
    public static func describe(_ error: Error) -> String {
        switch error {
        case let error as AssistantLibraryError: error.message
        case let error as ConfigError: error.issues.map(\.message).joined(separator: " ")
        default: "The file could not be read."
        }
    }
}

/// A file under `Assistant Library` that Keeper will not read or write, and why.
public struct AssistantLibraryError: Error, Sendable, Equatable, CustomStringConvertible {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}
