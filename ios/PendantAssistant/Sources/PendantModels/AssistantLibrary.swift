import Foundation

/// Files under `Assistant Library`, beside `Transcript Library` (§5.1).
///
/// The folder is eligible for iCloud device backup (owner decision, 2026-12-02) and uses
/// `completeUnlessOpen` protection on iOS. It holds no keys. Phase 1a writes only the owner's
/// config layer and the per-feature switches; chats and suggestions arrive with `assistant.sqlite3`.
///
/// Every read and write first resolves the support folder and opens `Assistant Library` directly
/// inside it without following links. Files are then opened, checked and atomically replaced
/// relative to that folder's descriptor, and each must be a regular file with one link. Symlinks are
/// never followed, so the files cannot be redirected outside the container. The support folder's own
/// path is resolved by name; it is the app's container, which only Keeper can change.
///
/// Keeper never rewrites a file it could not fully read. Edits splice the new value into the file
/// and keep every other byte. A file the catalog rejected, a newer schema, a file that repeats a
/// key, or an edit whose result loading would reject is kept byte for byte, the write is refused,
/// and the reason is reported for the settings screen.
public struct AssistantLibrary: Sendable {
    public static let folderName = "Assistant Library"
    static let userConfigName = "providers.user.json"
    static let featureSettingsName = "feature-settings.json"
    static let featureSettingsSchema = 1
    /// Both files are small. Anything larger is not read.
    static let maximumFileSize = 1 << 20

    public let support: URL
    public let directory: URL
    /// Advanced synchronously at every write of the Private marks, before and after the file is
    /// replaced (`PrivacyEpoch`). Keeper passes `PrivacyEpoch.shared`; each library made without one has
    /// its own.
    public let privacyEpoch: PrivacyEpoch

    /// `support` is the app's support folder, the parent of `Transcript Library`.
    public init(support: URL, privacyEpoch: PrivacyEpoch = PrivacyEpoch()) {
        self.support = support
        self.privacyEpoch = privacyEpoch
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

    /// The merged catalog: the shipped defaults, the owner's file and the saved live model lists
    /// (`loadDiscoveredModels`). A missing user file is normal. A bad or unreadable one is reported in
    /// `userLayer`.
    ///
    /// The catalog and every provider in it are bound to the settings revision read before any of
    /// those files (`ModelCatalog.bound(to:)`, `ProviderSpec.catalogRevision`). Every write to the
    /// owner's file or the live lists bumps the revision after the file is replaced, so a catalog read
    /// across a change is stamped with the revision before it and is stale from the start. The lists
    /// are read here, never passed in, so no list read before the revision can be stamped as current.
    /// The outbound gate refuses a request through a provider whose revision is no longer current.
    public func loadCatalog(defaults: Data? = nil) throws -> ModelCatalog {
        // Read first: a change while the files are read leaves the catalog stale, never current.
        let revision = settingsRevision
        let defaults = try defaults ?? ShippedConfig.defaultData()
        let discovered = loadDiscoveredModels()
        let user: Data?
        do {
            user = try readUserConfig()
        } catch {
            var catalog = try ModelCatalog.resolve(defaults: defaults, user: nil, discovered: discovered)
            catalog.userLayer = .rejected([Self.issue(Self.userConfigName, "Could not be read: \(Self.describe(error))")])
            // Without the owner's layer the defaults may include a provider the owner turned off, so this
            // catalog is for display only until a read succeeds.
            return catalog.boundForDisplayOnly(readUnder: revision)
        }
        // A repeated key loads as whichever value the decoder keeps, so such a file is not used at all.
        if let user, let problem = Self.loadProblem(user) {
            var catalog = try ModelCatalog.resolve(defaults: defaults, user: nil, discovered: discovered)
            catalog.userLayer = .rejected([Self.issue(Self.userConfigName, "Not used: \(problem)")])
            return catalog.boundForDisplayOnly(readUnder: revision)
        }
        let catalog = try ModelCatalog.resolve(defaults: defaults, user: user, discovered: discovered)
        // A rejected owner layer leaves the shipped defaults in its place, which may include a provider the
        // owner turned off: display only, like a layer that could not be read.
        if case .rejected = catalog.userLayer { return catalog.boundForDisplayOnly(readUnder: revision) }
        return catalog.bound(to: revision)
    }

    /// Sets one feature's route in the owner's file and leaves every other byte as written.
    /// Refuses, keeping the file byte for byte, when the catalog rejected the file or would reject the result.
    public func saveRoute(_ route: [ModelRef], for feature: Feature, defaults: Data? = nil) throws {
        let value = Self.jsonText(route.map(\.description))
        try updateUserConfig(feature: feature, route: route.map(\.description), defaults: defaults, createIfMissing: true) { source in
            try source.setting(["routes", feature.rawValue], to: value)
        }
    }

    /// Removes the owner's route for a feature so the shipped default applies again.
    public func resetRoute(for feature: Feature, defaults: Data? = nil) throws {
        try updateUserConfig(feature: feature, route: nil, defaults: defaults, createIfMissing: false) { source in
            try source.removing(["routes", feature.rawValue])
        }
    }

    /// Edits the owner's file in place: only the bytes of `routes[feature]` change. The result must
    /// pass the same checks as loading, and every other value must compare exactly as before.
    private func updateUserConfig(feature: Feature, route: [String]?, defaults: Data?, createIfMissing: Bool,
                                  _ change: (JSONSource) throws -> Data?) throws {
        Self.editLock.lock()
        defer { Self.editLock.unlock() }
        let layer = Self.userConfigName
        let defaults = try defaults ?? ShippedConfig.defaultData()
        let existing = try readUserConfig()
        guard existing != nil || createIfMissing else { return }
        var before: ModelConfigFile?
        if let existing {
            if case .rejected(let issues) = try ModelCatalog.resolve(defaults: defaults, user: existing).userLayer {
                throw ConfigError(issues: issues + [Self.issue(layer, "Fix or remove the file before changing routes here.")])
            }
            before = try ConfigRules.decode(existing, layer: layer)
        }
        let original = existing ?? Self.emptyFile
        let source = try Self.editableSource(original, layer: layer, action: "changing routes here")
        // An accepted file has an object or nothing under `routes`.
        guard let data = try Self.edit(source, layer: layer, change) else { return }

        // The new file must load exactly as `loadCatalog` would load it.
        try Self.requireLoadable(data, layer: layer)
        if case .rejected(let issues) = try ModelCatalog.resolve(defaults: defaults, user: data).userLayer {
            throw ConfigError(issues: issues + [Self.issue(layer, "The change was not saved, so the file still works.")])
        }
        // It must say everything the old one said except this route, as this build reads it...
        var after = try ConfigRules.decode(data, layer: layer)
        guard after.routes?[feature.rawValue] == route else { throw Self.roundTripError(layer) }
        if var before {
            before.routes?[feature.rawValue] = nil
            after.routes?[feature.rawValue] = nil
            if before.routes?.isEmpty == true { before.routes = nil }
            if after.routes?.isEmpty == true { after.routes = nil }
            guard before == after else { throw Self.roundTripError(layer) }
        }
        // ...and exactly, in the raw JSON, which also covers keys this build does not know.
        let unchanged: (inout [String: JSONSource.Exact]) -> Void = { top in
            Self.remove(keys: [feature.rawValue], under: ["routes"], in: &top)
        }
        guard Self.exact(source, without: unchanged) == Self.exact(try? JSONSource(data), without: unchanged) else {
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
    /// kept byte for byte. A file that was not used is never rewritten.
    public func savePolicies(_ policies: [Feature: FeaturePolicy]) throws {
        Self.editLock.lock()
        defer { Self.editLock.unlock() }
        let layer = Self.featureSettingsName
        var expected: [Feature: FeaturePolicy] = [:]
        let existing = try read(layer)
        if let existing {
            do {
                expected = try Self.decodePolicies(existing)
            } catch {
                throw ConfigError(issues: [Self.issue(layer, Self.describe(error)),
                                           Self.issue(layer, "Fix or remove the file before changing these switches.")])
            }
        }
        let original = existing ?? Self.emptyFile
        let source = try Self.editableSource(original, layer: layer, action: "changing these switches")
        let known = ["allowHomeNetwork", "allowCloud", "allowOffDeviceInBackground"]
        var data = original
        for (feature, policy) in policies.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            let values = [policy.allowHomeNetwork, policy.allowCloud, policy.allowOffDeviceInBackground]
            for (key, value) in zip(known, values) {
                let step = try JSONSource(data)
                data = try Self.edit(step, layer: layer) { try $0.setting(["features", feature.rawValue, key], to: value ? "true" : "false") }!
            }
            expected[feature] = policy
        }
        guard data != original else { return }

        // The new file must load exactly as `loadFeatureSettings` would load it.
        try Self.requireLoadable(data, layer: layer)
        let unchanged: (inout [String: JSONSource.Exact]) -> Void = { top in
            for feature in policies.keys { Self.remove(keys: known, under: ["features", feature.rawValue], in: &top) }
        }
        guard (try? Self.decodePolicies(data)) == expected,
              Self.exact(source, without: unchanged) == Self.exact(try? JSONSource(data), without: unchanged) else {
            throw Self.roundTripError(layer)
        }
        try write(data, named: layer)
    }

    static func decodePolicies(_ data: Data) throws -> [Feature: FeaturePolicy] {
        // No repeated key: a switch written twice must not load as whichever value wins.
        if let problem = loadProblem(data) { throw AssistantLibraryError(problem) }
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

    /// Why bytes are not a strict JSON object Keeper can read exactly, or nil when they are.
    static func strictProblem(_ data: Data) -> String? {
        let source: JSONSource
        do { source = try JSONSource(data) } catch let error as JSONSource.ParseError {
            return "It is not strict JSON or repeats a key: \(error.message)"
        } catch { return "It is not strict JSON." }
        guard case .object = source.root.value else { return "Not a JSON object." }
        return nil
    }

    /// Why a settings file cannot be used, or nil when it can. The decoder reads any JSON encoding and
    /// depth, and the loaders report anything it cannot read. This adds the one check the decoder lacks:
    /// an object that names the same key twice, which it would silently collapse to one value. Keys
    /// compare by Unicode scalar after escapes are decoded, as the decoder compares them, so a
    /// precomposed letter and the same letter followed by a combining mark are different keys. Editing
    /// is stricter (`JSONSource`); a file Keeper loads but cannot edit is used and left as written.
    static func loadProblem(_ data: Data) -> String? {
        guard let text = decodedText(data) else { return "Its text encoding could not be read to check for repeated keys." }
        if let key = repeatedKey(in: text) { return "The key \"\(key)\" appears more than once in one object." }
        if hasRawControlCharacter(in: text) { return "A string holds a control character JSON allows only escaped." }
        return nil
    }

    /// Why a file this release adds cannot be read, or nil when it can (`SafeJSON`): UTF-8 only, then a
    /// strict scan of every string's escapes, control characters and repeated keys.
    static func strictLoadProblem(_ data: Data) -> String? { SafeJSON.problem(data) }

    /// The bytes `SafeJSON` checked, for the decoder, or the reason as an `AssistantLibraryError`.
    static func checkedBytes(_ data: Data) throws -> Data {
        do { return try SafeJSON.checked(data) } catch let refusal as SafeJSON.Refusal { throw AssistantLibraryError(refusal.reason) }
    }

    /// Why the strings in JSON text are not exactly what JSON allows, or nil when they are. One pass over
    /// the whole file that tracks whether it is inside a string, so keys and values are both checked and
    /// nothing outside a string is mistaken for one. Inside a string only `\"`, `\\`, `\/`, `\b`, `\f`,
    /// `\n`, `\r`, `\t` and `\u` with four hex digits are allowed. A `\u` escape for a high surrogate must
    /// be followed at once by one for a low surrogate, and a low surrogate never stands alone. A string,
    /// or an escape, still open at the end of the file is refused too.
    static func stringEscapeProblem(in text: String) -> String? {
        let scalars = Array(text.unicodeScalars)
        func hex(at index: Int) -> UInt32? {
            guard index + 4 <= scalars.count else { return nil }
            var value: UInt32 = 0
            for scalar in scalars[index..<index + 4] {
                guard let digit = Character(scalar).hexDigitValue, scalar.isASCII else { return nil }
                value = value * 16 + UInt32(digit)
            }
            return value
        }
        var inString = false
        var i = 0
        while i < scalars.count {
            let scalar = scalars[i]
            if !inString {
                if scalar == "\"" { inString = true }
                i += 1
                continue
            }
            switch scalar {
            case "\"":
                inString = false
                i += 1
            case "\\":
                guard i + 1 < scalars.count else { return "A string ends inside an escape." }
                switch scalars[i + 1] {
                case "\"", "\\", "/", "b", "f", "n", "r", "t":
                    i += 2
                case "u":
                    guard let unit = hex(at: i + 2) else { return "A string holds a \\u escape without four hex digits." }
                    if (0xDC00...0xDFFF).contains(unit) { return "A string holds a low surrogate on its own." }
                    if (0xD800...0xDBFF).contains(unit) {
                        guard i + 7 < scalars.count, scalars[i + 6] == "\\", scalars[i + 7] == "u",
                              let low = hex(at: i + 8), (0xDC00...0xDFFF).contains(low) else {
                            return "A string holds a high surrogate without its low surrogate."
                        }
                        i += 12
                    } else {
                        i += 6
                    }
                default:
                    return "A string holds an escape JSON does not allow."
                }
            default:
                i += 1
            }
        }
        return inString ? "A string is not closed." : nil
    }

    /// Whether a string holds a scalar below U+0020 that is not escaped, which JSON forbids. Checked
    /// before decoding, so such a file is refused the same way on every platform: for the Private
    /// marks that means every recording is treated as Private, never a trap.
    static func hasRawControlCharacter(in text: String) -> Bool {
        var inString = false, escaped = false
        for scalar in text.unicodeScalars {
            if !inString {
                if scalar == "\"" { inString = true }
            } else if escaped {
                escaped = false
            } else if scalar == "\\" {
                escaped = true
            } else if scalar == "\"" {
                inString = false
            } else if scalar.value < 0x20 {
                return true
            }
        }
        return false
    }

    /// The text of JSON bytes in the encodings JSON allows. A byte-order mark decides first. Without
    /// one, JSON text starts with two ASCII characters, so the pattern of zero bytes in the first four
    /// shows UTF-32 or UTF-16 and their byte order, and only then is the text read as UTF-8. Reading
    /// UTF-8 first would accept UTF-16 text as UTF-8 with zero characters and misread its keys.
    static func decodedText(_ data: Data) -> String? {
        let b = [UInt8](data)
        func has(_ prefix: [UInt8]) -> Bool { b.starts(with: prefix) }
        func text(_ bytes: ArraySlice<UInt8>, _ encoding: String.Encoding) -> String? {
            String(data: Data(bytes), encoding: encoding)
        }
        if has([0x00, 0x00, 0xFE, 0xFF]) { return text(b.dropFirst(4), .utf32BigEndian) }
        if has([0xFF, 0xFE, 0x00, 0x00]) { return text(b.dropFirst(4), .utf32LittleEndian) }
        if has([0xFE, 0xFF]) { return text(b.dropFirst(2), .utf16BigEndian) }
        if has([0xFF, 0xFE]) { return text(b.dropFirst(2), .utf16LittleEndian) }
        if has([0xEF, 0xBB, 0xBF]) { return text(b.dropFirst(3), .utf8) }
        if b.count >= 4 {
            switch (b[0], b[1], b[2], b[3]) {
            case (0, 0, 0, let x) where x != 0: return text(b[...], .utf32BigEndian)
            case (let x, 0, 0, 0) where x != 0: return text(b[...], .utf32LittleEndian)
            case (0, let x, 0, let y) where x != 0 && y != 0: return text(b[...], .utf16BigEndian)
            case (let x, 0, let y, 0) where x != 0 && y != 0: return text(b[...], .utf16LittleEndian)
            default: break
            }
        } else if b.count >= 2 {
            if b[0] == 0, b[1] != 0 { return text(b[...], .utf16BigEndian) }
            if b[0] != 0, b[1] == 0 { return text(b[...], .utf16LittleEndian) }
        }
        return text(b[...], .utf8)
    }

    /// The first key named twice in one object, in text the decoder already accepted. Iterative, so
    /// nesting depth is not limited.
    static func repeatedKey(in text: String) -> String? {
        let scalars = Array(text.unicodeScalars)
        var containers: [(isObject: Bool, keys: Set<[UInt32]>, expectKey: Bool)] = []
        var i = 0
        while i < scalars.count {
            switch scalars[i] {
            case "{": containers.append((true, [], true))
            case "[": containers.append((false, [], false))
            case "}", "]": _ = containers.popLast()
            case ",": if containers.last?.isObject == true { containers[containers.count - 1].expectKey = true }
            case "\"":
                let (value, end) = decodedString(scalars, from: i + 1)
                i = end
                if containers.last?.isObject == true, containers[containers.count - 1].expectKey {
                    containers[containers.count - 1].expectKey = false
                    guard containers[containers.count - 1].keys.insert(value).inserted else {
                        return String(String.UnicodeScalarView(value.compactMap(Unicode.Scalar.init)))
                    }
                }
            default: break
            }
            i += 1
        }
        return nil
    }

    /// A string's code points after escapes, and the index of its closing quote. Surrogate pairs combine;
    /// a lone surrogate keeps its own value, so it still compares exactly.
    private static func decodedString(_ s: [Unicode.Scalar], from start: Int) -> ([UInt32], Int) {
        var out: [UInt32] = []
        var i = start
        func hex(_ at: Int) -> UInt32? {
            guard at + 4 <= s.count else { return nil }
            return UInt32(String(String.UnicodeScalarView(s[at..<at + 4])), radix: 16)
        }
        while i < s.count, s[i] != "\"" {
            guard s[i] == "\\", i + 1 < s.count else { out.append(s[i].value); i += 1; continue }
            let c = s[i + 1]
            switch c {
            case "b": out.append(0x08); i += 2
            case "f": out.append(0x0C); i += 2
            case "n": out.append(0x0A); i += 2
            case "r": out.append(0x0D); i += 2
            case "t": out.append(0x09); i += 2
            case "u":
                guard let high = hex(i + 2) else { out.append(c.value); i += 2; continue }
                i += 6
                if (0xD800...0xDBFF).contains(high), i + 1 < s.count, s[i] == "\\", s[i + 1] == "u",
                   let low = hex(i + 2), (0xDC00...0xDFFF).contains(low) {
                    out.append(0x10000 + ((high - 0xD800) << 10) + (low - 0xDC00)); i += 6
                } else {
                    out.append(high)
                }
            default: out.append(c.value); i += 2
            }
        }
        return (out, i)
    }

    /// Edits read a file, change it and replace it. Two edits at once could each start from the same
    /// file and one would be lost, so every edit in this process runs alone.
    private static let editLock = NSLock()
    /// The marks and the AI notes are files of their own, so each has its own lock: writing a mark never
    /// waits behind an AI-notes write of up to 8 MB, nor behind a settings edit.
    private static let marksLock = NSLock()
    private static let notesLock = NSLock()

    // MARK: Policy revision

    /// The files the outbound gate's decisions depend on: the switches, and the owner's config and
    /// the discovered model lists that make up the model list. The usage ledger and activity log are
    /// not among them, so recording a request never invalidates its own decision.
    /// The Private marks are among them (phase 2b): a mark change invalidates every decision made before it.
    /// So is "Let Shortcuts get transcripts without asking", which decides whether transcript text leaves
    /// through Shortcuts without the owner's confirmation.
    static let policyFileNames: Set<String> = [featureSettingsName, userConfigName, discoveredModelsName, privateMarksName,
                                               shortcutSettingsName]

    /// A counter that changes after every write to a file the outbound gate's decisions depend on
    /// (`policyFileNames`), for `OutboundGate.revision`. It is per folder and per process, read without
    /// touching the disk, so the gate can check it on the main actor at the last step before a request
    /// starts. Only Keeper writes these files: on iOS no other process can reach the app's container.
    /// A write bumps it after the file is replaced, so a reader that sees the new value reads the new file.
    public var settingsRevision: UInt64 { Self.revisions.value(for: directory) }

    private static let revisions = Revisions()

    private final class Revisions: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String: UInt64] = [:]

        func value(for directory: URL) -> UInt64 {
            lock.lock()
            defer { lock.unlock() }
            return values[directory.standardizedFileURL.path, default: 0]
        }

        func bump(_ directory: URL) {
            lock.lock()
            defer { lock.unlock() }
            values[directory.standardizedFileURL.path, default: 0] &+= 1
        }
    }

    // MARK: Contained file access

    /// Opens `Assistant Library` inside the resolved support folder without following a link, and
    /// returns its descriptor. Every file is then opened, checked and replaced relative to that
    /// descriptor, so swapping the folder or a file for a link after the check redirects nothing.
    /// Returns nil when the folder does not exist and `create` is false.
    private func openDirectory(create: Bool) throws -> Int32? {
        let files = FileManager.default
        if create, !files.fileExists(atPath: support.path) {
            try files.createDirectory(at: support, withIntermediateDirectories: true)
        }
        let container = support.resolvingSymlinksInPath()
        let parent = open(container.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard parent >= 0 else {
            if errno == ENOENT, !create { return nil }
            throw AssistantLibraryError("Keeper's support folder could not be opened.")
        }
        defer { close(parent) }
        var folder = openat(parent, Self.folderName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if folder < 0, errno == ENOENT {
            guard create else { return nil }
            // Created by path for its protection class, then opened through the parent's descriptor
            // without following links. If anything replaced it in between, the open fails.
            do {
                #if os(iOS)
                try files.createDirectory(at: container.appending(path: Self.folderName, directoryHint: .isDirectory),
                                          withIntermediateDirectories: false,
                                          attributes: [.protectionKey: FileProtectionType.completeUnlessOpen])
                #else
                try files.createDirectory(at: container.appending(path: Self.folderName, directoryHint: .isDirectory),
                                          withIntermediateDirectories: false)
                #endif
            } catch CocoaError.fileWriteFileExists {}
            folder = openat(parent, Self.folderName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard folder >= 0 else {
            if errno == ELOOP || errno == ENOTDIR {
                throw AssistantLibraryError("\(Self.folderName) is not a folder inside Keeper's support folder.")
            }
            throw AssistantLibraryError("\(Self.folderName) could not be checked.")
        }
        return folder
    }

    /// Reads a file without following links: the file is opened relative to the folder's
    /// descriptor with `O_NOFOLLOW`, and the open file must be a regular file with one link.
    private func read(_ name: String) throws -> Data? {
        guard let folder = try openDirectory(create: false) else { return nil }
        defer { close(folder) }
        let descriptor = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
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
        try Self.requireSize(data, name: name)
        return data
    }

    /// Writes a temporary file in the folder and renames it over `name`, both relative to the
    /// folder's descriptor. The rename replaces the name in this folder; it never writes through a link.
    private func write(_ data: Data, named name: String) throws {
        // After the file is replaced, or after a failed attempt, which may have replaced it.
        defer { if Self.policyFileNames.contains(name) { Self.revisions.bump(directory) } }
        guard let folder = try openDirectory(create: true) else { return }
        defer { close(folder) }
        var info = stat()
        if fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
            try Self.requireOrdinaryFile(info, name: name)
        } else if errno != ENOENT {
            throw AssistantLibraryError("\(name) could not be checked.")
        }
        let temporary = ".\(name).\(UUID().uuidString).tmp"
        let descriptor = openat(folder, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw AssistantLibraryError("\(name) could not be written.") }
        var renamed = false
        defer { if !renamed { unlinkat(folder, temporary, 0) } }
        do {
            defer { close(descriptor) }
            #if os(iOS)
            // Class B, the same as `completeUnlessOpen`.
            guard fcntl(descriptor, F_SETPROTECTIONCLASS, 2) != -1 else {
                throw AssistantLibraryError("\(name) could not be protected, so it was not written.")
            }
            #endif
            try FileHandle(fileDescriptor: descriptor, closeOnDealloc: false).write(contentsOf: data)
            guard fsync(descriptor) == 0 else { throw AssistantLibraryError("\(name) could not be written.") }
        }
        guard renameat(folder, temporary, folder, name) == 0 else { throw AssistantLibraryError("\(name) could not be written.") }
        renamed = true
    }

    private static func requireOrdinaryFile(_ info: stat, name: String) throws {
        guard info.st_mode & S_IFMT == S_IFREG else { throw AssistantLibraryError("\(name) is not a regular file.") }
        guard info.st_nlink == 1 else { throw AssistantLibraryError("\(name) has other links, so it may live outside this folder.") }
        guard info.st_size <= sizeLimit(name) else { throw AssistantLibraryError("\(name) is too large.") }
    }

    private static func requireSize(_ data: Data, name: String) throws {
        guard data.count <= sizeLimit(name) else { throw AssistantLibraryError("\(name) is too large.") }
    }

    /// Every file is at most 1 MB except the AI notes, which grow with each saved result.
    static func sizeLimit(_ name: String) -> Int {
        name == aiNotesName ? maximumAINotesSize : maximumFileSize
    }

    // MARK: Helpers

    /// What a missing file starts from.
    private static let emptyFile = Data("{\n  \"schema\" : 1\n}\n".utf8)

    /// The file as an editable source. A file Keeper cannot represent exactly, such as one that
    /// repeats a key, is refused before anything is written.
    private static func editableSource(_ data: Data, layer: String, action: String) throws -> JSONSource {
        let source: JSONSource
        do {
            source = try JSONSource(data)
        } catch let error as JSONSource.ParseError {
            throw ConfigError(issues: [issue(layer, "Keeper cannot edit this file without risking other settings: \(error.message)"),
                                       issue(layer, "Fix the file by hand before \(action).")])
        }
        guard case .object = source.root.value else {
            throw ConfigError(issues: [issue(layer, "Could not be read as a JSON object.")])
        }
        return source
    }

    private static func edit(_ source: JSONSource, layer: String, _ change: (JSONSource) throws -> Data?) throws -> Data? {
        do {
            return try change(source)
        } catch let error as JSONSource.ParseError {
            throw ConfigError(issues: [issue(layer, "Keeper could not change the file: \(error.message)")])
        }
    }

    /// The checks loading applies to a file's bytes, for a file about to be written. Loading would
    /// discard a file over the size limit, so such a change is refused instead of saved.
    private static func requireLoadable(_ data: Data, layer: String) throws {
        do {
            try requireSize(data, name: layer)
        } catch {
            throw ConfigError(issues: [issue(layer, "The change would make the file larger than Keeper reads (\(maximumFileSize / 1024) KB), so it was not saved.")])
        }
    }

    /// Compact JSON for a value Keeper writes, with slashes left as they are.
    private static func jsonText(_ strings: [String]) -> String {
        "[" + strings.map(JSONSource.quoted).joined(separator: ", ") + "]"
    }

    /// The file as exact values with the edited part taken out, to compare a file before and after a
    /// write: everything else must read back identically, number literals included.
    private static func exact(_ source: JSONSource?, without edit: (inout [String: JSONSource.Exact]) -> Void) -> JSONSource.Exact? {
        guard case .object(var top)? = source?.exact else { return nil }
        edit(&top)
        return .object(top)
    }

    /// Removes `keys` from the object at `path`, then drops objects that the removal left empty.
    private static func remove(keys: [String], under path: [String], in object: inout [String: JSONSource.Exact]) {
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

// MARK: - Usage ledger, activity log and live model lists (phase 1b)

extension AssistantLibrary: UsageStorage {
    static let discoveredModelsName = "discovered-models.json"
    /// The only other files the ledger, activity log and discovery may write. None holds a key or text.
    static let storeNames: Set<String> = [UsageLedger.fileName, ActivityLog.fileName, discoveredModelsName]

    public func load(_ name: String) throws -> Data? {
        guard Self.storeNames.contains(name) else { throw AssistantLibraryError("\(name) is not a file Keeper keeps here.") }
        return try read(name)
    }

    public func save(_ data: Data, name: String) throws {
        guard Self.storeNames.contains(name) else { throw AssistantLibraryError("\(name) is not a file Keeper keeps here.") }
        try Self.requireSize(data, name: name)
        try write(data, named: name)
    }

    /// The last live model lists fetched from AI settings. A cache: a missing or bad file is an empty list.
    public func loadDiscoveredModels() -> DiscoveredModels {
        guard let data = try? load(Self.discoveredModelsName),
              let lists = try? JSONDecoder().decode(DiscoveredModels.self, from: data) else { return [:] }
        return lists
    }

    public func saveDiscoveredModels(_ lists: DiscoveredModels) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try save(try encoder.encode(lists), name: Self.discoveredModelsName)
    }
}

// MARK: - Private marks and AI notes (phase 2b)

extension AssistantLibrary {
    static let privateMarksName = "private-marks.json"
    static let aiNotesName = "ai-notes.json"
    /// About 400 notes of the longest kind, and thousands of typical ones.
    static let maximumAINotesSize = 8 << 20

    /// The owner's Private marks. A missing file means nothing is marked. A file that cannot be read,
    /// repeats a key, has another schema or holds a day, zone or recording the write API would refuse
    /// throws; callers then treat every recording as Private, and the file is never rewritten until it
    /// is fixed or removed.
    public func loadPrivateMarks() throws -> PrivateMarkSet {
        guard let data = try read(Self.privateMarksName) else { return PrivateMarkSet() }
        return try Self.decodeMarks(data)
    }

    /// Marks or unmarks a day (`yyyy-MM-dd`) as it is listed. `shown` is the absolute interval the
    /// day's passages were grouped by on the screen the owner used, and `timeZone` the zone it was
    /// listed in, kept for display. The mark covers exactly `shown`, wherever the iPhone is later.
    /// Marking a day already marked with another interval adds this one; unmarking removes only the
    /// listing's own marks by exact identity (`PrivateMarkSet.owns`), and keeps marks made as listed in
    /// another zone, even ones that cover these hours. Bumps `settingsRevision` once the file is replaced.
    public func setPrivate(_ isPrivate: Bool, day: String, shown: DateInterval, timeZone: String) throws {
        guard PrivateMarkSet.isDay(day) else { throw AssistantLibraryError("\(day) is not a day Keeper can mark.") }
        guard PrivateMarkSet.isTimeZoneID(timeZone) else { throw AssistantLibraryError("This iPhone's time zone cannot be recorded with the mark.") }
        let mark = PrivateDayMark(day: day, timeZone: timeZone, shown: shown)
        guard mark.shown != nil else { throw AssistantLibraryError("\(day) cannot be marked with the hours it was listed with.") }
        try updateMarks { marks in
            if isPrivate {
                marks.dayMarks.insert(mark)
            } else {
                marks.unmarkDay(day, shown: shown, timeZone: timeZone)
            }
        }
    }

    /// Marks or unmarks a day as it is listed in `timeZone`.
    public func setPrivate(_ isPrivate: Bool, day: String, timeZone: TimeZone) throws {
        guard let shown = PrivateDayMark.interval(of: day, in: timeZone) else {
            throw AssistantLibraryError("\(day) is not a day Keeper can mark.")
        }
        try setPrivate(isPrivate, day: day, shown: shown, timeZone: timeZone.identifier)
    }

    /// Unmarks a day with every interval it was marked with.
    public func unmarkDay(_ day: String) throws {
        guard PrivateMarkSet.isDay(day) else { throw AssistantLibraryError("\(day) is not a day Keeper can mark.") }
        try updateMarks { marks in marks.dayMarks = marks.dayMarks.filter { $0.day != day } }
    }

    /// Marks or unmarks a recording's audio: `range` is the recording the owner toggled, as Keeper groups
    /// recordings now, from its first position to its last (`RecordingRange`). Marking adds it;
    /// unmarking removes exactly it from every mark, so a mark that also covers other audio keeps it
    /// (pages 10 to 20 become 10 to 15 when 16 to 20 is unmarked, and a page shared with a neighbour
    /// split mid-page keeps the neighbour's packets). Nothing else is removed: an older mark left running
    /// to the end of its session keeps the part after the recording, whatever the list showed, so a
    /// later recording stays Private until the owner turns it off itself (`PrivateMarkSet.unmark`).
    /// One atomic replace of the file; bumps `settingsRevision` once it is replaced.
    public func setPrivate(_ isPrivate: Bool, range: RecordingRange) throws {
        guard range.isValid else { throw AssistantLibraryError("That recording cannot be marked.") }
        try updateMarks { marks in
            if isPrivate { marks.mark(range) } else { marks.unmark(range) }
        }
    }

    /// Marks or unmarks a recording by its Keeper ID, from the position it names through the end of
    /// `lastPage` (the end of its first page when nil).
    public func setPrivate(_ isPrivate: Bool, recording id: String, lastPage: UInt32? = nil) throws {
        let end = lastPage.map { PagePosition(page: $0, packet: PagePosition.endOfPage) }
        guard let range = RecordingRange(recordingID: id, end: end) else {
            throw AssistantLibraryError("That recording cannot be marked.")
        }
        try setPrivate(isPrivate, range: range)
    }

    /// Starts a pause (`PrivateStretch`), unless the file already holds a running one, which stays as it is.
    public func startPause(_ stretch: PrivateStretch) throws {
        guard stretch.isRunning, stretch.isValid else { throw AssistantLibraryError("The iPhone's clock can't be used for a pause.") }
        try updateMarks { marks in marks.startPause(stretch) }
    }

    /// Ends the running pause as `finished`, in one write: the file never holds a moment with neither.
    public func endPause(as finished: PrivateStretch) throws {
        guard !finished.isRunning, finished.isValid else { throw AssistantLibraryError("The iPhone's clock can't be used for a pause.") }
        try updateMarks { marks in marks.endPause(as: finished) }
    }

    /// Saves what these clock readings changed about the running pause (`PrivateStretch.seen`), and returns whether they
    /// changed anything. Only the pause in the file: one that isn't there, or has ended, is never written back.
    @discardableResult public func savePauseClock(_ readings: [PauseReading]) throws -> Bool {
        try updateMarks(leaving: Self.roomToEndPause / 2) { marks in marks.follow(readings) }
    }

    /// Bytes every other change leaves free while a pause is running, so its end can always be saved. Half is for the
    /// clock's changes. A finished pause takes under 100 bytes more than a running one.
    static let roomToEndPause = 512

    /// Removes exactly this finished pause, so its time counts as Private only if another mark covers it.
    public func removePause(_ stretch: PrivateStretch) throws {
        try updateMarks { marks in marks.removePause(stretch) }
    }

    /// The message when a change would make the marks file larger than Keeper reads. Removing audio from
    /// the middle of a mark splits it in two, so even turning a recording off can grow the file.
    static let marksFullMessage = "Private marks are full, so this change was not saved and every mark stays as it was."

    /// Every change to the marks: one atomic replace of the file, or nothing. A change that would make
    /// the file larger than Keeper reads is refused before anything is written.
    @discardableResult
    private func updateMarks(leaving room: Int = roomToEndPause, _ change: (inout PrivateMarkSet) -> Void) throws -> Bool {
        Self.marksLock.lock()
        defer { Self.marksLock.unlock() }
        var marks: PrivateMarkSet
        do {
            marks = try loadPrivateMarks()
        } catch {
            throw AssistantLibraryError("\(Self.privateMarksName): \(Self.describe(error)) Fix or remove the file before changing Private marks.")
        }
        let before = marks
        change(&marks)
        guard marks != before else { return false }
        let data = try Self.encodeMarks(marks)
        let limit = Self.sizeLimit(Self.privateMarksName)
        // While a pause runs, only a change that makes the file no larger may use the room kept to end it.
        guard data.count <= limit, marks.runningPause == nil || data.count + room <= limit
                || (try? Self.encodeMarks(before).count).map({ data.count <= $0 }) == true else {
            throw AssistantLibraryError(Self.marksFullMessage)
        }
        guard (try? Self.decodeMarks(data)) == marks else { throw Self.roundTripError(Self.privateMarksName) }
        // At the write itself: text judged before it is refused at the last check, whether the write
        // lands or fails half way.
        privacyEpoch.advance()
        defer { privacyEpoch.advance() }
        try write(data, named: Self.privateMarksName)
        return true
    }

    /// Schema 1, written before day marks kept their time zone.
    struct MarksFileV1: Codable {
        var schema: Int
        var days: [String]
        var recordings: [String]
    }

    /// Schema 2: days with their zone.
    struct MarksFileV2: Codable {
        var schema: Int
        var days: [PrivateDayMark]
        var recordings: [String]
    }

    /// Schema 3: days with their listed interval, recordings by ID with their last page.
    struct MarksFileV3: Codable {
        struct RecordingMark: Codable {
            var id: String
            var lastPage: UInt32?
        }
        var schema: Int
        var days: [PrivateDayMark]
        var recordings: [RecordingMark]
    }

    /// Schema 4: days with their listed interval, recordings as ranges of audio positions.
    struct MarksFileV4: Codable {
        var schema: Int
        var days: [PrivateDayMark]
        var recordings: [RecordingRange]
    }

    /// Schema 5: schema 4 with at least one pause. A build that reads only up to schema 4 refuses the file, so it
    /// treats every recording as Private and leaves the file alone.
    struct MarksFileV5: Codable {
        var schema: Int
        var days: [PrivateDayMark]
        var recordings: [RecordingRange]
        var pauses: [PrivateStretch]
    }

    /// Schema 5 while there is a pause, else schema 4, sorted so the file is stable.
    static func encodeMarks(_ marks: PrivateMarkSet) throws -> Data {
        let days = marks.dayMarks.sorted {
            ($0.day, $0.timeZone ?? "", $0.start?.timeIntervalSinceReferenceDate ?? 0)
                < ($1.day, $1.timeZone ?? "", $1.start?.timeIntervalSinceReferenceDate ?? 0)
        }
        let recordings = marks.recordingRanges.sorted { ($0.device, $0.session, $0.epoch, $0.start) < ($1.device, $1.session, $1.epoch, $1.start) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        guard marks.stretches.isEmpty else {
            let pauses = marks.stretches.sorted { ($0.start, $0.end ?? .distantFuture) < ($1.start, $1.end ?? .distantFuture) }
            return try encoder.encode(MarksFileV5(schema: PrivateMarkSet.pauseSchema, days: days, recordings: recordings, pauses: pauses))
        }
        return try encoder.encode(MarksFileV4(schema: PrivateMarkSet.schema, days: days, recordings: recordings))
    }

    /// The audio an older file's recording mark covers: from the position its ID names through the end
    /// of its last page, or through the end of its session when the last page was not stored. Nil for
    /// an ID Keeper does not write, which makes the whole file unreadable.
    private static func olderMark(_ id: String, lastPage: UInt32?) -> RecordingRange? {
        guard let first = RecordingRange(recordingID: id) else { return nil }
        guard let lastPage else { return first.throughEndOfSession }
        return RecordingRange(recordingID: id, end: PagePosition(page: lastPage, packet: PagePosition.endOfPage))
    }

    private static func olderMarks(_ marks: [(String, UInt32?)]) throws -> [RecordingRange] {
        guard Set(marks.map(\.0)).count == marks.count else { throw AssistantLibraryError("A recording is listed twice.") }
        let pages = marks.compactMap { olderMark($0.0, lastPage: $0.1) }
        guard pages.count == marks.count else {
            throw AssistantLibraryError("The Private marks hold a day, time zone, interval, recording or page Keeper does not write.")
        }
        return pages
    }

    static func decodeMarks(_ data: Data) throws -> PrivateMarkSet {
        let data = try checkedBytes(data)
        guard let schema = try? JSONDecoder().decode(SchemaOnly.self, from: data).schema else {
            throw AssistantLibraryError("Has no schema number.")
        }
        let marks: PrivateMarkSet
        do {
            switch schema {
            case 1:
                let file = try JSONDecoder().decode(MarksFileV1.self, from: data)
                // No zone was stored: each day covers that date in every zone (`PrivateDayMark`).
                marks = PrivateMarkSet(days: Set(file.days), recordingRanges: try olderMarks(file.recordings.map { ($0, nil) }))
            case 2:
                let file = try JSONDecoder().decode(MarksFileV2.self, from: data)
                guard file.days.allSatisfy({ $0.start == nil && $0.end == nil }) else {
                    throw AssistantLibraryError("A schema 2 file holds no day intervals.")
                }
                marks = PrivateMarkSet(dayMarks: Set(file.days), recordingRanges: try olderMarks(file.recordings.map { ($0, nil) }))
            case 3:
                let file = try JSONDecoder().decode(MarksFileV3.self, from: data)
                marks = PrivateMarkSet(dayMarks: Set(file.days), recordingRanges: try olderMarks(file.recordings.map { ($0.id, $0.lastPage) }))
            case PrivateMarkSet.schema:
                let file = try JSONDecoder().decode(MarksFileV4.self, from: data)
                guard file.recordings.allSatisfy(\.isValid) else {
                    throw AssistantLibraryError("The Private marks hold a day, time zone, interval, recording or page Keeper does not write.")
                }
                marks = PrivateMarkSet(dayMarks: Set(file.days), recordingRanges: file.recordings)
            case PrivateMarkSet.pauseSchema:
                let file = try JSONDecoder().decode(MarksFileV5.self, from: data)
                guard file.recordings.allSatisfy(\.isValid), !file.pauses.isEmpty else {
                    throw AssistantLibraryError("The Private marks hold a day, time zone, interval, recording, page or pause list Keeper does not write.")
                }
                marks = PrivateMarkSet(dayMarks: Set(file.days), recordingRanges: file.recordings, stretches: Set(file.pauses))
            default:
                throw AssistantLibraryError("Schema \(schema) is not supported. This build reads schemas 1 to \(PrivateMarkSet.pauseSchema).")
            }
        } catch let error as AssistantLibraryError {
            throw error
        } catch {
            throw AssistantLibraryError("The Private marks could not be read.")
        }
        // A value the write API would refuse, such as a day with a trailing newline, would match
        // nothing and silently unmark the day, so the whole file is refused instead.
        guard marks.isValid else {
            throw AssistantLibraryError("The Private marks hold a day, time zone, interval, recording, page or pause Keeper does not write.")
        }
        return marks
    }

    // MARK: Shortcuts settings

    static let shortcutSettingsName = "shortcut-settings.json"

    /// How the Shortcuts actions behave. A policy file: a change bumps `settingsRevision`.
    public struct ShortcutSettings: Codable, Sendable, Equatable {
        public static let schema = 1
        public var schema: Int
        /// "Let Shortcuts get transcripts without asking". Off by default: "Get Keeper transcripts"
        /// then asks the owner to confirm before it returns any text, so an automation cannot export
        /// transcripts silently.
        public var getTranscriptsWithoutAsking: Bool

        public init(getTranscriptsWithoutAsking: Bool = false) {
            schema = Self.schema
            self.getTranscriptsWithoutAsking = getTranscriptsWithoutAsking
        }
    }

    /// The Shortcuts settings. A missing file is the defaults. A damaged one throws and is never rewritten.
    public func loadShortcutSettings() throws -> ShortcutSettings {
        guard let raw = try read(Self.shortcutSettingsName) else { return ShortcutSettings() }
        let data = try Self.checkedBytes(raw)
        guard let schema = try? JSONDecoder().decode(SchemaOnly.self, from: data).schema else {
            throw AssistantLibraryError("Has no schema number.")
        }
        guard schema == ShortcutSettings.schema else {
            throw AssistantLibraryError("Schema \(schema) is not supported. This build reads schema \(ShortcutSettings.schema).")
        }
        do {
            return try JSONDecoder().decode(ShortcutSettings.self, from: data)
        } catch {
            throw AssistantLibraryError("The Shortcuts settings could not be read.")
        }
    }

    /// Whether "Get Keeper transcripts" may return text without asking. False when the file cannot be
    /// read, so a damaged file means asking.
    public var shortcutsMayGetTranscriptsWithoutAsking: Bool {
        (try? loadShortcutSettings())?.getTranscriptsWithoutAsking ?? false
    }

    /// Sets "Let Shortcuts get transcripts without asking". Bumps `settingsRevision` once the file is replaced.
    public func setShortcutsGetTranscriptsWithoutAsking(_ value: Bool) throws {
        Self.editLock.lock()
        defer { Self.editLock.unlock() }
        var settings: ShortcutSettings
        do {
            settings = try loadShortcutSettings()
        } catch {
            throw AssistantLibraryError("\(Self.shortcutSettingsName): \(Self.describe(error)) Fix or remove the file before changing this setting.")
        }
        guard settings.getTranscriptsWithoutAsking != value else { return }
        settings.getTranscriptsWithoutAsking = value
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        let data = try encoder.encode(settings)
        try Self.requireSize(data, name: Self.shortcutSettingsName)
        try write(data, named: Self.shortcutSettingsName)
    }

    // MARK: AI notes

    /// Every saved AI note, oldest first. A missing file is an empty list; a damaged one throws and is
    /// never rewritten.
    public func loadAINotes() throws -> [AINote] {
        guard let data = try read(Self.aiNotesName) else { return [] }
        return try Self.decodeNotes(data).notes
    }

    /// Adds a note. Refuses, keeping the file as it is, when the file cannot be read or would grow past its limit.
    public func addAINote(_ note: AINote) throws {
        try updateNotes { $0.append(note) }
    }

    public func deleteAINote(id: String) throws {
        try updateNotes { $0.removeAll { $0.id == id } }
    }

    private func updateNotes(_ change: (inout [AINote]) -> Void) throws {
        Self.notesLock.lock()
        defer { Self.notesLock.unlock() }
        var notes: [AINote]
        do {
            notes = try loadAINotes()
        } catch {
            throw AssistantLibraryError("\(Self.aiNotesName): \(Self.describe(error)) Fix or remove the file before saving AI notes.")
        }
        let before = notes
        change(&notes)
        guard notes != before else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(AINoteFile(notes: notes))
        guard data.count <= Self.maximumAINotesSize else {
            throw AssistantLibraryError("AI notes are full. Delete older AI notes in Today to save more.")
        }
        try write(data, named: Self.aiNotesName)
    }

    static func decodeNotes(_ data: Data) throws -> AINoteFile {
        let data = try checkedBytes(data)
        guard let schema = try? JSONDecoder().decode(SchemaOnly.self, from: data).schema else {
            throw AssistantLibraryError("Has no schema number.")
        }
        guard schema == AINoteFile.schema else {
            throw AssistantLibraryError("Schema \(schema) is not supported. This build reads schema \(AINoteFile.schema).")
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let file: AINoteFile
        do {
            file = try decoder.decode(AINoteFile.self, from: data)
        } catch {
            throw AssistantLibraryError("The AI notes could not be read.")
        }
        // Each note's day must be one Keeper writes (`AINoteRules.make`): `yyyy-MM-dd`, a real calendar
        // date, nothing more. Like the Private marks, a file holding anything else is refused whole and
        // never rewritten, so no bogus day reaches Today (Gemini, review of 8409fc4).
        guard file.notes.allSatisfy({ PrivateMarkSet.isDay($0.day) }) else {
            throw AssistantLibraryError("An AI note holds a day Keeper does not write.")
        }
        return file
    }
}
